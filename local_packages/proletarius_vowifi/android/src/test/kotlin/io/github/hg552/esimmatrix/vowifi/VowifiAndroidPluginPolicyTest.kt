package io.github.hg552.esimmatrix.vowifi

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.UUID

class VowifiAndroidPluginPolicyTest {
    @Test
    fun emergencyNumbersAreRejected() {
        assertTrue(VowifiEmergencyGuard.isEmergencyNumber("112"))
        assertTrue(VowifiEmergencyGuard.isEmergencyNumber("911"))
        assertTrue(VowifiEmergencyGuard.isEmergencyNumber("999"))
        assertTrue(VowifiEmergencyGuard.isEmergencyNumber(" 110 "))
        assertNotNull(VowifiEmergencyGuard.validateDialTarget("999"))
        assertNotNull(VowifiEmergencyGuard.validateDialTarget("   "))
        assertNull(VowifiEmergencyGuard.validateDialTarget("+447700900123"))
        assertFalse(VowifiEmergencyGuard.isEmergencyNumber("+447700900123"))
    }

    @Test
    fun recoveryPolicyIgnoresBaselineAndCoalescesForeground() {
        val policy = VowifiRecoveryPolicy()
        val runId = UUID.randomUUID()
        policy.begin(runId, cardOnly = false)
        policy.started(runId)

        // First network snapshot is baseline only.
        policy.pathUpdated(changed = true)
        assertNull(policy.ticket)

        // Subsequent path change arms a network_changed ticket.
        policy.pathUpdated(changed = true)
        val netTicket = policy.ticket
        assertNotNull(netTicket)
        assertEquals(VowifiRecoveryPolicy.Reason.NETWORK_CHANGED, netTicket!!.reason)
        assertTrue(policy.take(netTicket))
        assertNull(policy.ticket)

        // Background suppresses delivery until foreground resumes.
        policy.enteredBackground()
        policy.pathUpdated(changed = true)
        assertNull(policy.ticket)

        policy.enteredForeground()
        val fgTicket = policy.ticket
        assertNotNull(fgTicket)
        assertEquals(VowifiRecoveryPolicy.Reason.FOREGROUND, fgTicket!!.reason)
    }
}
