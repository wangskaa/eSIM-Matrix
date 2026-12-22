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
import java.util.concurrent.CountDownLatch
import java.util.concurrent.ExecutorService
import java.util.concurrent.Future
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ThreadFactory
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import javax.net.ssl.HttpsURLConnection

internal data class CallRelayDeliveryResult(
    val primaryError: String?,
    val secondaryError: String?,
)

internal object SmsRelayDeliveryPolicy {
    val retryBackoffMillis = longArrayOf(0L, 2000L, 5000L, 10000L)

    /**
     * Worst-case single SMS delivery with 4 CF Worker attempts (4 * 16s = 64s),
     * 17s cumulative backoff, optional 10s secondary webhook copy, and 2s store
     * finish margin totals ~93s. Keeping the partial wake lock at 100s ensures
     * retries complete before the lock auto-expires.
     */
    const val SMS_WAKE_LOCK_TIMEOUT_MS = 100_000L
    const val CALL_WAKE_LOCK_TIMEOUT_MS = 30_000L
    const val DELIVERY_FINISH_RESERVE_MS = 2_000L
    const val SECONDARY_JOIN_SAFETY_MARGIN_MS = 1_000L
    const val WEBHOOK_OR_TELEGRAM_ATTEMPT_TIMEOUT_MS = 10_000L
    const val CF_WORKER_ATTEMPT_TIMEOUT_MS = 16_000L

    fun attemptTimeoutMillisForMode(mode: String): Long =
        if (mode == SmsRelayMode.CF_WORKER) CF_WORKER_ATTEMPT_TIMEOUT_MS
        else WEBHOOK_OR_TELEGRAM_ATTEMPT_TIMEOUT_MS

    fun hasBudgetForRetry(
        remainingBudgetMs: Long,
        delayMs: Long,
        attemptTimeoutMs: Long,
    ): Boolean = remainingBudgetMs >= delayMs + attemptTimeoutMs + DELIVERY_FINISH_RESERVE_MS

    fun runWithRetryBudget(
        attemptTimeoutMs: Long,
        deadlineNanos: Long? = null,
        clockNanos: () -> Long = System::nanoTime,
        sleepMillis: (Long) -> Unit = { Thread.sleep(it) },
        onBudgetExhausted: ((remainingMs: Long, nextDelayMs: Long) -> Unit)? = null,
        attempt: (attemptIndex: Int) -> Pair<String?, Boolean>,
    ): String? {
        var lastError: String? = "network_error"
        for ((attemptIndex, delayMs) in retryBackoffMillis.withIndex()) {
            if (attemptIndex > 0 && deadlineNanos != null) {
                val remainingMs = TimeUnit.NANOSECONDS.toMillis(deadlineNanos - clockNanos())
                if (!hasBudgetForRetry(remainingMs, delayMs, attemptTimeoutMs)) {
                    onBudgetExhausted?.invoke(remainingMs, delayMs)
                    break
                }
            }
            if (delayMs > 0L) {
                try {
                    sleepMillis(delayMs)
                } catch (_: InterruptedException) {
                    Thread.currentThread().interrupt()
                    break
                }
            }
            val (errorCode, stopRetrying) = attempt(attemptIndex)
            if (errorCode == null) return null
            lastError = errorCode
            if (stopRetrying) break
        }
        return lastError
    }

    private val secondaryThreadCounter = AtomicInteger(1)
    private val defaultSecondaryExecutor: ThreadPoolExecutor = ThreadPoolExecutor(
        1,
        2,
        30L,
        TimeUnit.SECONDS,
        LinkedBlockingQueue(64),
        ThreadFactory { runnable ->
            Thread(runnable, "call-relay-secondary-${secondaryThreadCounter.getAndIncrement()}").apply {
                isDaemon = true
            }
        },
        ThreadPoolExecutor.AbortPolicy(),
    )

