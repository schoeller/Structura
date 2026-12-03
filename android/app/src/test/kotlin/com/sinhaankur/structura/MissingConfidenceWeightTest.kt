package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.abs

/**
 * Missing-confidence weighting (precision review A): a packet with NO
 * confidence image while gating is configured (minConfidence > 0) must NOT
 * pass ungated at full weight — its observations carry
 * [CaptureSettings.missingConfidenceWeight] (default 0.5) instead of 1.0.
 * The gap stays counted per frame in DepthStats.framesNoConfidence.
 */
class MissingConfidenceWeightTest {

    private val W = 32
    private val H = 24

    /** Constant-depth wall packet with an OPTIONAL confidence image. */
    private fun wallPacket(
        grid: TsdfGrid,
        z: Float,
        depthTs: Long,
        withConfidence: Boolean,
        confidenceValue: Int = 255,
    ): RawFramePacket {
        val depthBytes = W * 2 * H
        val depth = PooledBuffer.allocate(depthBytes)
        val mm = (z * 1000f + 0.5f).toInt()
        for (i in 0 until W * H) {
            depth.buffer.put((mm and 0xFF).toByte())
            depth.buffer.put(((mm shr 8) and 0xFF).toByte())
        }
        depth.buffer.flip()
        var conf: PooledBuffer? = null
        if (withConfidence) {
            conf = PooledBuffer.allocate(W * H)
            conf.buffer.put(ByteArray(W * H) { confidenceValue.toByte() }); conf.buffer.flip()
        }
        return RawFramePacket(
            packetId = depthTs,
            frameTimestampNanos = depthTs,
            depthTimestampNanos = depthTs,
            cameraTimestampNanos = 0,
            trackingState = TrackingStates.TRACKING,
            pose = FramePose(0f, 0f, 0f, 0f, 0f, 0f, 1f),
            depthIntrinsics = Intrinsics(100f, 100f, W / 2f, H / 2f, W, H),
            cpuIntrinsics = null,
            depth = depth,
            depthWidth = W,
            depthHeight = H,
            depthRowStride = W * 2,
            confidence = conf,
            confidenceRowStride = W,
            cameraYuv = null,
            depthToCameraPixels = null,
            settings = grid.settings,
        )
    }

    private fun newGrid(missingWeight: Float = 0.5f, minConfidence: Int = 128): TsdfGrid =
        TsdfGrid(
            CaptureSettings(
                modeLabel = "missing-conf",
                voxelSizeMeters = 0.01f,
                minDepthMeters = 0.2f,
                maxDepthMeters = 3f,
                minConfidence = minConfidence,
                missingConfidenceWeight = missingWeight,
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

    @Test
    fun missingConfidenceHalvesTheIntegrationWeight() {
        // Same frames with and without a confidence image, everything else
        // identical: every observation weight is scaled by exactly 0.5, and
        // (below the cap) the accumulated weight must be exactly half while
        // the weighted-mean sdf is unchanged (scaling is common to numerator
        // and denominator).
        val frames = 6
        val withConf = newGrid()
        val noConf = newGrid()
        repeat(frames) { i ->
            withConf.integrate(wallPacket(withConf, 1.0f, i.toLong(), withConfidence = true))
            noConf.integrate(wallPacket(noConf, 1.0f, i.toLong(), withConfidence = false))
        }
        val vConf = surfaceVoxel(withConf)
        val vNoConf = surfaceVoxel(noConf)
        assertTrue("conf grid has a field", vConf != null)
        assertTrue("no-conf grid has a field", vNoConf != null)
        val wConf = vConf!!.weight
        val wNoConf = vNoConf!!.weight
        assertTrue("precondition: conf weight $wConf below cap (else clamp distorts ratio)",
            wConf < withConf.settings.maxWeight)
        assertEquals(
            "weight ratio noConf/conf must be exactly the configured 0.5",
            wConf * 0.5f, wNoConf, wConf * 1e-5f)
        assertEquals(
            "weighted-mean sdf is invariant under a common weight scale",
            vConf.sdf, vNoConf.sdf, 1e-6f)
        // The gap is counted per SAMPLED pixel (depthStepPixels = 2 samples
        // every second row and column → 16 × 12 per frame): every sampled
        // pixel passed ungated-but-discounted when the image was missing,
        // and never when present.
        val sampledPerFrame = (W / 2) * (H / 2)
        assertEquals(0L, withConf.depthStats.framesNoConfidence)
        assertEquals((frames * sampledPerFrame).toLong(), noConf.depthStats.framesNoConfidence)
    }

    @Test
    fun fullMissingConfidenceWeightRestoresLegacyBehaviour() {
        val frames = 4
        val legacy = newGrid(missingWeight = 1.0f)
        val withConf = newGrid(missingWeight = 1.0f)
        repeat(frames) { i ->
            legacy.integrate(wallPacket(legacy, 1.0f, i.toLong(), withConfidence = false))
            withConf.integrate(wallPacket(withConf, 1.0f, i.toLong(), withConfidence = true))
        }
        assertEquals(
            "missingConfidenceWeight=1.0 weights equal confident pixels",
            surfaceVoxel(withConf)!!.weight, surfaceVoxel(legacy)!!.weight, 1e-5f)
    }

    @Test
    fun disabledConfidenceGatingIsUnaffected() {
        // minConfidence == 0 means confidence is not consulted at all — no
        // scaling, no counting, with or without the image.
        val frames = 4
        val noGate = newGrid(minConfidence = 0)
        val withImage = newGrid(minConfidence = 0)
        repeat(frames) { i ->
            noGate.integrate(wallPacket(noGate, 1.0f, i.toLong(), withConfidence = false))
            withImage.integrate(wallPacket(withImage, 1.0f, i.toLong(), withConfidence = true))
        }
        assertEquals(
            surfaceVoxel(withImage)!!.weight, surfaceVoxel(noGate)!!.weight, 1e-5f)
        assertEquals(0L, noGate.depthStats.framesNoConfidence)
    }

    @Test
    fun settingsCarryTheDefaultAndSerializeIt() {
        val s = CaptureSettings()
        assertEquals(0.5f, s.missingConfidenceWeight)
        assertTrue("field must round-trip through the settings JSON",
            s.toJson().contains("\"missingConfidenceWeight\":0.5"))
        // ReplayOverrides sweeps it onto effective settings.
        val applied = ReplayOverrides(missingConfidenceWeight = 1.0f).applyTo(s)
        assertEquals(1.0f, applied.missingConfidenceWeight)
        assertEquals(0.5f, s.missingConfidenceWeight) // provenance untouched
        assertTrue(ReplayOverrides(missingConfidenceWeight = 0.25f)
            .toJson().contains("\"missingConfidenceWeight\":0.25"))
    }
}
