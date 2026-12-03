package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Distance-scaled depth-edge threshold (precision review B): the pixel is an
 * edge when the depth difference to a neighbour exceeds
 * max(edgeThresholdMinMeters, edgeThresholdRelative·z) instead of a
 * hard-coded 6 cm. 6 cm at 3 m is preserved (0.02·3); a 1 cm Object-scale
 * step at 0.5 m is now an edge (it was not before), and 10 cm of noise at
 * 8 m no longer is.
 */
class EdgeThresholdTest {

    private val W = 32
    private val H = 24

    private fun newGrid(maxDepthMeters: Float = 12f): TsdfGrid = TsdfGrid(
        CaptureSettings(
            modeLabel = "edge-thresh",
            voxelSizeMeters = 0.01f,
            minDepthMeters = 0.1f,
            maxDepthMeters = maxDepthMeters,
            // Confidence OFF: the test isolates the edge classification.
            minConfidence = 0,
            // Full pixel density so the whole step boundary is sampled.
            depthStepPixels = 1,
            // DROP makes an edge pixel observable: it leaves the frame and
            // is counted in depthStats.edgeDropped.
            edgePolicy = DepthEdgePolicy.DROP,
        ))

    /** Constant-depth packet: columns 0..split at zNear, the rest at zNear+step. */
    private fun twoLevelPacket(
        grid: TsdfGrid,
        zNear: Float,
        stepMeters: Float,
        split: Int = W / 2,
        ts: Long = 1L,
    ): RawFramePacket {
        val depth = PooledBuffer.allocate(W * 2 * H)
        val nearMm = (zNear * 1000f + 0.5f).toInt()
        val farMm = ((zNear + stepMeters) * 1000f + 0.5f).toInt()
        for (v in 0 until H) {
            for (u in 0 until W) {
                val mm = if (u <= split) nearMm else farMm
                depth.buffer.put((mm and 0xFF).toByte())
                depth.buffer.put(((mm shr 8) and 0xFF).toByte())
            }
        }
        depth.buffer.flip()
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
            confidence = null,
            confidenceRowStride = 0,
            cameraYuv = null,
            depthToCameraPixels = null,
            settings = grid.settings,
        )
    }

    private fun dropped(grid: TsdfGrid, packet: RawFramePacket): Long {
        grid.integrate(packet)
        assertTrue("frame produced observations", grid.integrationStats.observations > 0)
        return grid.depthStats.edgeDropped
    }

    // ── the threshold function itself ────────────────────────────────────────

    @Test
    fun thresholdValuesAtHalfThreeAndEightMeters() {
        val s = CaptureSettings()
        assertEquals(0.02f, s.edgeThresholdRelative)
        assertEquals(0.006f, s.edgeThresholdMinMeters)
        // 0.5 m: max(6 mm, 10 mm) = 10 mm — Object-scale steps are edges.
        assertEquals(0.010f, s.edgeThresholdMeters(0.5f), 1e-9f)
        // 3 m: max(6 mm, 60 mm) = 60 mm — the historical hard-coded value.
        assertEquals(0.060f, s.edgeThresholdMeters(3f), 1e-6f)
        // 8 m: max(6 mm, 160 mm) = 160 mm — distant noise is tolerated.
        assertEquals(0.160f, s.edgeThresholdMeters(8f), 1e-6f)
        // Both settings are sweepable through ReplayOverrides.
        val old = ReplayOverrides(edgeThresholdRelative = 0f, edgeThresholdMinMeters = 0.06f)
        assertEquals(0.06f, old.applyTo(s).edgeThresholdMeters(0.5f), 1e-9f)
        assertEquals(0.06f, old.applyTo(s).edgeThresholdMeters(8f), 1e-6f)
    }

    // ── classification flips near, holds far ─────────────────────────────────

    @Test
    fun oneCentimetreStepAtObjectRangeIsAnEdgeNow() {
        // 12 mm step at 0.5 m: above max(6, 0.02·500=10 mm) → edge pixels are
        // dropped. Under the old hard-coded 6 cm this step passed as smooth.
        val grid = newGrid()
        val droppedPx = dropped(grid, twoLevelPacket(grid, zNear = 0.5f, stepMeters = 0.012f))
        // The two sampled columns straddling the step (u=16 near-side with a
        // far right neighbour, u=17 far-side with a near left neighbour) over
        // all H rows.
        assertTrue("12 mm step at 0.5 m must classify as edge (dropped=$droppedPx)",
            droppedPx >= 2 * H)
    }

    @Test
    fun subThresholdStepAtObjectRangeIsStillSmooth() {
        // 8 mm step at 0.5 m: below the 10 mm threshold → nothing dropped.
        val grid = newGrid()
        val droppedPx = dropped(grid, twoLevelPacket(grid, zNear = 0.5f, stepMeters = 0.008f))
        assertEquals("8 mm step at 0.5 m stays below the 10 mm threshold", 0L, droppedPx)
    }

    @Test
    fun distantStepsAreNotEdgesAnymore() {
        // 100 mm step at 8 m: threshold 160 mm → kept. The old 6 cm hard code
        // dropped these pixels (and with them large parts of far surfaces).
        val grid = newGrid(maxDepthMeters = 12f)
        val droppedPx = dropped(grid, twoLevelPacket(grid, zNear = 8f, stepMeters = 0.1f))
        assertEquals("100 mm step at 8 m is within the 160 mm threshold", 0L, droppedPx)
    }

    @Test
    fun historicalBehaviourIsPreservedAtThreeMeters() {
        // 6 cm at 3 m: exactly the old threshold — above it is an edge…
        val grid = newGrid()
        val droppedPx = dropped(grid, twoLevelPacket(grid, zNear = 3f, stepMeters = 0.070f))
        assertTrue("70 mm step at 3 m is an edge (threshold 60 mm, dropped=$droppedPx)",
            droppedPx >= 2 * H)
        // …and just below it is not.
        val kept = newGrid()
        val keptPx = dropped(kept, twoLevelPacket(kept, zNear = 3f, stepMeters = 0.050f))
        assertEquals("50 mm step at 3 m stays below the preserved 60 mm threshold",
            0L, keptPx)
    }
}
