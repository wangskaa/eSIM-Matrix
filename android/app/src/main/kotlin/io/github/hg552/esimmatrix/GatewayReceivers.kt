package io.github.hg552.esimmatrix

import android.app.AlarmManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import android.util.Log

internal class GatewayAlarmReceiver : BroadcastReceiver() {
    companion object {
        private const val TAG = "GatewayAlarmReceiver"
    }

    override fun onReceive(context: Context, intent: Intent) {
        if (BuildConfig.FLAVOR != "m") return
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
                    "Background recovery foreground service start not allowed",
                    error,
                )
            },
        )
    }
}

internal object GatewayAlarmPolicy {
    /**
     * Schedules an alarm whose receiver starts [RemoteGatewayForegroundService].
     *
     * On Android 12+ (API 31+), only exact alarms grant the background
     * foreground-service start exemption. Falling back to an inexact alarm
     * (`setAndAllowWhileIdle`) would report success while causing the receiver
     * to throw `ForegroundServiceStartNotAllowedException` in the background.
     */
    fun schedule(
        sdkInt: Int,
        canScheduleExactAlarms: Boolean,
        scheduleExact: () -> Unit,
        scheduleInexact: () -> Unit,
        cancelExisting: () -> Unit = {},
    ): Boolean {
        val requiresExactForFgs = sdkInt >= Build.VERSION_CODES.S
        if (requiresExactForFgs && !canScheduleExactAlarms) {
            cancelExisting()
            return false
        }
        try {
            scheduleExact()
            return true
        } catch (_: SecurityException) {
            if (requiresExactForFgs) {
                cancelExisting()
                return false
            }
        } catch (_: Exception) {
            return false
        }
        return try {
            scheduleInexact()
            true
        } catch (_: Exception) {
            false
        }
    }

    /**
     * Guards background foreground-service recovery against OS background-start
     * restrictions (including `ForegroundServiceStartNotAllowedException`, which
     * extends [IllegalStateException] on Android 12+) if exact-alarm permission
     * was revoked after scheduling.
     */
    fun startRecoverySafely(
        startForegroundRecovery: () -> Unit,
        onBlocked: (Exception) -> Unit = {},
    ): Boolean = try {
        startForegroundRecovery()
        true
    } catch (error: IllegalStateException) {
        onBlocked(error)
        false
    } catch (error: SecurityException) {
        onBlocked(error)
        false
    }
}

internal object GatewayAlarm {
    private const val REQUEST_CODE = 49022

    fun schedule(context: Context, deadlineEpochMillis: Long): Boolean {
        val manager = context.getSystemService(AlarmManager::class.java) ?: return false
        val pendingIntent = pendingIntent(context)
        val canExact = Build.VERSION.SDK_INT < Build.VERSION_CODES.S ||
            manager.canScheduleExactAlarms()
        return GatewayAlarmPolicy.schedule(
            sdkInt = Build.VERSION.SDK_INT,
            canScheduleExactAlarms = canExact,
            scheduleExact = {
                manager.setExactAndAllowWhileIdle(
                    AlarmManager.RTC_WAKEUP,
                    deadlineEpochMillis,
                    pendingIntent,
                )
            },
            scheduleInexact = {
                manager.setAndAllowWhileIdle(
                    AlarmManager.RTC_WAKEUP,
                    deadlineEpochMillis,
                    pendingIntent,
                )
            },
            cancelExisting = {
                runCatching { manager.cancel(pendingIntent) }
            },
        )
    }

    fun cancel(context: Context) {
        val manager = context.getSystemService(AlarmManager::class.java) ?: return
        manager.cancel(pendingIntent(context))
    }

    private fun pendingIntent(context: Context): PendingIntent =
        PendingIntent.getBroadcast(
            context,
            REQUEST_CODE,
            Intent(context, GatewayAlarmReceiver::class.java),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
}
