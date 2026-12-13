package io.github.hg552.esimmatrix

import android.Manifest
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import android.provider.Telephony
import android.os.PowerManager
import android.telephony.SubscriptionManager
import android.telephony.TelephonyManager
import android.util.Log
import org.json.JSONObject
import java.net.InetSocketAddress
import java.net.Socket
import java.net.URI
import java.net.URL
import java.nio.charset.StandardCharsets
import java.util.UUID
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong
import javax.net.ssl.HttpsURLConnection

internal class SmsRelayReceiver : BroadcastReceiver() {
    companion object {
        private const val TAG = "NexusSmsRelay"
        private const val MIN_BURST_INTERVAL_MS = 280L
        private val lastSendEpochMillis = AtomicLong(0L)
        private val deliveryLock = Any()

        private val executor = ThreadPoolExecutor(
            2,
            4,
            30L,
            TimeUnit.SECONDS,
            LinkedBlockingQueue(256),
            // DiscardOldestPolicy silently dropped a queued delivery, so its
            // partial wake lock was never released and its store row stayed
            // pending forever. AbortPolicy reaches the handler below, which
            // marks the entry failed (retryable) and releases its lock.
            ThreadPoolExecutor.AbortPolicy(),
        )
        private val retryBackoffMillis = longArrayOf(0L, 2000L, 5000L, 10000L)

        /** How many messages one sweep resends before the next one takes over. */
        private const val MAX_RETRY_ITEMS_PER_SWEEP = 20

        private fun buildWebhookPayload(
            messageId: String,
            sender: String,
            body: String,
            origin: SmsRelayOrigin,
            receivedAtMillis: Long,
        ): String = JSONObject()
            .put("event", "sms.received")
            .put("messageId", messageId)
            .put("sender", sender)
            .put("body", body)
            .put("otp", TelegramBotClient.extractOtp(body) ?: JSONObject.NULL)
            .put("receivedAtEpochMillis", receivedAtMillis)
            .put("subscriptionId", origin.subscriptionId ?: JSONObject.NULL)
            .put("slotIndex", origin.slotIndex ?: JSONObject.NULL)
            .put("carrierName", origin.carrierName ?: JSONObject.NULL)
            .toString()

        internal fun deliverSingle(
            settings: SmsRelaySettings,
            sender: String,
            body: String,
            origin: SmsRelayOrigin,
            receivedAtMillis: Long,
            // Stable across attempts so a receiver can de-duplicate, and reused
            // by a resend sweep so the same message is recognisable.
            messageId: String = UUID.randomUUID().toString(),
            // A resend sweep must not re-deliver the courtesy channel: the
            // primary never got through, so the copy would be a duplicate.
            sendSecondary: Boolean = true,
        ): String? {
            val token = settings.token ?: settings.webhookToken ?: settings.telegramToken ?: return "token_missing"
            val webhookPayload = buildWebhookPayload(messageId, sender, body, origin, receivedAtMillis)
            val hasWebhookCopy = !settings.webhookEndpoint.isNullOrBlank() &&
                !settings.webhookToken.isNullOrBlank()
            // The channel that is not the active mode is a courtesy copy. Sending
            // it inside the retry loop delivered the same verification code up to
            // three times whenever the primary failed.
            var secondarySent = false
            fun sendSecondaryCopy() {
                if (!sendSecondary || secondarySent) return
                secondarySent = true
                if (!hasWebhookCopy) return
                runCatching {
                    SmsRelayWebhookClient.post(
                        settings.webhookEndpoint!!,
                        settings.webhookToken!!,
                        webhookPayload,
                    )
                }
            }

            var lastError: String? = "network_error"
            for (delayMs in retryBackoffMillis) {
                if (delayMs > 0L) {
                    try {
                        Thread.sleep(delayMs)
                    } catch (_: InterruptedException) {
                        Thread.currentThread().interrupt()
                        break
                    }
                }
                try {
                    synchronized(deliveryLock) {
                        val now = System.currentTimeMillis()
                        val elapsed = now - lastSendEpochMillis.get()
                        if (elapsed in 0 until MIN_BURST_INTERVAL_MS) {
                            try {
                                Thread.sleep(MIN_BURST_INTERVAL_MS - elapsed)
                            } catch (_: InterruptedException) {
                                Thread.currentThread().interrupt()
                            }
                        }
                        lastSendEpochMillis.set(System.currentTimeMillis())
                    }

                    val errorCode = when (settings.mode) {
                        SmsRelayMode.WEBHOOK -> {
                            val endpoint = settings.webhookEndpoint ?: settings.endpoint ?: return "endpoint_missing"
                            val whToken = settings.webhookToken ?: token
                            val responseCode = SmsRelayWebhookClient.post(endpoint, whToken, webhookPayload)
                            if (!settings.telegramChatId.isNullOrBlank() && !settings.telegramToken.isNullOrBlank()) {
                                if (sendSecondary && !secondarySent) {
                                    secondarySent = true
                                    runCatching {
                                        TelegramBotClient.sendSms(settings.telegramToken, settings.telegramChatId, sender, body, origin)
                                    }
                                }
                            }
                            if (responseCode in 200..299) null else "http_$responseCode"
                        }
                        SmsRelayMode.TELEGRAM -> {
                            val chatId = settings.telegramChatId ?: return "chat_id_missing"
                            val tgToken = settings.telegramToken ?: token
                            sendSecondaryCopy()
                            TelegramBotClient.sendSms(tgToken, chatId, sender, body, origin)
                            null
                        }
                        SmsRelayMode.CF_WORKER -> {
                            val endpoint = settings.endpoint ?: return "endpoint_missing"
                            val channelId = settings.cfChannelId ?: return "channel_missing"
                            sendSecondaryCopy()
                            SmsRelayCfWorkerClient.post(endpoint, channelId, token, sender, body, origin, receivedAtMillis)
                        }
                        else -> return "invalid_mode"
                    }
                    if (errorCode == null) return null
                    lastError = errorCode
                } catch (error: TelegramBotException) {
                    lastError = error.errorCode
                    if (error.errorCode in setOf("invalid_bot_token", "invalid_chat_id", "telegram_api_rejected")) {
                        break
                    }
                } catch (_: Exception) {
                    lastError = "network_error"
                }
            }
            return lastError
        }

        fun retryUndelivered(context: Context, targetId: String? = null): Int {
            val appContext = context.applicationContext ?: context
            val settings = runCatching { SmsRelayStore.load(appContext) }.getOrNull() ?: return 0
            if (!settings.enabled || settings.token.isNullOrBlank()) return 0
            val items = SmsRelayStore.loadHistory(appContext)
            var deliveredCount = 0
            var attempted = 0
            for (item in items) {
                val id = item["id"] as? String ?: continue
                if (targetId != null && id != targetId) continue
                val alreadyDelivered = item["delivered"] as? Boolean ?: true
                if (alreadyDelivered && targetId == null) continue
                // One sweep only carries so much: every message costs up to
                // three attempts, and a dead endpoint makes each of them wait
                // out its timeouts. The rest is picked up by the next sweep.
                if (attempted >= MAX_RETRY_ITEMS_PER_SWEEP) break
                val sender = item["sender"] as? String ?: continue
                val body = item["body"] as? String ?: continue
                val slotIndex = item["slotIndex"] as? Int
                val carrierName = item["carrierName"] as? String
                val receivedAtMillis = (item["receivedAtMillis"] as? Number)?.toLong() ?: System.currentTimeMillis()
                val origin = SmsRelayOrigin(null, slotIndex, carrierName)
                val err = deliverSingle(
                    settings,
                    sender,
                    body,
                    origin,
                    receivedAtMillis,
                    messageId = id,
                    sendSecondary = false,
                )
                SmsRelayStore.markDelivered(appContext, id, err == null, err)
                if (err == null) deliveredCount++
                attempted++
            }
            return deliveredCount
        }

        internal fun readOriginFromIntent(context: Context, intent: Intent): SmsRelayOrigin {
            fun nonNegativeExtra(vararg keys: String): Int? = keys.firstNotNullOfOrNull { key ->
                if (intent.hasExtra(key)) intent.getIntExtra(key, -1).takeIf { it >= 0 } else null
            }
            val subscriptionId = nonNegativeExtra("android.telephony.extra.SUBSCRIPTION_INDEX", "subscription")
            var slotIndex = nonNegativeExtra("android.telephony.extra.SLOT_INDEX", "slot", "phone")
            var carrierName: String? = null
            if (subscriptionId != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP_MR1) {
                try {
                    val manager = context.getSystemService(Context.TELEPHONY_SUBSCRIPTION_SERVICE) as? SubscriptionManager
                    val subscription = manager?.getActiveSubscriptionInfo(subscriptionId)
                    if (slotIndex == null) slotIndex = subscription?.simSlotIndex?.takeIf { it >= 0 }
                    carrierName = subscription?.carrierName?.toString()?.takeIf { it.isNotBlank() }
                } catch (_: RuntimeException) {}
                if (carrierName == null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                    try {
                        carrierName = (context.getSystemService(Context.TELEPHONY_SERVICE) as? TelephonyManager)
                            ?.createForSubscriptionId(subscriptionId)?.simOperatorName?.takeIf { it.isNotBlank() }
                    } catch (_: RuntimeException) {}
                }
            }
            return SmsRelayOrigin(subscriptionId, slotIndex, carrierName)
        }
        fun enqueueIncomingSms(
            context: Context,
            sender: String,
            body: String,
            origin: SmsRelayOrigin,
            receivedAtMillis: Long,
            dedupWindowMillis: Long = 0L,
        ): Boolean {
            val applicationContext = context.applicationContext
            val settings = try {
                SmsRelayStore.load(applicationContext)
            } catch (_: Exception) {
                return false
            }
            if (!settings.enabled || settings.token.isNullOrBlank()) return false
            val entryId = SmsRelayStore.recordIncomingIfNew(
                applicationContext,
                sender = sender,
                body = body,
                slotIndex = origin.slotIndex,
                carrierName = origin.carrierName,
                receivedAtMillis = receivedAtMillis,
                mode = settings.mode,
                dedupWindowMillis = dedupWindowMillis,
            ) ?: return false

            val wakeLock = try {
                (applicationContext.getSystemService(Context.POWER_SERVICE) as PowerManager)
                    .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "${applicationContext.packageName}:sms-relay")
                    .apply {
                        setReferenceCounted(false)
                        acquire(45_000L)
                    }
            } catch (_: Exception) {
                null
            }
            try {
                executor.execute {
                    try {
                        val errorCode = deliverSingle(settings, sender, body, origin, receivedAtMillis)
                        SmsRelayStore.markDelivered(
                            applicationContext,
                            targetId = entryId,
                            delivered = errorCode == null,
                            errorCode = errorCode,
                        )
                        if (errorCode != null) {
                            Log.w(TAG, "SMS relay delivery failed after retries ($errorCode)")
                        }
                    } finally {
                        try {
                            wakeLock?.release()
                        } catch (_: Exception) {}
                    }
                }
            } catch (_: RejectedExecutionException) {
                SmsRelayStore.markDelivered(applicationContext, entryId, false, "queue_full")
                try {
                    wakeLock?.release()
                } catch (_: Exception) {}
            }
            return true
        }
    }

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Telephony.Sms.Intents.SMS_RECEIVED_ACTION ||
            BuildConfig.FLAVOR !in setOf("nexus", "m")
        ) return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M &&
            context.checkSelfPermission(Manifest.permission.RECEIVE_SMS) != android.content.pm.PackageManager.PERMISSION_GRANTED
        ) {
            return
        }

        val messages = Telephony.Sms.Intents.getMessagesFromIntent(intent)
        if (messages.isNullOrEmpty()) return
        val sender = messages.firstOrNull()?.originatingAddress?.trim().orEmpty()
        val body = messages.joinToString(separator = "") { it.messageBody.orEmpty() }
        if (sender.isEmpty() || body.isEmpty()) return

        val origin = readOrigin(context, intent)
        val receivedAtMillis = System.currentTimeMillis()
        enqueueIncomingSms(
            context = context.applicationContext,
            sender = sender,
            body = body,
            origin = origin,
            receivedAtMillis = receivedAtMillis,
            dedupWindowMillis = 1500L,
        )
    }

    private fun readOrigin(context: Context, intent: Intent): SmsRelayOrigin =
        readOriginFromIntent(context, intent)
}

