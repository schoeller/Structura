package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Voxel-cap visibility (precision review D): when the grid is full, NEW
 * voxels are refused (existing ones keep refining). The fill level is now
 * published — [ScanFusion.voxelFillRatio] computes voxels / hardVoxelCap
 * clamped into 0..1 for the plugin's progress event (`voxelFill`,
 * `voxelCapReached`) — without changing any grid behaviour.
 */
class VoxelCapProgressTest {

    // ── the ratio the progress event reports ─────────────────────────────────

    @Test
    fun fillRatioIsVoxelsOverCapClampedToUnit() {
        assertEquals(0.0, ScanFusion.voxelFillRatio(0, 1_500_000), 0.0)
        assertEquals(0.25, ScanFusion.voxelFillRatio(375_000, 1_500_000), 0.0)
        assertEquals(0.5, ScanFusion.voxelFillRatio(750_000, 1_500_000), 0.0)
        assertEquals(1.0, ScanFusion.voxelFillRatio(1_500_000, 1_500_000), 0.0)
        // Over-fill can only arise from a shrunken cap; the ratio still caps.
        assertEquals(1.0, ScanFusion.voxelFillRatio(2_000_000, 1_500_000), 0.0)
        // A non-positive cap cannot fill.
        assertEquals(0.0, ScanFusion.voxelFillRatio(10, 0), 0.0)
    }

    // ── real grid at the cap: behaviour unchanged, fill honest ────────────────

    /** Constant-depth wall packet at z = 1 m, identity pose. */
    private fun wallPacket(grid: TsdfGrid, ts: Long): RawFramePacket {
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
            pose = FramePose(0f, 0f, 0f, 0f, 0f, 0f, 1f),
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
            settings = grid.settings,
        )
    }

    @Test
    fun cappedGridReportsFullFillAndKeepsRefining() {
        // A 40-voxel cap fills from the first frame (a 1 m wall through a
        // 10 mm lattice yields hundreds of band voxels).
        val grid = TsdfGrid(
            CaptureSettings(
                modeLabel = "cap-fill",
                voxelSizeMeters = 0.01f,
                minDepthMeters = 0.2f,
                maxDepthMeters = 3f,
                minConfidence = 0,
                hardVoxelCap = 40,
            ))
        grid.integrate(wallPacket(grid, ts = 1))
        val cap = grid.settings.hardVoxelCap
        assertTrue("frame fills the cap", grid.voxels.size == cap)
        assertTrue("cap refusal is recorded", grid.capReached)
        assertTrue(grid.integrationStats.capHits > 0)
        assertEquals(1.0, ScanFusion.voxelFillRatio(grid.voxels.size, cap), 0.0)
        assertEquals("published fill is capped at 1.0", 1.0, grid.voxels.size.toDouble() / cap, 0.0)

        // Later frames still refine existing voxels (the cap only refuses NEW
        // ones) and the fill stays pinned at 1.0.
        val refinedBefore = grid.integrationStats.voxelsRefined
        grid.integrate(wallPacket(grid, ts = 2))
        assertTrue(grid.integrationStats.voxelsRefined > refinedBefore)
        assertEquals("no voxels beyond the cap", cap, grid.voxels.size)
        assertEquals(1.0, ScanFusion.voxelFillRatio(grid.voxels.size, cap), 0.0)
        assertTrue(grid.capReached)
    }

    @Test
    fun uncappedGridReportsPartialFillAndNoCapHit() {
        val grid = TsdfGrid(
            CaptureSettings(
                modeLabel = "cap-partial",
                voxelSizeMeters = 0.01f,
                minDepthMeters = 0.2f,
                maxDepthMeters = 3f,
                minConfidence = 0,
                hardVoxelCap = 1_500_000,
            ))
        grid.integrate(wallPacket(grid, ts = 1))
        val n = grid.voxels.size
        assertTrue(n in 1 until 1_500_000)
        assertFalse(grid.capReached)
        assertEquals(n.toDouble() / 1_500_000, ScanFusion.voxelFillRatio(n, 1_500_000), 0.0)
    }
}
