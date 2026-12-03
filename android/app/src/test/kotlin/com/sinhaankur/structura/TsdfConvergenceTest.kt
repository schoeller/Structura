package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.abs

/**
 * Milestone 3 tests: the capped incremental weighted average must CONVERGE —
 * identical observations leave the field unchanged (1, 8, 25, 26, 100, 500),
 * and the shipped bug (numerator used unclamped weights while the denominator
 * clamped) can never reappear: a saturated voxel must not chase new samples.
 * Colour is averaged with its OWN weight/validity.
 */
class TsdfConvergenceTest {

    /** Constant-depth wall frame (z metres straight ahead of an identity pose). */
    private fun wallPacket(
        grid: TsdfGrid,
        z: Float,
        depthTs: Long,
        withColor: Boolean = true,
    ): RawFramePacket {
        val w = 32; val h = 24
        val depthBytes = w * 2 * h
        val depth = PooledBuffer.allocate(depthBytes)
        val mm = (z * 1000f + 0.5f).toInt()
        for (i in 0 until w * h) {
            depth.buffer.put((mm and 0xFF).toByte())
            depth.buffer.put(((mm shr 8) and 0xFF).toByte())
        }
        depth.buffer.flip()
        var yuv: CameraYuvPlanes? = null
        var uvGrid: FloatArray? = null
        if (withColor) {
            val y = PooledBuffer.allocate(w * h)
            y.buffer.put(ByteArray(w * h) { 200.toByte() }); y.buffer.flip()
            // 4:2:0 with rowStride = w (padded like real camera planes):
            // chroma planes hold (h/2) rows of w bytes.
            val uvBytes = w * (h / 2)
            val u = PooledBuffer.allocate(uvBytes)
            u.buffer.put(ByteArray(uvBytes) { 100.toByte() }); u.buffer.flip()
            val v = PooledBuffer.allocate(uvBytes)
            v.buffer.put(ByteArray(uvBytes) { 150.toByte() }); v.buffer.flip()
            yuv = CameraYuvPlanes(y, u, v, w, h, w, w, w, 1, 1, 1)
            // Identity depth-pixel → camera-pixel map: pixel (u,v) → (u+0.5, v+0.5).
            uvGrid = FloatArray(w * h * 2).also { arr ->
                for (pv in 0 until h) for (pu in 0 until w) {
                    arr[(pv * w + pu) * 2] = pu + 0.5f
                    arr[(pv * w + pu) * 2 + 1] = pv + 0.5f
                }
            }
        }
        return RawFramePacket(
            packetId = depthTs,
            frameTimestampNanos = depthTs,
            depthTimestampNanos = depthTs,
            cameraTimestampNanos = if (withColor) depthTs else 0,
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
            cameraYuv = yuv,
            depthToCameraPixels = uvGrid,
            settings = grid.settings,
        )
    }

    private fun newGrid(maxWeight: Float = 25f): TsdfGrid = TsdfGrid(
        CaptureSettings(
            modeLabel = "convergence",
            voxelSizeMeters = 0.01f,
            minDepthMeters = 0.2f,
            maxDepthMeters = 3f,
            maxWeight = maxWeight,
        ))

    /** The zero-crossing voxel nearest the wall (min |sdf| in the field). */
    private fun surfaceVoxel(grid: TsdfGrid): TsdfGrid.Voxel? {
        var best: TsdfGrid.Voxel? = null
        var bestAbs = Float.MAX_VALUE
        for ((_, v) in grid.voxels) {
            val a = abs(v.sdf)
            if (a < bestAbs) { bestAbs = a; best = v }
        }
        return best
    }

    private fun surfaceSdf(grid: TsdfGrid): Float? = surfaceVoxel(grid)?.sdf

    private fun surfaceWeight(grid: TsdfGrid): Float = surfaceVoxel(grid)?.weight ?: -1f

    private fun surfaceColor(grid: TsdfGrid): Triple<Float, Float, Float>? {
        val v = surfaceVoxel(grid) ?: return null
        if (!v.hasColor) return null
        return Triple(v.r, v.g, v.b)
    }