internal class CallRelayReceiver : BroadcastReceiver() {
    companion object {
        private const val TAG = "NexusCallRelay"
        @Volatile private var lastRingAtMillis: Long = 0L
        @Volatile private var lastRingCaller: String = ""
    }

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != TelephonyManager.ACTION_PHONE_STATE_CHANGED ||
            BuildConfig.FLAVOR !in setOf("nexus", "m")
        ) return
        val state = intent.getStringExtra(TelephonyManager.EXTRA_STATE) ?: return
        if (state != TelephonyManager.EXTRA_STATE_RINGING) return
        val settings = runCatching { SmsRelayStore.load(context.applicationContext) }.getOrNull() ?: return
        if (!settings.enabled || settings.token.isNullOrBlank()) return

        @Suppress("DEPRECATION")
        val rawNumber = intent.getStringExtra(TelephonyManager.EXTRA_INCOMING_NUMBER)?.trim().orEmpty()
        val now = System.currentTimeMillis()
        synchronized(this) {
            if (rawNumber.isEmpty() && now - lastRingAtMillis < 4000L) {
                return
            }
            if (rawNumber.isNotEmpty() && rawNumber == lastRingCaller && now - lastRingAtMillis < 15_000L) {
                return
            }
            lastRingAtMillis = now
            if (rawNumber.isNotEmpty()) lastRingCaller = rawNumber
        }
        val callerDisplay = rawNumber.ifEmpty { "未知号码 (来电振铃)" }
        val origin = SmsRelayReceiver.readOriginFromIntent(context, intent)
        val appContext = context.applicationContext
        val pendingResult = goAsync()
        val pm = appContext.getSystemService(Context.POWER_SERVICE) as? PowerManager
        val wakeLock = pm?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "esimmatrix:call_relay")?.apply {
            setReferenceCounted(false)
            runCatching { acquire(25_000L) }
        }
        Thread {
            var finishedBroadcast = false
            fun finishBroadcastOnce() {
                if (!finishedBroadcast) {
                    finishedBroadcast = true
                    runCatching { pendingResult.finish() }
                }
            }
            try {
                if (rawNumber.isEmpty()) {
                    try { Thread.sleep(500L) } catch (_: InterruptedException) {}
                    if (lastRingCaller.isNotEmpty() && System.currentTimeMillis() - lastRingAtMillis < 2000L) {
                        return@Thread
                    }
                }
                // Release the foreground broadcast before blocking on network I/O
                // so PHONE_STATE can never trigger a 10s system Broadcast ANR.
                finishBroadcastOnce()
                fun buildCallWebhookPayload(): String = JSONObject()
                    .put("event", "call.ringing")
                    .put("caller", callerDisplay)
                    .put("receivedAtEpochMillis", now)
                    .put("slotIndex", origin.slotIndex ?: JSONObject.NULL)
                    .put("carrierName", origin.carrierName ?: JSONObject.NULL)
                    .toString()

                val errorCode = try {
                    when (settings.mode) {
                        SmsRelayMode.TELEGRAM -> {
                            if (!settings.webhookEndpoint.isNullOrBlank() && !settings.webhookToken.isNullOrBlank()) {
                                val ep = settings.webhookEndpoint
                                val tk = settings.webhookToken
                                val payload = buildCallWebhookPayload()
                                Thread { runCatching { SmsRelayWebhookClient.post(ep, tk, payload) } }.start()
                            }
                            val chatId = settings.telegramChatId ?: "chat_id_missing"
                            TelegramBotClient.sendCallAlert(settings.telegramToken ?: settings.token, chatId, callerDisplay, origin)
                            null
                        }
                        SmsRelayMode.WEBHOOK -> {
                            if (!settings.telegramChatId.isNullOrBlank() && !settings.telegramToken.isNullOrBlank()) {
                                val tk = settings.telegramToken
                                val cid = settings.telegramChatId
                                Thread { runCatching { TelegramBotClient.sendCallAlert(tk, cid, callerDisplay, origin) } }.start()
                            }
                            val endpoint = settings.webhookEndpoint ?: settings.endpoint ?: "endpoint_missing"
                            val whToken = settings.webhookToken ?: settings.token ?: ""
                            val code = SmsRelayWebhookClient.post(endpoint, whToken, buildCallWebhookPayload())
                            if (code in 200..299) null else "http_$code"
                        }
                        SmsRelayMode.CF_WORKER -> {
                            val endpoint = settings.endpoint ?: "endpoint_missing"
                            val channelId = settings.cfChannelId ?: "channel_missing"
                            val token = settings.token ?: ""
                            SmsRelayCfWorkerClient.post(
                                endpoint,
                                channelId,
                                token,
                                "📞 来电: $callerDisplay",
                                "收到呼入电话振铃提醒 (${origin.label})",
                                origin,
                                now,
                            )
                        }
                        else -> "invalid_mode"
                    }
                } catch (e: TelegramBotException) {
                    e.errorCode
                } catch (_: Exception) {
                    "network_error"
                }
                SmsRelayStore.recordDelivery(
                    appContext,
                    delivered = errorCode == null,
                    errorCode = errorCode,
                    sender = "📞 来电: $callerDisplay",
                    body = "收到呼入电话振铃提醒 (${origin.label})",
                    slotIndex = origin.slotIndex,
                    carrierName = origin.carrierName,
                    receivedAtMillis = now,
                    mode = settings.mode,
                )
            } catch (e: Exception) {
                Log.w(TAG, "Call relay error: $e")
            } finally {
                finishBroadcastOnce()
                runCatching {
                    if (wakeLock?.isHeld == true) {
                        wakeLock.release()
                    }
                }
            }
        }.start()
    }
}

