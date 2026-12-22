package io.github.hg552.esimmatrix.vowifi

import java.util.UUID

/**
 * Main-thread owned recovery policy mirroring iOS VowifiRecoveryPolicy.swift.
 * Keeps lifecycle/network triggers coalesced without mutating an active call.
 */
internal class VowifiRecoveryPolicy {
    enum class Reason(val wireName: String) {
        FOREGROUND("foreground"),
        NETWORK_CHANGED("network_changed"),
    }

    data class Ticket(
        val runId: UUID,
        val revision: Long,
        val reason: Reason,
    )

    private var runId: UUID? = null
    private var ready = false
    private var background = false
    private var hasPathSnapshot = false
    private var revision = 0L
    private var pending: Reason? = null

    val ticket: Ticket?
        get() {
            val activeRun = runId ?: return null
            val reason = pending ?: return null
            if (!ready || background) return null
            return Ticket(activeRun, revision, reason)
        }

    fun begin(runId: UUID, cardOnly: Boolean) {
        stop()
        this.runId = if (cardOnly) null else runId
    }

    fun stop() {
        runId = null
        ready = false
        pending = null
        revision += 1
    }

    fun started(runId: UUID) {
        if (this.runId != runId) return
        ready = true
    }

    fun enteredBackground() {
        if (background) return
        background = true
        revision += 1
    }

    fun enteredForeground() {
        if (!background) return
        background = false
        request(Reason.FOREGROUND)
    }

    /** First network callback establishes baseline only, never a reconnect trigger. */
    fun pathUpdated(changed: Boolean) {
        val hadBaseline = hasPathSnapshot
        hasPathSnapshot = true
        if (!hadBaseline || !changed) return
        request(Reason.NETWORK_CHANGED)
    }

    fun take(expected: Ticket): Boolean {
        if (ticket != expected) return false
        pending = null
        return true
    }

    private fun request(reason: Reason) {
        if (runId == null) return
        if (pending != Reason.FOREGROUND) {
            pending = reason
        }
        revision += 1
    }
}