    fun deliverCallAlerts(
        deadlineNanos: Long,
        sendPrimary: () -> String?,
        sendSecondary: (() -> String?)? = null,
        clockNanos: () -> Long = System::nanoTime,
        secondaryExecutor: ExecutorService = defaultSecondaryExecutor,
    ): CallRelayDeliveryResult {
        val secondaryError = AtomicReference<String?>(null)
        val secondaryDone = if (sendSecondary != null) CountDownLatch(1) else null
        var secondaryFuture: Future<*>? = null
        if (sendSecondary != null && secondaryDone != null) {
            try {
                secondaryFuture = secondaryExecutor.submit {
                    try {
                        val outcome = try {
                            sendSecondary()
                        } catch (e: TelegramBotException) {
                            e.errorCode
                        } catch (_: Exception) {
                            "network_error"
                        }
                        secondaryError.compareAndSet(null, outcome)
                    } finally {
                        secondaryDone.countDown()
                    }
                }
            } catch (_: RejectedExecutionException) {
                secondaryError.compareAndSet(null, "queue_full")
                secondaryDone.countDown()
            }
        }

        val primaryError = try {
            sendPrimary()
        } catch (e: TelegramBotException) {
            e.errorCode
        } catch (_: Exception) {
            "network_error"
        } finally {
            if (secondaryDone != null) {
                val remainingMs = TimeUnit.NANOSECONDS.toMillis(
                    deadlineNanos - clockNanos(),
                ) - SECONDARY_JOIN_SAFETY_MARGIN_MS
                val finished = if (remainingMs > 0L) {
                    try {
                        secondaryDone.await(remainingMs, TimeUnit.MILLISECONDS)
                    } catch (_: InterruptedException) {
                        Thread.currentThread().interrupt()
                        false
                    }
                } else {
                    secondaryDone.count == 0L
                }
                if (!finished) {
                    secondaryError.compareAndSet(null, "secondary_timeout")
                    secondaryFuture?.cancel(true)
                }
            }
        }
        return CallRelayDeliveryResult(
            primaryError = primaryError,
            secondaryError = secondaryError.get(),
        )
    }
}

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
            deadlineNanos: Long? = null,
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

            val attemptTimeoutMs = SmsRelayDeliveryPolicy.attemptTimeoutMillisForMode(settings.mode)
            return SmsRelayDeliveryPolicy.runWithRetryBudget(
                attemptTimeoutMs = attemptTimeoutMs,
                deadlineNanos = deadlineNanos,
                onBudgetExhausted = { remainingMs, nextDelayMs ->
                    Log.w(
                        TAG,
                        "Stopping SMS relay retries before wake lock expiry " +
                            "(remaining=${remainingMs}ms, nextDelay=${nextDelayMs}ms, mode=${settings.mode})",
                    )
                },
            ) { _ ->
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
                            val endpoint = settings.webhookEndpoint ?: settings.endpoint
                                ?: return@runWithRetryBudget "endpoint_missing" to true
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
                            val chatId = settings.telegramChatId
                                ?: return@runWithRetryBudget "chat_id_missing" to true
                            val tgToken = settings.telegramToken ?: token
                            sendSecondaryCopy()
                            TelegramBotClient.sendSms(tgToken, chatId, sender, body, origin)
                            null
                        }
                        SmsRelayMode.CF_WORKER -> {
                            val endpoint = settings.cfEndpoint ?: settings.endpoint
                                ?: return@runWithRetryBudget "endpoint_missing" to true
                            val channelId = settings.cfChannelId
                                ?: return@runWithRetryBudget "channel_missing" to true
                            sendSecondaryCopy()
                            SmsRelayCfWorkerClient.post(endpoint, channelId, token, sender, body, origin, receivedAtMillis)
                        }
                        else -> return@runWithRetryBudget "invalid_mode" to true
                    }
                    errorCode to false
                } catch (error: TelegramBotException) {
                    val stop = error.errorCode in setOf("invalid_bot_token", "invalid_chat_id", "telegram_api_rejected")
                    error.errorCode to stop
                } catch (_: Exception) {
                    "network_error" to false
                }
            }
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

            val wakeLockDeadlineNanos = System.nanoTime() +
                TimeUnit.MILLISECONDS.toNanos(SmsRelayDeliveryPolicy.SMS_WAKE_LOCK_TIMEOUT_MS)
            val wakeLock = try {
                (applicationContext.getSystemService(Context.POWER_SERVICE) as PowerManager)
                    .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "${applicationContext.packageName}:sms-relay")
                    .apply {
                        setReferenceCounted(false)
                        acquire(SmsRelayDeliveryPolicy.SMS_WAKE_LOCK_TIMEOUT_MS)
                    }
            } catch (_: Exception) {
                null
            }
            try {
                executor.execute {
                    try {
                        val errorCode = deliverSingle(
                            settings = settings,
                            sender = sender,
                            body = body,
                            origin = origin,
                            receivedAtMillis = receivedAtMillis,
                            messageId = entryId,
                            deadlineNanos = wakeLockDeadlineNanos,
                        )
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
                            if (wakeLock?.isHeld == true) {
                                wakeLock.release()
                            }
                        } catch (_: Exception) {}
                    }
                }
            } catch (_: RejectedExecutionException) {
                SmsRelayStore.markDelivered(applicationContext, entryId, false, "queue_full")
                try {
                    if (wakeLock?.isHeld == true) {
                        wakeLock.release()
                    }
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
        private val ringDedupLock = Any()
        @Volatile private var lastRingAtMillis: Long = 0L
        @Volatile private var lastNumberedRingAtMillis: Long = 0L
        @Volatile private var lastRingCaller: String = ""
        private val workerCounter = AtomicInteger(1)
        private val callExecutor = ThreadPoolExecutor(
            1,
            2,
            30L,
            TimeUnit.SECONDS,
            LinkedBlockingQueue(32),
            ThreadFactory { runnable ->
                Thread(runnable, "call-relay-worker-${workerCounter.getAndIncrement()}").apply {
                    isDaemon = true
                }
            },
            ThreadPoolExecutor.AbortPolicy(),
        )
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
        synchronized(ringDedupLock) {
            if (rawNumber.isEmpty() && now - lastRingAtMillis < 4000L) {
                return
            }
            if (rawNumber.isNotEmpty() && rawNumber == lastRingCaller && now - lastRingAtMillis < 15_000L) {
                return
            }
            lastRingAtMillis = now
            if (rawNumber.isNotEmpty()) {
                lastRingCaller = rawNumber
                lastNumberedRingAtMillis = now
            }
        }
        val callerDisplay = rawNumber.ifEmpty { "未知号码 (来电振铃)" }
        val origin = SmsRelayReceiver.readOriginFromIntent(context, intent)
        val appContext = context.applicationContext
        val pendingResult = goAsync()
        val wakeLockDeadlineNanos = System.nanoTime() +
            TimeUnit.MILLISECONDS.toNanos(SmsRelayDeliveryPolicy.CALL_WAKE_LOCK_TIMEOUT_MS)
        val pm = appContext.getSystemService(Context.POWER_SERVICE) as? PowerManager
        val wakeLock = pm?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "esimmatrix:call_relay")?.apply {
            setReferenceCounted(false)
            runCatching { acquire(SmsRelayDeliveryPolicy.CALL_WAKE_LOCK_TIMEOUT_MS) }
        }
        val finishedBroadcast = AtomicBoolean(false)
        fun finishBroadcastOnce() {
            if (finishedBroadcast.compareAndSet(false, true)) {
                runCatching { pendingResult.finish() }
            }
        }
        try {
            callExecutor.execute {
                try {
                    if (rawNumber.isEmpty()) {
                        try { Thread.sleep(500L) } catch (_: InterruptedException) {}
                        if (lastNumberedRingAtMillis >= now) {
                            return@execute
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

                    val sendSecondary: (() -> String?)? = when (settings.mode) {
                        SmsRelayMode.TELEGRAM -> {
                            if (!settings.webhookEndpoint.isNullOrBlank() && !settings.webhookToken.isNullOrBlank()) {
                                val ep = settings.webhookEndpoint
                                val tk = settings.webhookToken
                                val payload = buildCallWebhookPayload()
                                val task: () -> String? = {
                                    val code = SmsRelayWebhookClient.post(ep, tk, payload)
                                    if (code in 200..299) null else "http_$code"
                                }
                                task
                            } else {
                                null
                            }
                        }
                        SmsRelayMode.WEBHOOK -> {
                            if (!settings.telegramChatId.isNullOrBlank() && !settings.telegramToken.isNullOrBlank()) {
                                val tk = settings.telegramToken
                                val cid = settings.telegramChatId
                                val task: () -> String? = {
                                    TelegramBotClient.sendCallAlert(tk, cid, callerDisplay, origin)
                                    null
                                }
                                task
                            } else {
                                null
                            }
                        }
                        else -> null
                    }

                    val sendPrimary: () -> String? = when (settings.mode) {
                        SmsRelayMode.TELEGRAM -> {
                            val task: () -> String? = {
                                val chatId = settings.telegramChatId
                                val tgToken = settings.telegramToken ?: settings.token
                                when {
                                    chatId.isNullOrBlank() -> "chat_id_missing"
                                    tgToken.isNullOrBlank() -> "token_missing"
                                    else -> {
                                        TelegramBotClient.sendCallAlert(tgToken, chatId, callerDisplay, origin)
                                        null
                                    }
                                }
                            }
                            task
                        }
                        SmsRelayMode.WEBHOOK -> {
                            val task: () -> String? = {
                                val endpoint = settings.webhookEndpoint ?: settings.endpoint
                                val whToken = settings.webhookToken ?: settings.token
                                when {
                                    endpoint.isNullOrBlank() -> "endpoint_missing"
                                    whToken.isNullOrBlank() -> "token_missing"
                                    else -> {
                                        val code = SmsRelayWebhookClient.post(endpoint, whToken, buildCallWebhookPayload())
                                        if (code in 200..299) null else "http_$code"
                                    }
                                }
                            }
                            task
                        }
                        SmsRelayMode.CF_WORKER -> {
                            val task: () -> String? = {
                                val endpoint = settings.endpoint
                                val channelId = settings.cfChannelId
                                val token = settings.token
                                when {
                                    endpoint.isNullOrBlank() -> "endpoint_missing"
                                    channelId.isNullOrBlank() -> "channel_missing"
                                    token.isNullOrBlank() -> "token_missing"
                                    else -> SmsRelayCfWorkerClient.post(
                                        endpoint,
                                        channelId,
                                        token,
                                        "📞 来电: $callerDisplay",
                                        "收到呼入电话振铃提醒 (${origin.label})",
                                        origin,
                                        now,
                                    )
                                }
                            }
                            task
                        }
                        else -> {
                            val task: () -> String? = { "invalid_mode" }
                            task
                        }
                    }

                    val delivery = SmsRelayDeliveryPolicy.deliverCallAlerts(
                        deadlineNanos = wakeLockDeadlineNanos,
                        sendPrimary = sendPrimary,
                        sendSecondary = sendSecondary,
                    )
                    if (delivery.secondaryError != null) {
                        Log.w(TAG, "Secondary call relay delivery failed (${delivery.secondaryError})")
                    }
                    SmsRelayStore.recordDelivery(
                        appContext,
                        delivered = delivery.primaryError == null,
                        errorCode = delivery.primaryError,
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
            }
        } catch (_: RejectedExecutionException) {
            Log.w(TAG, "Call relay worker queue full; dropping ring notification")
            finishBroadcastOnce()
            runCatching {
                if (wakeLock?.isHeld == true) {
                    wakeLock.release()
                }
            }
        }
    }
}

internal object SmsRelayWebhookClient {
    internal fun isHeaderSafeToken(value: String): Boolean =
        value.isNotEmpty() && value.all { it.code in 0x21..0x7E }

    internal fun hasControlCharacters(value: String): Boolean =
        value.any { it.code <= 0x20 || it.code >= 0x7F }

    fun post(endpoint: String, token: String, payload: String): Int {
        val cleanToken = token.trim()
        if (!isHeaderSafeToken(cleanToken)) {
            throw IllegalArgumentException("invalid_token")
        }
        val normalizedEndpoint = SmsRelayEndpointValidator.normalize(endpoint)
        val uri = URI(normalizedEndpoint)
        return if (uri.scheme.equals("https", ignoreCase = true)) {
            postHttps(normalizedEndpoint, cleanToken, payload)
        } else {
            // Cleartext is disabled application-wide (network_security_config), so
            // HttpURLConnection refuses http:// outright. A LAN or adb-reverse
            // webhook still has to work, and a raw socket is the only transport
            // that is not subject to that policy — the endpoint validator already
            // restricts it to loopback, RFC1918 and the Tailscale range.
            postPlainHttp(uri, cleanToken, payload)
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
        if (hasControlCharacters(host) || hasControlCharacters(path) || !isHeaderSafeToken(token)) {
            throw IllegalArgumentException("invalid_endpoint")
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
            // Only the status line matters; cap bytes read so a malformed response
            // without a newline cannot exhaust heap memory.
            val input = socket.getInputStream()
            val statusBuf = StringBuilder(64)
            while (statusBuf.length < 512) {
                val b = input.read()
                if (b == -1 || b == '\n'.code) break
                if (b != '\r'.code) statusBuf.append(b.toChar())
            }
            if (statusBuf.isEmpty()) return 0
            return statusBuf.toString().split(' ').getOrNull(1)?.toIntOrNull() ?: 0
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
        val cleanChannelId = channelId.trim()
        if (!SmsRelayWebhookClient.isHeaderSafeToken(cleanChannelId)) {
            return "invalid_channel"
        }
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
            connection.instanceFollowRedirects = false
            connection.useCaches = false
            connection.doOutput = true
            connection.setRequestProperty("Content-Type", "application/json; charset=utf-8")
            connection.setRequestProperty("X-Channel-Id", cleanChannelId)
            connection.setRequestProperty("X-Channel-Token", tokenHex)

            val bytes = payload.toByteArray(StandardCharsets.UTF_8)
            connection.setFixedLengthStreamingMode(bytes.size)
            connection.outputStream.use { out ->
                out.write(bytes)
            }
            val responseCode = connection.responseCode
            runCatching {
                val stream = if (responseCode in 200..299) connection.inputStream else connection.errorStream
                stream?.use { s ->
                    val scratch = ByteArray(4096)
                    s.read(scratch)
                }
            }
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