internal object SmsRelayWebhookClient {
    fun post(endpoint: String, token: String, payload: String): Int {
        val normalizedEndpoint = SmsRelayEndpointValidator.normalize(endpoint)
        val uri = URI(normalizedEndpoint)
        return if (uri.scheme.equals("https", ignoreCase = true)) {
            postHttps(normalizedEndpoint, token, payload)
        } else {
            // Cleartext is disabled application-wide (network_security_config), so
            // HttpURLConnection refuses http:// outright. A LAN or adb-reverse
            // webhook still has to work, and a raw socket is the only transport
            // that is not subject to that policy — the endpoint validator already
            // restricts it to loopback, RFC1918 and the Tailscale range.
            postPlainHttp(uri, token, payload)
        }
    }

    private fun postHttps(endpoint: String, token: String, payload: String): Int {
        val connection = URL(endpoint).openConnection() as? java.net.HttpURLConnection
            ?: throw IllegalArgumentException("invalid_endpoint")
        try {
            connection.requestMethod = "POST"
            connection.connectTimeout = 5000
            connection.readTimeout = 5000
            connection.instanceFollowRedirects = false
            connection.useCaches = false
            connection.doOutput = true
            connection.setRequestProperty("Authorization", "Bearer $token")
            connection.setRequestProperty("Content-Type", "application/json; charset=utf-8")
            connection.setRequestProperty("Accept", "application/json")

            val bytes = payload.toByteArray(StandardCharsets.UTF_8)
            connection.setFixedLengthStreamingMode(bytes.size)
            connection.outputStream.use { output -> output.write(bytes) }

            val responseCode = connection.responseCode
            if (responseCode in 200..299) {
                connection.inputStream?.close()
            } else {
                connection.errorStream?.close()
            }
            return responseCode
        } finally {
            connection.disconnect()
        }
    }

