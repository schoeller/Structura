package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** Pure state-machine contracts; no Android or ARCore objects are loaded. */
class FinishRequestTest {
    @Test
    fun finishIsClaimedOnceAcrossRepeatedGlFrames() {
        val request = StructuraCapturePlugin.FinishRequest()
        assertTrue(request.tryClaim())
        repeat(20) { assertFalse(request.tryClaim()) }
    }

    @Test
    fun cancellationPreventsLaterClaimAndCompletion() {
        val request = StructuraCapturePlugin.FinishRequest()
        var completions = 0
        var failures = 0
        request.onComplete = { completions++ }
        request.onFail = { code, _ ->
            assertEquals("cancelled", code)
            failures++
        }
        assertTrue(request.tryClaim())
        request.fail("cancelled", "test cancellation")
        assertFalse(request.tryClaim())
        request.complete(ByteArray(0), ByteArray(0), null, null)
        request.fail("cancelled", "duplicate")
        assertEquals(0, completions)
        assertEquals(1, failures)
        assertEquals(0L, request.latch.count)
    }

    @Test
    fun settlementCleanupRunsOnceOutsideTheRequestMonitor() {
        val request = StructuraCapturePlugin.FinishRequest()
        val cleanup = java.util.concurrent.atomic.AtomicInteger()
        val monitorHeld = java.util.concurrent.atomic.AtomicBoolean(false)
        request.onFirstSettle = {
            // A competing thread can acquire the request monitor immediately if
            // the settlement callback is correctly invoked after releasing it.
            val lock = CountDownLatch(1)
            val competing = Thread {
                synchronized(request) { lock.countDown() }
            }
            competing.start()
            monitorHeld.set(!lock.await(2, TimeUnit.SECONDS))
            competing.join(2000)
            cleanup.incrementAndGet()
        }
        repeat(4) { request.fail("cancelled", "test cancellation") }
        assertEquals(1, cleanup.get())
        assertFalse("cleanup must not hold the request monitor", monitorHeld.get())
    }
}
