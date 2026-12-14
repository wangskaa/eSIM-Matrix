package io.github.hg552.esimmatrix

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.util.Log

internal class GatewayBootReceiver : BroadcastReceiver() {
    companion object {
        private const val TAG = "GatewayBootReceiver"
        private const val ACTION_QUICKBOOT_POWERON = "android.intent.action.QUICKBOOT_POWERON"
        private const val ACTION_HTC_QUICKBOOT_POWERON = "com.htc.intent.action.QUICKBOOT_POWERON"

        internal fun isServiceConfiguredToRun(
            gatewayEnabled: Boolean,
            smsEnabled: Boolean,
        ): Boolean = gatewayEnabled || smsEnabled

        fun shouldStartBackgroundService(context: Context): Boolean = runCatching {
            val gateway = SmsRelayStore.loadGateway(context)
            val sms = SmsRelayStore.load(context)
            isServiceConfiguredToRun(
                gatewayEnabled = gateway.enabled,
                smsEnabled = sms.enabled,
            )
        }.getOrDefault(false)
    }

    override fun onReceive(context: Context, intent: Intent?) {
        if (BuildConfig.FLAVOR != "m") return
        val action = intent?.action ?: return
        val isBoot = action == Intent.ACTION_BOOT_COMPLETED ||
            action == Intent.ACTION_LOCKED_BOOT_COMPLETED ||
            action == Intent.ACTION_MY_PACKAGE_REPLACED ||
            action == ACTION_QUICKBOOT_POWERON ||
            action == ACTION_HTC_QUICKBOOT_POWERON
        if (!isBoot) return

        Log.i(TAG, "Boot/restart broadcast received: $action")
        if (action == Intent.ACTION_MY_PACKAGE_REPLACED) {
            runCatching {
                val updateCacheDir = java.io.File(context.cacheDir, "app_updates")
                updateCacheDir.listFiles()?.forEach { file ->
                    file.setWritable(true)
                    file.delete()
                }
            }
        }
        if (shouldStartBackgroundService(context)) {
            Log.i(TAG, "Initiating RemoteGatewayForegroundService recovery")
            GatewayAlarmPolicy.startRecoverySafely(
                startForegroundRecovery = {
                    RemoteGatewayForegroundService.start(
                        context,
                        RemoteGatewayForegroundService.ACTION_RECOVER,
                    )
                },
                onBlocked = { error ->
                    Log.w(
                        TAG,
                        "Boot/replace foreground service start not allowed",
                        error,
                    )
                },
            )
        }
    }
}
