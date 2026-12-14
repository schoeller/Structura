package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The mini-map payloads ([ScanFusion.lastWalkPathXZ],
 * [ScanFusion.lastGridExtentMeters]): a walked path sampled on the 5 cm
 * cadence from the camera's ground position (the Scan3D convention), bounded
 * in memory by wholesale decimation, the fused grid's bounds converted from
 * lattice indices to world metres, and the progress-event keys that carry
 * both to the Dart scan screen.
 *
 * The mini-map WIDGET itself is Dart (test/capture_mini_map_test.dart); the
 * drawing is not covered here.
 */
class WalkPathMiniMapTest {

    // ── the path accumulator ────────────────────────────────────────────────

    @Test
    fun pathKeepsPointsOnTheFiveCentimetreCadence() {
        val p = WalkPath()
        // First position always lands…
        p.note(0f, 0f)
        // …an 8 cm move adds one point…
        p.note(0.08f, 0f)
        // …a 4 cm move from there adds NOTHING…
        p.note(0.12f, 0f)
        // …and a 7.2 cm diagonal move adds one.
        p.note(0.16f, 0.06f)
        val path = p.snapshot()
        assertEquals(3, p.pointCount)
        // The positions arrive as Float (the pose's translation): 0.08f is
        // 0.0799999982… as a double, so these allow Float rounding.
        assertEquals(0.0, path[0], 1e-9)
        assertEquals(0.0, path[1], 1e-9)
        assertEquals(0.08, path[2], 1e-6)
        assertEquals(0.16, path[4], 1e-6)
        assertEquals(0.06, path[5], 1e-6)
    }

    @Test
    fun clearStartsANewPath() {
        val p = WalkPath()
        p.note(0f, 0f)
        p.note(5f, 5f)
        p.clear()
        p.note(1f, 1f)
        assertEquals(1, p.pointCount)
        assertEquals(1.0, p.snapshot()[0], 1e-9)
    }

    @Test
    fun thePathStaysBoundedByDecimation() {
        // 150 m of walking at 6 cm steps: the accumulator must stay at the
        // point cap (wholesale decimation), never grow without bound.
        val p = WalkPath()
        var x = 0f
        repeat(2500) {
            x += 0.06f
            p.note(x, 0f)
        }
        assertTrue("bounded at the cap, not at 2500 points",
            p.pointCount <= 1200)
        // The newest point always survives decimation: the path still ends
        // where the walk ended.
        val snap = p.snapshot()
        // The walk itself was accumulated in Float (2500 × 0.06f ends at
        // 149.99715, not 150.0): the path ends at EXACTLY the last position
        // noted.
        assertEquals(x.toDouble(), snap[snap.size - 2], 0.0)
        // The oldest point survives too: the walk's start is still drawn.
        assertEquals(0.06, snap[0], 1e-6)
    }

    // ── the grid extent ─────────────────────────────────────────────────────

    /** Constant-depth wall packet at z = 1 m, camera at (x, 0, z). */
    private fun packetAt(s: CaptureSettings, x: Float, z: Float, ts: Long): RawFramePacket {
        val w = 32; val h = 24
        val depth = PooledBuffer.allocate(w * 2 * h)
        val mm = 1000
        for (i in 0 until w * h) {
            depth.buffer.put((mm and 0xFF).toByte())
            depth.buffer.put(((mm shr 8) and 0xFF).toByte())
        }
        depth.buffer.flip()
        return RawFramePacket(
            packetId = ts,
            frameTimestampNanos = ts,
            depthTimestampNanos = ts,
            cameraTimestampNanos = 0,
            trackingState = TrackingStates.TRACKING,
            pose = FramePose(x, 0f, z, 0f, 0f, 0f, 1f),
            depthIntrinsics = Intrinsics(100f, 100f, w / 2f, h / 2f, w, h),
            cpuIntrinsics = null,
            depth = depth,
            depthWidth = w,
            depthHeight = h,
            depthRowStride = w * 2,
            confidence = null,
            confidenceRowStride = 0,
            cameraYuv = null,
            depthToCameraPixels = null,
            settings = s,
        )
    }

    @Test
    fun extentIsTheGridBoundsInWorldMetres() {
        val settings = CaptureSettings(modeLabel = "mini-map-extent")
        val grid = TsdfGrid(settings)
        grid.integrate(packetAt(settings, 0f, 0f, ts = 1L))
        val bounds = grid.boundsIndices()!!
        val ext = grid.extentMeters()!!
        val vs = grid.settings.voxelSizeMeters.toDouble()
        assertEquals(bounds[0] * vs, ext[0], 1e-6)
        assertEquals(bounds[1] * vs, ext[1], 1e-6)
        assertEquals(bounds[2] * vs, ext[2], 1e-6)
        assertEquals((bounds[3] + 1) * vs, ext[3], 1e-6)
        assertEquals((bounds[4] + 1) * vs, ext[4], 1e-6)
        assertEquals((bounds[5] + 1) * vs, ext[5], 1e-6)
        // An EMPTY grid has no extent (nothing to draw).
        val empty = TsdfGrid(CaptureSettings(modeLabel = "mini-map-empty"))
        assertEquals(null, empty.extentMeters())
    }

    // ── the ScanFusion wiring ────────────────────────────────────────────────
    //
    // The worker wiring itself ([process] → [ScanFusion.noteCameraPosition] →
    // [WalkPath.note]; [maybeEmitProgress] → snapshot + extent publication)
    // is NOT JVM-testable: [maybeEmitProgress] posts through
    // android.os.Looper — the same reason [ScanFusion.voxelFillRatio] was
    // extracted as a pure function (see its KDoc). What CAN be pinned here is
    // everything the wiring calls into: [WalkPath], [TsdfGrid.extentMeters]
    // and the [ProgressEventBuilder] keys below.

    // ── the progress-event keys ─────────────────────────────────────────────

    @Test
    fun theProgressEventCarriesBothPayloads() {
        val map = ProgressEventBuilder.build(
            coverage = 0.5, frameCount = 1, vertexCount = 10,
            frameMsAvg = 1f, frameMsMax = 1f,
            counters = FusionCounters(), stats = SessionStats(),
            voxelFill = 0.25, voxelCapReached = false,
            spatial = SpatialCoverage(FloatArray(8), 0f, 0f),
            cameraYawDeg = 0.0,
            walkPathXZ = doubleArrayOf(0.0, 0.0, 0.1, 0.0),
            gridExtentMeters = doubleArrayOf(-1.0, 0.0, -1.0, 1.0, 2.0, 1.0),
        )
        assertEquals(listOf(0.0, 0.0, 0.1, 0.0), map["walkPathXZ"])
        assertEquals(
            listOf(-1.0, 0.0, -1.0, 1.0, 2.0, 1.0), map["gridExtentMeters"])
    }
}
