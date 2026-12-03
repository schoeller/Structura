package com.sinhaankur.structura

import org.junit.Assert.assertArrayEquals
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

    @Test
    fun featurePointsRideFinishAndCheckpointResultsOnlyWhenPresent() {
        // No features captured → the keys are ABSENT (never null-valued).
        val empty = StructuraCapturePlugin.FinishRequest()
        var emptyResult: Map<String, Any>? = null
        empty.onComplete = { emptyResult = it }
        empty.complete(ByteArray(0), ByteArray(0), null, null)
        assertFalse(emptyResult!!.containsKey("featurePointCount"))
        assertFalse(emptyResult!!.containsKey("featurePoints"))

        // A captured snapshot rides as Int count + float32 LE XYZ bytes.
        val withFeatures = StructuraCapturePlugin.FinishRequest()
        var result: Map<String, Any>? = null
        withFeatures.onComplete = { result = it }
        val bytes = FeaturePointCloud.xyzFloat32Bytes(
            floatArrayOf(1f, 2f, 3f, -4f, -5f, -6f))
        withFeatures.complete(
            ByteArray(0), ByteArray(0), null, null,
            featurePointCount = 2, featurePoints = bytes)
        assertEquals(2, result!!["featurePointCount"])
        assertTrue(result!!["featurePoints"] is ByteArray)
        assertArrayEquals(bytes, result!!["featurePoints"] as ByteArray)

        // Checkpoints use the same request path — same contract.
        val checkpoint = StructuraCapturePlugin.FinishRequest(isCheckpoint = true)
        var checkpointResult: Map<String, Any>? = null
        checkpoint.onComplete = { checkpointResult = it }
        checkpoint.complete(
            ByteArray(0), ByteArray(0), null, null,
            featurePointCount = 1, featurePoints = FeaturePointCloud.xyzFloat32Bytes(
                floatArrayOf(0f, 0f, 0f)))
        assertEquals(1, checkpointResult!!["featurePointCount"])
    }
}
