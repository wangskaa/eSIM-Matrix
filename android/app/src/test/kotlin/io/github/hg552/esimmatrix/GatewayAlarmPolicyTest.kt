package io.github.hg552.esimmatrix

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class GatewayAlarmPolicyTest {
    @Test
    fun android12WithoutExactAlarmPermissionReturnsFalseAndNeverSchedulesInexact() {
        var exactCalls = 0
        var inexactCalls = 0
        var cancelCalls = 0

        val scheduled = GatewayAlarmPolicy.schedule(
            sdkInt = 31,
            canScheduleExactAlarms = false,
            scheduleExact = { exactCalls++ },
            scheduleInexact = { inexactCalls++ },
            cancelExisting = { cancelCalls++ },
        )

        assertFalse(scheduled)
        assertEquals(0, exactCalls)
        assertEquals(0, inexactCalls)
        assertEquals(1, cancelCalls)
    }

    @Test
    fun android12ExactAlarmSecurityExceptionReturnsFalseAndNeverSchedulesInexact() {
        var exactCalls = 0
        var inexactCalls = 0
        var cancelCalls = 0

        val scheduled = GatewayAlarmPolicy.schedule(
            sdkInt = 31,
            canScheduleExactAlarms = true,
            scheduleExact = {
                exactCalls++
                throw SecurityException("exact alarm revoked")
            },
            scheduleInexact = { inexactCalls++ },
            cancelExisting = { cancelCalls++ },
        )

        assertFalse(scheduled)
        assertEquals(1, exactCalls)
        assertEquals(0, inexactCalls)
        assertEquals(1, cancelCalls)
    }

    @Test
    fun android12WithExactAlarmPermissionSchedulesExactAlarm() {
        var exactCalls = 0
        var inexactCalls = 0
        var cancelCalls = 0

        val scheduled = GatewayAlarmPolicy.schedule(
            sdkInt = 33,
            canScheduleExactAlarms = true,
            scheduleExact = { exactCalls++ },
            scheduleInexact = { inexactCalls++ },
            cancelExisting = { cancelCalls++ },
        )

        assertTrue(scheduled)
        assertEquals(1, exactCalls)
        assertEquals(0, inexactCalls)
        assertEquals(0, cancelCalls)
    }

    @Test
    fun preAndroid12FallsBackToInexactWhenExactThrowsSecurityException() {
        var exactCalls = 0
        var inexactCalls = 0
        var cancelCalls = 0

        val scheduled = GatewayAlarmPolicy.schedule(
            sdkInt = 30,
            canScheduleExactAlarms = false,
            scheduleExact = {
                exactCalls++
                throw SecurityException("oem restriction")
            },
            scheduleInexact = { inexactCalls++ },
            cancelExisting = { cancelCalls++ },
        )

        assertTrue(scheduled)
        assertEquals(1, exactCalls)
        assertEquals(1, inexactCalls)
        assertEquals(0, cancelCalls)
    }

    @Test
    fun startRecoverySafelyCatchesIllegalStateAndSecurityExceptions() {
        val blocked = mutableListOf<String>()

        assertTrue(
            GatewayAlarmPolicy.startRecoverySafely(
                startForegroundRecovery = {},
                onBlocked = { blocked.add(it.message.orEmpty()) },
            ),
        )
        assertFalse(
            GatewayAlarmPolicy.startRecoverySafely(
                startForegroundRecovery = {
                    throw IllegalStateException("ForegroundServiceStartNotAllowedException")
                },
                onBlocked = { blocked.add(it.message.orEmpty()) },
            ),
        )
        assertFalse(
            GatewayAlarmPolicy.startRecoverySafely(
                startForegroundRecovery = {
                    throw SecurityException("fgs denied")
                },
                onBlocked = { blocked.add(it.message.orEmpty()) },
            ),
        )

        assertEquals(
            listOf("ForegroundServiceStartNotAllowedException", "fgs denied"),
            blocked,
        )
    }

    @Test
    fun isServiceConfiguredToRunRequiresExplicitlyEnabledFeature() {
        assertFalse(
            GatewayBootReceiver.isServiceConfiguredToRun(
                gatewayEnabled = false,
                smsEnabled = false,
            ),
        )
        assertTrue(
            GatewayBootReceiver.isServiceConfiguredToRun(
                gatewayEnabled = true,
                smsEnabled = false,
            ),
        )
        assertTrue(
            GatewayBootReceiver.isServiceConfiguredToRun(
                gatewayEnabled = false,
                smsEnabled = true,
            ),
        )
    }
}
