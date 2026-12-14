package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The distance weight (distant Android depth counts less): the pure factor
 * [CaptureSettings.distanceWeightScale], the switches that restore the old
 * behaviour, the presets' relationship to it, and the integration-level
 * discount on a far wall (the same wall fused with the weight on and off —
 * every voxel weighs exactly the factor less).
 *
 * The shipped defaults (full weight to 4 m, linear to a 0.25 floor at 6 m)
 * follow the measured confidence collapse on three Android STR1 recordings
 * measured offline (normalised mean confidence ≈0.41 at 3–4 m, ≈0.19 at
 * 4–5 m, ≈0.06 past 6 m; the residual metric itself is flat; the measurement
 * script is kept with the project records, not in the repo) plus Scan3D's
 * claim that Android depth is unreliable past ≈3 m and is dropped past 4 m —
 * Structura discounts instead of dropping.
 */
class DistanceWeightTest {

    /**
     * The settings under test. The band below is EXPLICIT (3–6 m): the
     * factor tests pin the shape of the curve, not the shipped defaults
     * (start 4 m), so they stay valid if the defaults move.
     */
    private fun s(
        enabled: Boolean = true,
        start: Float = 3f,
        end: Float = 6f,
        floor: Float = 0.25f,
    ): CaptureSettings = CaptureSettings(
        modeLabel = "distance-weight",
        distanceWeightEnabled = enabled,
        distanceWeightStartMeters = start,
        distanceWeightEndMeters = end,
        distanceWeightFloor = floor,
    )

    // ── the pure factor ─────────────────────────────────────────────────────

    @Test
    fun fullWeightInsideTheStartDistance() {
        val s = s()
        assertEquals(1f, s.distanceWeightScale(0.2f), 1e-6f)
        assertEquals(1f, s.distanceWeightScale(2.9f), 1e-6f)
        // the boundary is inclusive: Object's 2.5 m maximum must stay full
        assertEquals(1f, s.distanceWeightScale(3f), 1e-6f)
    }

    @Test
    fun linearFalloffBetweenStartAndEnd() {
        val s = s()
        // halfway between 3 and 6 m: 1 + (0.25 − 1)·0.5 = 0.625
        assertEquals(0.625f, s.distanceWeightScale(4.5f), 1e-6f)
        // one third of the band: 1 − 0.75/3 = 0.75 — already past the claim's
        // 4 m "less reliable" line, yet far from dropped
        assertEquals(0.75f, s.distanceWeightScale(4f), 1e-6f)
    }

    @Test
    fun floorBeyondTheEndDistance() {
        val s = s()
        assertEquals(0.25f, s.distanceWeightScale(6f), 1e-6f)
        assertEquals(0.25f, s.distanceWeightScale(12f), 1e-6f)
    }

    @Test
    fun offOrDegenerateBandRestoresTheOldBehaviour() {
        val off = s(enabled = false)
        assertEquals(1f, off.distanceWeightScale(8f), 1e-6f)
        // end == start is a legal (validated) degenerate band: factor 1
        val flat = s(start = 4f, end = 4f)
        assertEquals(1f, flat.distanceWeightScale(8f), 1e-6f)
    }

    // ── presets ─────────────────────────────────────────────────────────────

    @Test
    fun presetsKeepTheRangeGateAndTheWeight() {
        val room = CaptureSettings.forMode("room")
        assertTrue(room.distanceWeightEnabled)
        assertEquals(0.25f, room.distanceWeightScale(12f), 1e-6f)
        // Object's whole range (0.15–2.5 m) sits inside the start distance:
        // geometrically untouched by the weight
        val obj = CaptureSettings.forMode("object")
        assertEquals(1f, obj.distanceWeightScale(obj.maxDepthMeters), 1e-6f)
        val outdoor = CaptureSettings.forMode("outdoor")
        assertEquals(outdoor.distanceWeightFloor,
            outdoor.distanceWeightScale(outdoor.maxDepthMeters), 1e-6f)
    }

    // ── integration-level discount ──────────────────────────────────────────

    private val W = 32
    private val H = 24

    /** Constant-depth wall at [z] metres, confidence [conf] everywhere. */
    private fun wallPacket(grid: TsdfGrid, z: Float, conf: Int, ts: Long): RawFramePacket {
        val mm = (z * 1000f + 0.5f).toInt()
        val depth = PooledBuffer.allocate(W * 2 * H)
        for (i in 0 until W * H) {
            depth.buffer.put((mm and 0xFF).toByte())
            depth.buffer.put(((mm shr 8) and 0xFF).toByte())
        }
        depth.buffer.flip()
        val image = PooledBuffer.allocate(W * H).apply {
            buffer.put(ByteArray(W * H) { conf.toByte() })
            buffer.flip()
        }
        return RawFramePacket(
            packetId = ts,
            frameTimestampNanos = ts,
            depthTimestampNanos = ts,
            cameraTimestampNanos = 0,
            trackingState = TrackingStates.TRACKING,
            pose = FramePose(0f, 0f, 0f, 0f, 0f, 0f, 1f),
            depthIntrinsics = Intrinsics(100f, 100f, W / 2f, H / 2f, W, H),
            cpuIntrinsics = null,
            depth = depth,
            depthWidth = W,
            depthHeight = H,
            depthRowStride = W * 2,
            confidence = image,
            confidenceRowStride = W,
            cameraYuv = null,
            depthToCameraPixels = null,
            settings = grid.settings,
        )
    }

    /**
     * The same far wall (4.5 m: halfway through the 3–6 m band, factor
     * 0.625) fused once with the distance weight on and once with it off.
     * The weight scales every observation and so every voxel's weight; it
     * never moves a voxel, so the two grids hold the same keys and each
     * voxel weighs exactly the factor less. (A NEAR wall is no reference:
     * at 1 m the 2 cm pixel pitch lands several rays in one 3 cm voxel and
     * their weights add, at 4.5 m about one ray does.)
     */
    @Test
    fun aFarWallWeighsExactlyTheFactorLess() {
        val on = TsdfGrid(s())
        val off = TsdfGrid(s(enabled = false))
        on.integrate(wallPacket(on, 4.5f, conf = 200, ts = 1L))   // scale 0.625
        off.integrate(wallPacket(off, 4.5f, conf = 200, ts = 1L)) // scale 1
        assertTrue("voxels inserted", on.voxels.isNotEmpty())
        assertEquals("the weight scales observations, it never moves a voxel",
            off.voxels.keys, on.voxels.keys)
        for ((key, v) in on.voxels) {
            val full = off.voxels.getValue(key).weight
            assertEquals("voxel $key", 0.625f * full, v.weight, 1e-5f * maxOf(1f, full))
        }
    }

    @Test
    fun theDiscountIsCountedPerFrame() {
        val grid = TsdfGrid(s())
        grid.integrate(wallPacket(grid, 1f, conf = 200, ts = 1L))
        assertEquals("inside the start distance: nothing counted",
            0L, grid.integrationStats.distanceWeighted)
        val far = TsdfGrid(s())
        far.integrate(wallPacket(far, 8f, conf = 200, ts = 2L))
        assertTrue("past the end distance: every pixel counted",
            far.integrationStats.distanceWeighted > 0)
    }
}
