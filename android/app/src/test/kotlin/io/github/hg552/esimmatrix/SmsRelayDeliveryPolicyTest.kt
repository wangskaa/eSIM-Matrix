package io.github.hg552.esimmatrix

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

class SmsRelayDeliveryPolicyTest {
    @Test
    fun wakeLockTimeoutCoversWorstCaseCfWorkerRetriesAndSecondaryCopy() {
        val backoffTotalMs = SmsRelayDeliveryPolicy.retryBackoffMillis.sum()
        val cfAttempts = SmsRelayDeliveryPolicy.retryBackoffMillis.size
        val worstCaseCfWithSecondaryMs =
            cfAttempts * SmsRelayDeliveryPolicy.CF_WORKER_ATTEMPT_TIMEOUT_MS +
                backoffTotalMs +
                SmsRelayDeliveryPolicy.WEBHOOK_OR_TELEGRAM_ATTEMPT_TIMEOUT_MS +
                SmsRelayDeliveryPolicy.DELIVERY_FINISH_RESERVE_MS

        assertTrue(
            "SMS wake lock (${SmsRelayDeliveryPolicy.SMS_WAKE_LOCK_TIMEOUT_MS}ms) " +
                "must cover worst-case CF Worker delivery (${worstCaseCfWithSecondaryMs}ms)",
            SmsRelayDeliveryPolicy.SMS_WAKE_LOCK_TIMEOUT_MS >= worstCaseCfWithSecondaryMs,
        )
    }

    @Test
    fun retryLoopStopsEarlyWhenRemainingWakeLockBudgetIsInsufficient() {
        val nowMs = AtomicLong(0L)
        val startNanos = 0L
        // Tight budget: 45s total, each CF Worker attempt burns 16s.
        // Attempt 0: 0..16s (remaining 29s)
        // Retry 1: needs 2s + 16s + 2s = 20s <= 29s -> runs 18..34s (remaining 11s)
        // Retry 2: needs 5s + 16s + 2s = 23s > 11s -> must stop before WakeLock expires!
        val deadlineNanos = TimeUnit.MILLISECONDS.toNanos(45_000L)
        var attempts = 0
        var budgetExhaustedCalls = 0

        val error = SmsRelayDeliveryPolicy.runWithRetryBudget(
            attemptTimeoutMs = SmsRelayDeliveryPolicy.CF_WORKER_ATTEMPT_TIMEOUT_MS,
            deadlineNanos = startNanos + deadlineNanos,
            clockNanos = { TimeUnit.MILLISECONDS.toNanos(nowMs.get()) },
            sleepMillis = { delayMs -> nowMs.addAndGet(delayMs) },
            onBudgetExhausted = { _, _ -> budgetExhaustedCalls++ },
        ) {
            attempts++
            nowMs.addAndGet(SmsRelayDeliveryPolicy.CF_WORKER_ATTEMPT_TIMEOUT_MS)
            "network_error" to false
        }

        assertEquals("network_error", error)
        assertEquals(2, attempts)
        assertEquals(1, budgetExhaustedCalls)
        assertTrue(nowMs.get() < 45_000L)
    }

    @Test
    fun retryLoopRunsAllFourAttemptsWithinDefaultSmsWakeLockBudget() {
        val nowMs = AtomicLong(0L)
        val deadlineNanos = TimeUnit.MILLISECONDS.toNanos(
            SmsRelayDeliveryPolicy.SMS_WAKE_LOCK_TIMEOUT_MS,
        )
        var attempts = 0

        val error = SmsRelayDeliveryPolicy.runWithRetryBudget(
            attemptTimeoutMs = SmsRelayDeliveryPolicy.CF_WORKER_ATTEMPT_TIMEOUT_MS,
            deadlineNanos = deadlineNanos,
            clockNanos = { TimeUnit.MILLISECONDS.toNanos(nowMs.get()) },
            sleepMillis = { delayMs -> nowMs.addAndGet(delayMs) },
        ) {
            attempts++
            nowMs.addAndGet(SmsRelayDeliveryPolicy.CF_WORKER_ATTEMPT_TIMEOUT_MS)
            "http_502" to false
        }

        assertEquals("http_502", error)
        assertEquals(SmsRelayDeliveryPolicy.retryBackoffMillis.size, attempts)
        assertTrue(nowMs.get() < SmsRelayDeliveryPolicy.SMS_WAKE_LOCK_TIMEOUT_MS)
    }