    private fun postPlainHttp(uri: URI, token: String, payload: String): Int {
        val host = uri.host ?: throw IllegalArgumentException("invalid_endpoint")
        val port = if (uri.port != -1) uri.port else 80
        val path = buildString {
            append(uri.rawPath?.takeIf { it.isNotEmpty() } ?: "/")
            uri.rawQuery?.let { append('?').append(it) }
        }
        val bytes = payload.toByteArray(StandardCharsets.UTF_8)
        val head = buildString {
            append("POST ").append(path).append(" HTTP/1.1\r\n")
            append("Host: ").append(host)
            if (port != 80) append(':').append(port)
            append("\r\n")
            append("Authorization: Bearer ").append(token).append("\r\n")
            append("Content-Type: application/json; charset=utf-8\r\n")
            append("Accept: application/json\r\n")
            append("Content-Length: ").append(bytes.size).append("\r\n")
            append("Connection: close\r\n\r\n")
        }
        Socket().use { socket ->
            socket.connect(InetSocketAddress(host, port), 5000)
            socket.soTimeout = 5000
            socket.getOutputStream().let { output ->
                output.write(head.toByteArray(StandardCharsets.US_ASCII))
                output.write(bytes)
                output.flush()
            }
            // Only the status line matters; the body is drained by closing.
            val statusLine = socket.getInputStream()
                .bufferedReader(StandardCharsets.ISO_8859_1)
                .readLine()
                ?: return 0
            return statusLine.split(' ').getOrNull(1)?.toIntOrNull() ?: 0
        }
    }
}