    @Test
    fun identicalObservationsConvergeAndStayAtEveryCount() {
        // A voxel receives slightly different sdf values from different pixels
        // (per-ray band sampling), so convergence is the pinned property:
        // the weight caps exactly, and the movement PER OBSERVATION decays to
        // zero — a saturated voxel never chases its inputs.
        val counts = intArrayOf(1, 8, 25, 26, 100, 500)
        val sdfAt = HashMap<Int, Float>()
        for (n in counts) {
            val grid = newGrid()
            repeat(n) { i -> grid.integrate(wallPacket(grid, 1.0f, depthTs = i.toLong())) }
            val sdf = surfaceSdf(grid)
            assertTrue("n=$n produced a field", sdf != null)
            sdfAt[n] = sdf!!
            val cap = grid.settings.maxWeight
            val w = surfaceWeight(grid)
            assertTrue("n=$n weight $w capped at $cap", w <= cap + 1e-6f)
        }
        // movement per observation decays to nothing…
        val grid500 = newGrid()
        repeat(500) { i -> grid500.integrate(wallPacket(grid500, 1.0f, depthTs = i.toLong())) }
        val before = surfaceSdf(grid500)!!
        grid500.integrate(wallPacket(grid500, 1.0f, depthTs = 500))
        val after = surfaceSdf(grid500)!!
        assertTrue(
            "one more identical observation must be a no-op (moved ${abs(after - before)})",
            abs(after - before) < 1e-9f,
        )
        // …and the field is stable between late counts.
        // (Tolerance 1e-5: since the missing-confidence discount (review A)
        // this packet — which carries no confidence image — weighs half per
        // observation, so the capped EMA rate α halves to 0.02 and the
        // bounded tail needs more observations to settle. The movement stays
        // bounded and → 0, which is the pinned property.)
        assertTrue(
            "|sdf(500) − sdf(100)| = ${abs(sdfAt[500]!! - sdfAt[100]!!)} must be negligible",
            abs(sdfAt[500]!! - sdfAt[100]!!) < 1e-5f,
        )
        assertTrue(
            "|sdf(100) − sdf(26)| = ${abs(sdfAt[100]!! - sdfAt[26]!!)} must be tiny " +
                "(bounded EMA tail; the shipped unclamped numerator moved O(1e-3) per step)",
            abs(sdfAt[100]!! - sdfAt[26]!!) < 1e-4f,
        )
        // the converged value sits at the voxel's true band distance (≤ half voxel)
        assertTrue(
            "converged sdf ${sdfAt[500]} within half a voxel of the wall",
            abs(sdfAt[500]!!) <= newGrid().settings.voxelSizeMeters * 0.5f + 1e-6f,
        )
    }

    @Test
    fun saturatedVoxelsDoNotChaseNewSamples() {
        // 30 identical observations (past the 25 cap), then a DIFFERENT depth:
        // with the shipped bug the field kept moving toward the newest sample
        // at nearly full rate; the fixed capped average limits one observation
        // to α = wInc/cap of the distance.
        val grid = newGrid()
        repeat(30) { i -> grid.integrate(wallPacket(grid, 1.00f, depthTs = i.toLong())) }
        val before = surfaceSdf(grid)!!
        grid.integrate(wallPacket(grid, 1.20f, depthTs = 999))
        val after = surfaceSdf(grid)!!
        val moved = abs(after - before)
        val alpha = 1f / grid.settings.maxWeight
        val vs = grid.settings.voxelSizeMeters
        // the opposing sample's sdf is ~0.2 m away from `before`; a single
        // capped update may close at most α (plus band quantization slack)
        assertTrue(
            "one observation moved the field $moved m — capped α=$alpha allows ≤ ${alpha * 0.25f}",
            moved < alpha * 0.25f * 0.2f + 0.5f * vs,
        )
    }

    @Test
    fun noisyObservationsConvergeTowardTheCappedMean() {
        val grid = newGrid(maxWeight = 25f)
        // alternate ±1 cm around 1.0 m: mean 1.0 → sdf ≈ voxel offset
        repeat(500) { i ->
            grid.integrate(wallPacket(grid, if (i % 2 == 0) 1.01f else 0.99f, depthTs = i.toLong()))
        }
        val sdf500 = surfaceSdf(grid)!!
        repeat(100) { i ->
            grid.integrate(wallPacket(grid, if (i % 2 == 0) 1.01f else 0.99f, depthTs = (1000 + i).toLong()))
        }
        val sdf600 = surfaceSdf(grid)!!
        assertTrue(
            "mean converged: |Δ| ${abs(sdf600 - sdf500)} must be tiny (EMA at cap is bounded)",
            abs(sdf600 - sdf500) < 1e-4f,
        )
    }

    @Test
    fun colourAveragesSeparatelyFromSdfWeight() {
        val grid = newGrid(maxWeight = 25f)
        // 10 coloured observations, then 100 colour-FREE ones: the SDF weight
        // keeps saturating, the colour average must NOT be diluted toward the
        // neutral value by the colour-free frames (the shipped bug).
        repeat(10) { i -> grid.integrate(wallPacket(grid, 1.0f, depthTs = i.toLong(), withColor = true)) }
        val coloured = surfaceColor(grid)
        assertTrue("colour recorded", coloured != null)
        repeat(100) { i ->
            grid.integrate(wallPacket(grid, 1.0f, depthTs = (100 + i).toLong(), withColor = false))
        }
        val after = surfaceColor(grid)!!
        // Colour-free frames carry no colour vote. Normalized RGB tolerance is
        // two 8-bit channel levels (2/255), not two whole normalized units.
        val colorTolerance = 2f / 255f
        assertEquals("colour kept separate from SDF weight", coloured!!.first, after.first, colorTolerance)
        assertEquals(coloured.second, after.second, colorTolerance)
        assertEquals(coloured.third, after.third, colorTolerance)
    }
}