    @Test
    fun deliverCallAlertsWaitsForSlowerSecondaryChannelBeforeReturning() {
        val secondaryFinished = AtomicBoolean(false)
        val primaryFinished = CountDownLatch(1)
        val deadlineNanos = System.nanoTime() + TimeUnit.SECONDS.toNanos(10)

        val result = SmsRelayDeliveryPolicy.deliverCallAlerts(
            deadlineNanos = deadlineNanos,
            sendPrimary = {
                primaryFinished.countDown()
                null
            },
            sendSecondary = {
                primaryFinished.await(2, TimeUnit.SECONDS)
                Thread.sleep(60L)
                secondaryFinished.set(true)
                null
            },
        )

        assertTrue(secondaryFinished.get())
        assertNull(result.primaryError)
        assertNull(result.secondaryError)
    }

    @Test
    fun deliverCallAlertsStillWaitsAndReportsSecondaryErrorWhenPrimaryFails() {
        val secondaryFinished = AtomicBoolean(false)
        val deadlineNanos = System.nanoTime() + TimeUnit.SECONDS.toNanos(10)

        val result = SmsRelayDeliveryPolicy.deliverCallAlerts(
            deadlineNanos = deadlineNanos,
            sendPrimary = {
                throw TelegramBotException("telegram_network_error")
            },
            sendSecondary = {
                Thread.sleep(40L)
                secondaryFinished.set(true)
                "http_503"
            },
        )

        assertTrue(secondaryFinished.get())
        assertEquals("telegram_network_error", result.primaryError)
        assertEquals("http_503", result.secondaryError)
    }

    @Test
    fun deliverCallAlertsReportsSecondaryTimeoutWhenBudgetExpires() {
        val releaseSecondary = CountDownLatch(1)
        val deadlineNanos = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(1_080L)

        try {
            val result = SmsRelayDeliveryPolicy.deliverCallAlerts(
                deadlineNanos = deadlineNanos,
                sendPrimary = { null },
                sendSecondary = {
                    releaseSecondary.await(2, TimeUnit.SECONDS)
                    null
                },
            )

            assertNull(result.primaryError)
            assertEquals("secondary_timeout", result.secondaryError)
            assertFalse(releaseSecondary.count == 0L)
        } finally {
            releaseSecondary.countDown()
        }
    }

    @Test
    fun deliverCallAlertsReportsQueueFullWhenBoundedSecondaryExecutorRejects() {
        val saturated = ThreadPoolExecutor(
            1,
            1,
            1L,
            TimeUnit.SECONDS,
            LinkedBlockingQueue(1),
            ThreadPoolExecutor.AbortPolicy(),
        )
        val blocker = CountDownLatch(1)
        try {
            // Fill the single worker thread + single queue slot so the next submit rejects.
            saturated.submit { blocker.await(2, TimeUnit.SECONDS) }
            saturated.submit { blocker.await(2, TimeUnit.SECONDS) }

            val result = SmsRelayDeliveryPolicy.deliverCallAlerts(
                deadlineNanos = System.nanoTime() + TimeUnit.SECONDS.toNanos(5),
                sendPrimary = { null },
                sendSecondary = { null },
                secondaryExecutor = saturated,
            )

            assertNull(result.primaryError)
            assertEquals("queue_full", result.secondaryError)
        } finally {
            blocker.countDown()
            saturated.shutdownNow()
        }
    }

    @Test
    fun webhookAndCfWorkerClientsRejectControlCharactersAndCrlfHeaderInjection() {
        assertTrue(SmsRelayWebhookClient.isHeaderSafeToken("valid_Token-1234567890_ok"))
        assertFalse(SmsRelayWebhookClient.isHeaderSafeToken(""))
        assertFalse(SmsRelayWebhookClient.isHeaderSafeToken("bad token with space"))
        assertFalse(SmsRelayWebhookClient.isHeaderSafeToken("tok\r\nX-Injected: 1"))
        assertFalse(SmsRelayWebhookClient.isHeaderSafeToken("tok\nEvil: 1"))

        var caughtInvalidToken = false
        try {
            SmsRelayWebhookClient.post(
                endpoint = "http://127.0.0.1:9787/webhook",
                token = "smuggle\r\nContent-Length: 0\r\n\r\nPOST /evil HTTP/1.1",
                payload = "{}",
            )
        } catch (e: IllegalArgumentException) {
            caughtInvalidToken = e.message == "invalid_token"
        }
        assertTrue(caughtInvalidToken)

        val cfResult = SmsRelayCfWorkerClient.post(
            endpoint = "https://relay.example.workers.dev",
            channelId = "ch_1\r\nX-Injected: true",
            secretKey = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
            sender = "10086",
            body = "OTP 123456",
            origin = SmsRelayOrigin(null, 0, "CMCC"),
            receivedAtMillis = 1700000000000L,
        )
        assertEquals("invalid_channel", cfResult)
    }
}