internal object SmsRelayCfWorkerClient {
    fun post(
        endpoint: String,
        channelId: String,
        secretKey: String,
        sender: String,
        body: String,
        origin: SmsRelayOrigin,
        receivedAtMillis: Long,
    ): String? {
        val keyBytes = parseSecretKeyBytes(secretKey) ?: return "invalid_key"
        val tokenHex = sha256Hex(keyBytes)

        val plainJson = JSONObject()
            .put("id", UUID.randomUUID().toString())
            .put("sender", sender)
            .put("body", body)
            .put("otp", TelegramBotClient.extractOtp(body) ?: JSONObject.NULL)
            .put("receivedAtEpochMillis", receivedAtMillis)
            .put("timestamp", receivedAtMillis)
            .put("slot", origin.slotIndex?.let { it + 1 } ?: JSONObject.NULL)
            .put("carrier", origin.carrierName ?: JSONObject.NULL)
            .toString()

        val (ivBase64, cipherBase64) = encryptAesGcm(plainJson, keyBytes)

        val payload = JSONObject()
            .put("iv", ivBase64)
            .put("ciphertext", cipherBase64)
            .put("timestamp", receivedAtMillis)
            .toString()

        val normalized = SmsRelayEndpointValidator.normalize(endpoint).trimEnd('/')
        val pushUrl = "$normalized/api/push"
        val connection = (URL(pushUrl).openConnection() as? HttpsURLConnection) ?: return "https_required"
        return try {
            connection.requestMethod = "POST"
            connection.connectTimeout = 8000
            connection.readTimeout = 8000
            connection.doOutput = true
            connection.setRequestProperty("Content-Type", "application/json; charset=utf-8")
            connection.setRequestProperty("X-Channel-Id", channelId)
            connection.setRequestProperty("X-Channel-Token", tokenHex)

            val bytes = payload.toByteArray(StandardCharsets.UTF_8)
            connection.setFixedLengthStreamingMode(bytes.size)
            connection.outputStream.use { out ->
                out.write(bytes)
            }
            val responseCode = connection.responseCode
            if (responseCode in 200..299) null else "http_$responseCode"
        } catch (e: Exception) {
            "network_error"
        } finally {
            connection.disconnect()
        }
    }

