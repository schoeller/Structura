package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Pose/depth time-mismatch gate (precision review C): a packet pairs the
 * CURRENT camera pose with a depth image of its own timestamp. When the gap
 * between the two exceeds 2× the measured fresh-depth interval, the pair is
 * torn — integrating an old depth image under a new pose smears geometry
 * along the camera path. The gate is a CaptureSettings boolean
 * (default ON), skipped until an interval is measured, honoured by BOTH the
 * live renderer (counted in FusionCounters.stalePairSkipped) and replay
 * (from the packet's frame/depth timestamps).
 */
class StalePairGateTest {

    private val W = 32
    private val H = 24

    private val settings = CaptureSettings(
        modeLabel = "stale-pair",
        voxelSizeMeters = 0.01f,
        minDepthMeters = 0.2f,
        maxDepthMeters = 3f,
        minConfidence = 0,
    )

    /** Aligned wall packet with explicit camera/depth timestamps. */
    private fun packet(tsNanos: Long, frameTsNanos: Long = tsNanos): RawFramePacket {
        val depth = PooledBuffer.allocate(W * 2 * H)
        val mm = 1000
        for (i in 0 until W * H) {
            depth.buffer.put((mm and 0xFF).toByte())
            depth.buffer.put(((mm shr 8) and 0xFF).toByte())
        }
        depth.buffer.flip()
        return RawFramePacket(
            packetId = tsNanos,
            frameTimestampNanos = frameTsNanos,
            depthTimestampNanos = tsNanos,
            cameraTimestampNanos = 0,
            trackingState = TrackingStates.TRACKING,
            pose = FramePose(0f, 0f, 0f, 0f, 0f, 0f, 1f),
            depthIntrinsics = Intrinsics(100f, 100f, W / 2f, H / 2f, W, H),
            cpuIntrinsics = null,
            depth = depth,
            depthWidth = W,
            depthHeight = H,
            depthRowStride = W * 2,
            confidence = null,
            confidenceRowStride = 0,
            cameraYuv = null,
            depthToCameraPixels = null,
            settings = settings,
        )
    }

    /**
     * A realistic cadence: three frames 33 ms apart with ALIGNED timestamps
     * (so the interval EMA arms at ≈33 ms), then a torn pair whose camera
     * frame is 500 ms newer than its depth image, then aligned again.
     */
    private fun cadence(): List<RawFramePacket> {
        val t0 = 1_000_000_000L
        val torn = 1_500_000_000L // depth ts; camera frame 500 ms ahead of it
        return listOf(
            packet(t0),
            packet(t0 + 33_000_000L),
            packet(t0 + 66_000_000L),
            packet(torn, frameTsNanos = torn + 500_000_000L),
            packet(t0 + 99_000_000L),
        )
    }

    @Test
    fun tornPairsAreSkippedWhenTheGateIsOn() {
        val outcome = FusionReplay.replaySequential(cadence().asSequence(), settings)
        assertEquals(5, outcome.frames)
        assertEquals("the torn pair is refused", 4, outcome.integrated)
        assertEquals(0, outcome.failedFrames)
        assertEquals("the skip is counted in the new counter", 1L, outcome.stalePairSkipped)
    }

    @Test
    fun gateOffIntegratesEveryPacket() {
        val outcome = FusionReplay.replaySequential(
            cadence().asSequence(), settings,
            ReplayOverrides(rejectStalePoseDepthPairs = false))
        assertEquals(5, outcome.frames)
        assertEquals(5, outcome.integrated)
        assertEquals(0L, outcome.stalePairSkipped)
        assertTrue("override is echoed in the applied recipe",
            outcome.overridesJson.contains("\"rejectStalePoseDepthPairs\":false"))
        assertFalse(outcome.appliedSettings.rejectStalePoseDepthPairs)
    }

    @Test
    fun unsetFrameTimestampIsNeverGated() {
        // frameTimestampNanos == 0 means the packet carries no camera-frame
        // timestamp (synthetic/legacy recordings): a huge depth timestamp
        // alone must not trip the gate.
        val aligned = listOf(
            packet(1_000_000_000L),
            packet(1_033_000_000L),
            packet(1_066_000_000L),
            packet(1_566_000_000L, frameTsNanos = 0),
        )
        val outcome = FusionReplay.replaySequential(aligned.asSequence(), settings)
        assertEquals(4, outcome.integrated)
        assertEquals(0L, outcome.stalePairSkipped)
    }

    @Test
    fun intervalNotYetMeasuredMeansGateOpen() {
        // The FIRST packet can never be gated — no interval is known yet.
        val outcome = FusionReplay.replaySequential(
            listOf(packet(5_000_000_000L, frameTsNanos = 9_000_000_000L)).asSequence(), settings)
        assertEquals(1, outcome.integrated)
        assertEquals(0L, outcome.stalePairSkipped)
    }

    @Test
    fun counterSnapshotCarriesTheNewKeyAndResets() {
        val c = FusionCounters()
        c.stalePairSkipped.set(7)
        assertEquals(7L, c.snapshot()["stalePairSkipped"])
        c.reset()
        assertEquals(0L, c.snapshot()["stalePairSkipped"])
        assertTrue(CaptureSettings().rejectStalePoseDepthPairs)
        assertTrue("field must round-trip through the settings JSON",
            CaptureSettings().toJson().contains("\"rejectStalePoseDepthPairs\":true"))
    }

    // ── live equivalence of the gate's interval (review item: live vs replay
    //    frame-time gate) ───────────────────────────────────────────────────

    /**
     * The LIVE gate, verbatim from ArDepthRenderer.copyDepth: the fresh-depth
     * interval is a float, the EMA lives in the ×100 integer-truncated
     * counter ([FusionCounters.emaMs]) and the gate reads it back ÷100.
     */
    private class LiveGate {
        val counters = FusionCounters()
        var lastDepthTs = 0L

        /** Returns true when live would SKIP the pair (depth ts, frame ts). */
        fun skips(depthTs: Long, frameTs: Long): Boolean {
            if (lastDepthTs != 0L && depthTs > lastDepthTs) {
                val intervalMs = (depthTs - lastDepthTs) / 1e6f
                counters.emaMs(counters.depthIntervalMsAvg, intervalMs)
            }
            lastDepthTs = depthTs
            val intervalMs = counters.depthIntervalMsAvg.get() / 100.0
            if (intervalMs > 0.0) {
                val gapMs = Math.abs(frameTs - depthTs) / 1e6
                if (gapMs > 2.0 * intervalMs) return true
            }
            return false
        }
    }

    /**
     * A 30 fps cadence (33 333 333 ns) whose interval EMA does not divide
     * evenly by 10 ms, then a pair whose pose/depth gap sits BETWEEN the
     * live limit (2 × the truncated ×100 EMA) and the unquantized limit:
     * live skips it, and so must the replay.
     */
    @Test
    fun replayGateUsesTheLiveQuantizedIntervalAtTheBoundary() {
        val step = 33_333_333L
        val t0 = 1_000_000_000L
        val boundaryDepthTs = t0 + 3 * step
        val gap = 66_662_000L // 66.662 ms
        val packets = listOf(
            packet(t0),
            packet(t0 + step),
            packet(t0 + 2 * step),
            packet(boundaryDepthTs, frameTsNanos = boundaryDepthTs + gap),
        )

        // The live gate on the same timestamps: armed by the third interval,
        // and it refuses the boundary pair.
        val live = LiveGate()
        val liveSkips = packets.map { live.skips(it.depthTimestampNanos, it.frameTimestampNanos) }
        assertEquals(listOf(false, false, false, true), liveSkips)
        val quantizedLimitMs = 2.0 * (live.counters.depthIntervalMsAvg.get() / 100.0)
        val unquantizedLimitMs = 2.0 * (3 * step / 1e6)
        val gapMs = gap / 1e6
        assertTrue("the case sits between the two limits: quantized < gap < unquantized",
            quantizedLimitMs < gapMs && gapMs < unquantizedLimitMs)

        // The replay gate decides exactly like live.
        val outcome = FusionReplay.replaySequential(packets.asSequence(), settings)
        assertEquals(4, outcome.frames)
        assertEquals("the boundary pair is refused exactly like live", 3, outcome.integrated)
        assertEquals(1L, outcome.stalePairSkipped)
        assertEquals(0, outcome.failedFrames)
    }
}
