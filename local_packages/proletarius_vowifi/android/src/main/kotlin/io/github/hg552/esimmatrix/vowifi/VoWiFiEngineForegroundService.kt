package io.github.hg552.esimmatrix.vowifi

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.util.Log

/**
 * Keeps the Android process and IKEv2/IMS network path alive while an external
 * SIM reader VoWiFi session is active.
 */
class VoWiFiEngineForegroundService : Service() {
    companion object {
        private const val TAG = "VoWiFiForegroundSvc"
        private const val CHANNEL_STATUS = "esim_matrix_vowifi_status"
        private const val CHANNEL_CALL = "esim_matrix_vowifi_call"
        private const val NOTIFICATION_ID = 49101
        private const val INCOMING_CALL_NOTIFICATION_ID = 49102

        const val ACTION_START = "io.github.hg552.esimmatrix.vowifi.ACTION_START"
        const val ACTION_UPDATE = "io.github.hg552.esimmatrix.vowifi.ACTION_UPDATE"
        const val ACTION_STOP = "io.github.hg552.esimmatrix.vowifi.ACTION_STOP"
        const val EXTRA_TITLE = "title"
        const val EXTRA_TEXT = "text"
        const val EXTRA_IN_CALL = "in_call"

        fun startOrUpdate(
            context: Context,
            title: String,
            text: String,
            inCall: Boolean = false,
            action: String = ACTION_START,
        ) {
            val intent = Intent(context, VoWiFiEngineForegroundService::class.java).apply {
                this.action = action
                putExtra(EXTRA_TITLE, title)
                putExtra(EXTRA_TEXT, text)
                putExtra(EXTRA_IN_CALL, inCall)
            }
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
            } catch (e: Throwable) {
                Log.w(TAG, "Could not start VoWiFi foreground service: ${e.message}")
            }
        }

        fun stop(context: Context) {
            try {
                context.stopService(Intent(context, VoWiFiEngineForegroundService::class.java))
            } catch (_: Throwable) {
            }
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            nm?.cancel(INCOMING_CALL_NOTIFICATION_ID)
        }

        fun showIncomingCallNotification(context: Context, peer: String) {
            ensureChannels(context)
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
                ?: return
            val launchIntent = context.packageManager.getLaunchIntentForPackage(context.packageName)?.apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
            }
            val pendingIntent = launchIntent?.let {
                PendingIntent.getActivity(
                    context,
                    49103,
                    it,
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                )
            }
            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(context, CHANNEL_CALL)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(context)
            }
            builder
                .setSmallIcon(android.R.drawable.sym_call_incoming)
                .setContentTitle("VoWiFi Incoming Call")
                .setContentText(peer.ifBlank { "Unknown caller" })
                .setOngoing(true)
                .setAutoCancel(true)
                .setCategory(Notification.CATEGORY_CALL)
            if (pendingIntent != null) {
                builder.setContentIntent(pendingIntent)
                builder.setFullScreenIntent(pendingIntent, true)
            }
            runCatching { nm.notify(INCOMING_CALL_NOTIFICATION_ID, builder.build()) }
        }

        fun clearIncomingCallNotification(context: Context) {
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            nm?.cancel(INCOMING_CALL_NOTIFICATION_ID)
        }

        private fun ensureChannels(context: Context) {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
                ?: return
            if (nm.getNotificationChannel(CHANNEL_STATUS) == null) {
                nm.createNotificationChannel(
                    NotificationChannel(
                        CHANNEL_STATUS,
                        "VoWiFi Connection",
                        NotificationManager.IMPORTANCE_LOW,
                    ).apply {
                        description = "Active external SIM reader Wi-Fi Calling session"
                        setShowBadge(false)
                    },
                )
            }
            if (nm.getNotificationChannel(CHANNEL_CALL) == null) {
                nm.createNotificationChannel(
                    NotificationChannel(
                        CHANNEL_CALL,
                        "VoWiFi Incoming Calls",
                        NotificationManager.IMPORTANCE_HIGH,
                    ).apply {
                        description = "Incoming Wi-Fi Calling voice alerts"
                    },
                )
            }
        }
    }

    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            stopSelf()
            return START_NOT_STICKY
        }
        ensureChannels(this)
        val title = intent?.getStringExtra(EXTRA_TITLE) ?: "VoWiFi Active"
        val text = intent?.getStringExtra(EXTRA_TEXT) ?: "External SIM reader Wi-Fi Calling"
        val inCall = intent?.getBooleanExtra(EXTRA_IN_CALL, false) ?: false

        acquireLocks()
        val notification = buildNotification(title, text)
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                val fgsType = if (inCall) {
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE or
                        ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
                } else {
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE
                }
                startForeground(NOTIFICATION_ID, notification, fgsType)
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
        } catch (e: Throwable) {
            Log.w(TAG, "startForeground fallback: ${e.message}")
            runCatching { startForeground(NOTIFICATION_ID, notification) }
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        releaseLocks()
        clearIncomingCallNotification(this)
        super.onDestroy()
    }

    private fun buildNotification(title: String, text: String): Notification {
        val launchIntent = packageManager.getLaunchIntentForPackage(packageName)?.apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
        }
        val pendingIntent = launchIntent?.let {
            PendingIntent.getActivity(
                this,
                49100,
                it,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        }
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_STATUS)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        builder
            .setSmallIcon(android.R.drawable.stat_sys_phone_call)
            .setContentTitle(title)
            .setContentText(text)
            .setOngoing(true)
        if (pendingIntent != null) {
            builder.setContentIntent(pendingIntent)
        }
        return builder.build()
    }

    private fun acquireLocks() {
        if (wakeLock == null) {
            val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager
            wakeLock = pm?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "eSIMMatrix:VoWiFi")?.apply {
                setReferenceCounted(false)
                runCatching { acquire(30 * 60 * 1000L) }
            }
        }
        if (wifiLock == null) {
            val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
            val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                WifiManager.WIFI_MODE_FULL_LOW_LATENCY
            } else {
                @Suppress("DEPRECATION")
                WifiManager.WIFI_MODE_FULL_HIGH_PERF
            }
            wifiLock = wm?.createWifiLock(mode, "eSIMMatrix:VoWiFi")?.apply {
                setReferenceCounted(false)
                runCatching { acquire() }
            }
        }
    }

    private fun releaseLocks() {
        runCatching {
            if (wakeLock?.isHeld == true) wakeLock?.release()
        }
        wakeLock = null
        runCatching {
            if (wifiLock?.isHeld == true) wifiLock?.release()
        }
        wifiLock = null
    }
}