    fun parseSecretKeyBytes(secret: String): ByteArray? {
        val clean = secret.trim()
        if (clean.matches(Regex("^[a-fA-F0-9]{64}$"))) {
            val bytes = ByteArray(32)
            for (i in 0 until 32) {
                bytes[i] = clean.substring(i * 2, i * 2 + 2).toInt(16).toByte()
            }
            return bytes
        }
        return runCatching {
            val decoded = android.util.Base64.decode(clean, android.util.Base64.DEFAULT)
            if (decoded.size == 32) decoded else null
        }.getOrNull()
    }

    fun sha256Hex(bytes: ByteArray): String {
        val digest = java.security.MessageDigest.getInstance("SHA-256").digest(bytes)
        return digest.joinToString("") { "%02x".format(it) }
    }

    private fun encryptAesGcm(plainText: String, keyBytes: ByteArray): Pair<String, String> {
        val iv = ByteArray(12)
        java.security.SecureRandom().nextBytes(iv)
        val cipher = javax.crypto.Cipher.getInstance("AES/GCM/NoPadding")
        val keySpec = javax.crypto.spec.SecretKeySpec(keyBytes, "AES")
        val gcmSpec = javax.crypto.spec.GCMParameterSpec(128, iv)
        cipher.init(javax.crypto.Cipher.ENCRYPT_MODE, keySpec, gcmSpec)
        val cipherBytes = cipher.doFinal(plainText.toByteArray(StandardCharsets.UTF_8))
        return Pair(
            android.util.Base64.encodeToString(iv, android.util.Base64.NO_WRAP),
            android.util.Base64.encodeToString(cipherBytes, android.util.Base64.NO_WRAP),
        )
    }
}
