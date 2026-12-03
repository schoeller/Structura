package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.abs

/**
 * SOFT confidence mode (corridor fix): the hard cutoff
 * ([CaptureSettings.minConfidence]) discards every below-cutoff depth pixel —
 * measured on a real corridor recording that leaves ≈6 m² of wall at the
 * default 128. SOFT mode never rejects for confidence; each pixel's
 * integration weight is multiplied by
 * `max(confidenceSoftFloor, (c / 255)^confidenceSoftExponent)` — the SAME
 * weight the HARD path uses (wInc), so incidence/edge/range gating and the
 * blend are untouched. HARD (the default) must stay byte-identical to the
 * shipped cutoff.
 */
class ConfidenceSoftModeTest {

    private val W = 32
    private val H = 24

    /** Sampled pixels per frame at the default depthStepPixels = 2. */
    private val sampledPerFrame = (W / 2) * (H / 2)

    /** Constant-depth wall packet with a constant confidence byte. */
    private fun wallPacket(
        grid: TsdfGrid,
        z: Float,
        depthTs: Long,
        confidenceValue: Int,
        withConfidence: Boolean = true,
    ): RawFramePacket {
        val depthBytes = W * 2 * H
        val depth = PooledBuffer.allocate(depthBytes)
        val mm = (z * 1000f + 0.5f).toInt()
        for (i in 0 until W * H) {
            depth.buffer.put((mm and 0xFF).toByte())
            depth.buffer.put(((mm shr 8) and 0xFF).toByte())
        }
        depth.buffer.flip()
        val conf = if (withConfidence) {
            PooledBuffer.allocate(W * H).apply {
                buffer.put(ByteArray(W * H) { confidenceValue.toByte() })
                buffer.flip()
            }
        } else null
        return packet(grid, depth, conf, depthTs)
    }

    /**
     * Constant-depth wall packet with a STRIPED confidence image: columns
     * u % 6 < 3 carry [belowConf], the rest [atConf] — a scene where the
     * below-cutoff bytes demonstrably cannot influence HARD output.
     */
    private fun stripedWallPacket(
        grid: TsdfGrid,
        z: Float,
        depthTs: Long,
        belowConf: Int,
        atConf: Int,
    ): RawFramePacket {
        val depthBytes = W * 2 * H
        val depth = PooledBuffer.allocate(depthBytes)
        val mm = (z * 1000f + 0.5f).toInt()
        for (i in 0 until W * H) {
            depth.buffer.put((mm and 0xFF).toByte())
            depth.buffer.put(((mm shr 8) and 0xFF).toByte())
        }
        depth.buffer.flip()
        val conf = PooledBuffer.allocate(W * H)
        for (v in 0 until H) for (u in 0 until W) {
            conf.buffer.put((if (u % 6 < 3) belowConf else atConf).toByte())
        }
        conf.buffer.flip()
        return packet(grid, depth, conf, depthTs)
    }

    private fun packet(
        grid: TsdfGrid,
        depth: PooledBuffer,
        conf: PooledBuffer?,
        depthTs: Long,
    ): RawFramePacket = RawFramePacket(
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
        confidenceRowStride = conf?.let { W } ?: 0,
        cameraYuv = null,
        depthToCameraPixels = null,
        settings = grid.settings,
    )

    /**
     * [mode] == null builds the settings WITHOUT naming any of the new fields
     * (the shipped construction: mode unset → HARD), which is exactly what
     * the byte-identity test must exercise.
     */
    private fun newGrid(
        mode: ConfidenceMode? = null,
        exponent: Float = 1.0f,
        floor: Float = 0.05f,
        minConfidence: Int = 128,
        step: Int = 2,
    ): TsdfGrid {
        val s = if (mode == null) {
            CaptureSettings(
                modeLabel = "conf-soft",
                voxelSizeMeters = 0.01f,
                minDepthMeters = 0.2f,
                maxDepthMeters = 3f,
                minConfidence = minConfidence,
                depthStepPixels = step,
            )
        } else {
            CaptureSettings(
                modeLabel = "conf-soft",
                voxelSizeMeters = 0.01f,
                minDepthMeters = 0.2f,
                maxDepthMeters = 3f,
                minConfidence = minConfidence,
                depthStepPixels = step,
                confidenceMode = mode,
                confidenceSoftExponent = exponent,
                confidenceSoftFloor = floor,
            )
        }
        return TsdfGrid(s)
    }

    private fun integrate(
        grid: TsdfGrid,
        frames: Int,
        make: (Long) -> RawFramePacket,
    ) {
        repeat(frames) { i -> grid.integrate(make(i.toLong())) }
    }

    /**
     * The zero-crossing voxel nearest the wall (min |sdf| in the field).
     *
     * Tests compare weights ACROSS grids by KEY, never by re-running this
     * pick: the key sets are identical between two integrations of the same
     * geometry, while the min-|sdf| ARGUMENT itself can flip between
     * near-tied voxels when the weights (and thus the blend rounding) differ.
     */
    private fun surfaceKey(grid: TsdfGrid): Long? {
        var bestKey: Long? = null
        var best: TsdfGrid.Voxel? = null
        var bestAbs = Float.MAX_VALUE
        for ((k, v) in grid.voxels) {
            val a = abs(v.sdf)
            if (a < bestAbs) { bestAbs = a; best = v; bestKey = k }
        }
        return bestKey
    }

    /** SOFT grid at confidence 255 — the full-trust baseline (ratio 1.0). */
    private fun fullTrustBaseline(frames: Int): TsdfGrid {
        val full = newGrid(ConfidenceMode.SOFT)
        integrate(full, frames) { wallPacket(full, 1.0f, it, confidenceValue = 255) }
        return full
    }

    // ── (a) SOFT integrates what HARD rejects, at the floored weight ────────

    @Test
    fun softModeIntegratesWhatHardRejectsAtTheFloorWeight() {
        val frames = 4

        // HARD (mode unset, shipped cutoff 128): a confidence-10 pixel is
        // rejected — no geometry at all from this all-low wall.
        val hard = newGrid()
        integrate(hard, frames) { wallPacket(hard, 1.0f, it, confidenceValue = 10) }
        assertEquals(
            "HARD must reject every below-cutoff pixel",
            (frames * sampledPerFrame).toLong(),
            hard.integrationStats.rejectedConfidence)
        assertTrue("HARD cutoff leaves no geometry", hard.voxels.isEmpty())

        // SOFT, same scene: nothing is rejected, the wall integrates, and the
        // weight is exactly the full-trust weight scaled by the floored ratio
        // max(0.05, (10/255)^1) = 0.05 (10/255 ≈ 0.039 is below the floor).
        val soft = newGrid(ConfidenceMode.SOFT)
        integrate(soft, frames) { wallPacket(soft, 1.0f, it, confidenceValue = 10) }
        assertTrue("SOFT must integrate what HARD rejects", soft.voxels.isNotEmpty())
        assertEquals("SOFT never rejects for confidence",
            0L, soft.integrationStats.rejectedConfidence)

        val full = fullTrustBaseline(frames)
        val k = surfaceKey(full)!!
        val vFull = full.voxels.getValue(k)
        assertTrue("the same geometry must integrate to the same keys",
            soft.voxels.containsKey(k))
        val vSoft = soft.voxels.getValue(k)
        assertTrue("precondition: weight below cap (else clamp distorts ratio)",
            vFull.weight < full.settings.maxWeight)
        assertEquals(
            "SOFT weight = full weight × floored ratio 0.05",
            vFull.weight * 0.05f, vSoft.weight, vFull.weight * 1e-5f)
        assertEquals(
            "a common weight scale leaves the weighted-mean sdf unchanged",
            vFull.sdf, vSoft.sdf, 1e-6f)

        // Diagnostics: every sampled pixel was soft-weighted below 0.5 …
        assertEquals(
            (frames * sampledPerFrame).toLong(), soft.integrationStats.softWeighted)
        assertTrue(
            "softWeighted must ride the integrationStats JSON",
            soft.integrationStats.toJson()
                .contains("\"softWeighted\":${frames * sampledPerFrame}"))
        // … and none at full confidence.
        assertEquals(0L, full.integrationStats.softWeighted)
    }

    @Test
    fun softAtFullConfidenceMatchesUngatedIntegration() {
        // Ratio (255/255)^1 = 1.0: the SOFT wall must weigh exactly like an
        // ungated (minConfidence = 0) integration of the same depth.
        val frames = 4
        val softFull = fullTrustBaseline(frames)
        val ungated = newGrid(minConfidence = 0)
        integrate(ungated, frames) {
            wallPacket(ungated, 1.0f, it, confidenceValue = 255)
        }
        val kUngated = surfaceKey(ungated)!!
        val kSoftFull = surfaceKey(softFull)!!
        assertEquals(
            "SOFT at confidence 255 is full trust",
            ungated.voxels.getValue(kUngated).weight,
            softFull.voxels.getValue(kSoftFull).weight, 1e-5f)
    }

    @Test
    fun softModeKeepsTheMissingConfidenceDiscount() {
        // A packet with NO confidence image cannot prove pixel quality: the
        // missingConfidenceWeight discount applies unchanged in SOFT mode —
        // the mode itself is the configured confidence policy, independent
        // of minConfidence.
        val frames = 4
        val softFull = fullTrustBaseline(frames)
        val missing = newGrid(ConfidenceMode.SOFT, minConfidence = 0)
        integrate(missing, frames) {
            wallPacket(missing, 1.0f, it, confidenceValue = 255, withConfidence = false)
        }
        val kFull = surfaceKey(softFull)!!
        val vFull = softFull.voxels.getValue(kFull)
        val vMiss = missing.voxels.getValue(kFull)
        assertTrue("precondition: weight below cap",
            vFull.weight < softFull.settings.maxWeight)
        assertEquals(
            "missing-confidence weight = full weight × 0.5",
            vFull.weight * 0.5f, vMiss.weight, vFull.weight * 1e-5f)
        assertEquals(
            "the gap is counted per sampled pixel",
            (frames * sampledPerFrame).toLong(),
            missing.depthStats.framesNoConfidence)
    }

    // ── (b) the exponent shapes the weight curve ────────────────────────────

    @Test
    fun softExponentWeightsConfidence128AtHalfAndQuarter() {
        val frames = 4
        val full = fullTrustBaseline(frames)
        val k = surfaceKey(full)!!
        val vFull = full.voxels.getValue(k)
        assertTrue("precondition: weight below cap",
            vFull.weight < full.settings.maxWeight)

        val e1 = newGrid(ConfidenceMode.SOFT, exponent = 1.0f)
        integrate(e1, frames) { wallPacket(e1, 1.0f, it, confidenceValue = 128) }
        val e2 = newGrid(ConfidenceMode.SOFT, exponent = 2.0f)
        integrate(e2, frames) { wallPacket(e2, 1.0f, it, confidenceValue = 128) }

        val ratio = 128f / 255f  // 0.50196
        val w1 = e1.voxels.getValue(k).weight
        val w2 = e2.voxels.getValue(k).weight
        assertEquals(
            "exponent 1 weights a confidence-128 pixel at ≈ 0.5",
            vFull.weight * ratio, w1, vFull.weight * 1e-5f)
        assertEquals(
            "exponent 2 weights a confidence-128 pixel at ≈ 0.25",
            vFull.weight * (ratio * ratio), w2, vFull.weight * 1e-5f)
        assertEquals(0.5f, w1 / vFull.weight, 0.01f)
        assertEquals(0.25f, w2 / vFull.weight, 0.01f)

        // The softWeighted diagnostics counter sits at the 0.5 reporting
        // threshold: ratio 0.502 is NOT counted, its square 0.252 IS.
        assertEquals(0L, e1.integrationStats.softWeighted)
        assertEquals(
            (frames * sampledPerFrame).toLong(), e2.integrationStats.softWeighted)
    }

    // ── (c) HARD stays byte-identical to the shipped cutoff ─────────────────

    @Test
    fun hardModeOutputIsByteIdenticalWithTheModeUnset() {
        val frames = 4
        // Full pixel density: adjacent rays land in adjacent voxels, so the
        // striped wall actually yields sign-changing cells to extract.
        fun run(belowConf: Int, mode: ConfidenceMode?): TsdfGrid {
            val grid = newGrid(mode, step = 1)
            integrate(grid, frames) {
                stripedWallPacket(grid, 1.0f, it, belowConf, atConf = 200)
            }
            return grid
        }
        fun meshSha(grid: TsdfGrid): String = SurfaceExtractor.extractAll(grid).meshSha256()

        val unset = run(belowConf = 5, mode = null)
        val explicit = run(belowConf = 5, mode = ConfidenceMode.HARD)
        assertTrue(
            "the scene must produce a real mesh (else the identity is vacuous)",
            SurfaceExtractor.extractAll(unset).mesh.triangleCount > 0)

        // Mode unset vs explicit HARD: identical mesh bytes.
        assertEquals(
            "explicit HARD must be byte-identical to the mode-unset default",
            meshSha(unset), meshSha(explicit))

        // Sub-cutoff confidence bytes never leak into HARD output: a wall
        // whose low bytes are 5 and one whose low bytes are 127 (still below
        // the cutoff) produce identical meshes — exactly the shipped cutoff
        // semantics (reject < minConfidence, weight 1.0 for the rest).
        val low127 = run(belowConf = 127, mode = null)
        assertEquals(
            "HARD mesh bytes are invariant to sub-cutoff confidence content",
            meshSha(unset), meshSha(low127))

        // …and the below-cutoff pixels are still rejected, as before, while
        // SOFT on the SAME scene integrates them and produces different bytes.
        val belowSampledPixels = (0 until W).count { it % 6 < 3 } * H
        assertEquals(
            (frames.toLong() * belowSampledPixels),
            unset.integrationStats.rejectedConfidence)
        assertNotEquals(
            "SOFT must change the mesh on the very scene HARD rejects",
            meshSha(unset), meshSha(run(belowConf = 5, mode = ConfidenceMode.SOFT)))
    }

    // ── (d) the new fields are validated ────────────────────────────────────

    @Test
    fun softSettingsAreValidated() {
        assertEquals(ConfidenceMode.HARD, CaptureSettings().confidenceMode)
        assertEquals(1.0f, CaptureSettings().confidenceSoftExponent, 0f)
        assertEquals(0.05f, CaptureSettings().confidenceSoftFloor, 0f)

        assertThrows(IllegalArgumentException::class.java) {
            CaptureSettings(confidenceSoftExponent = 0f)
        }
        assertThrows(IllegalArgumentException::class.java) {
            CaptureSettings(confidenceSoftExponent = -1f)
        }
        assertThrows(IllegalArgumentException::class.java) {
            CaptureSettings(confidenceSoftExponent = 4.0001f)
        }
        // The documented bounds are inclusive.
        CaptureSettings(confidenceSoftExponent = 4f)

        assertThrows(IllegalArgumentException::class.java) {
            CaptureSettings(confidenceSoftFloor = -0.001f)
        }
        assertThrows(IllegalArgumentException::class.java) {
            CaptureSettings(confidenceSoftFloor = 1.001f)
        }
        CaptureSettings(confidenceSoftFloor = 0f)
        CaptureSettings(confidenceSoftFloor = 1f)
    }

    @Test
    fun settingsJsonCarriesTheConfidencePolicy() {
        val json = CaptureSettings().toJson()
        assertTrue(json.contains("\"confidenceMode\":\"HARD\""))
        assertTrue(json.contains("\"confidenceSoftExponent\":1.0"))
        assertTrue(json.contains("\"confidenceSoftFloor\":0.05"))
        // minConfidence stays in the JSON for provenance even though SOFT
        // ignores it for rejection.
        val soft = CaptureSettings(confidenceMode = ConfidenceMode.SOFT)
        val softJson = soft.toJson()
        assertTrue(softJson.contains("\"confidenceMode\":\"SOFT\""))
        assertTrue(softJson.contains("\"minConfidence\":128"))
    }

    // ── (e) ReplayOverrides round trip ──────────────────────────────────────

    @Test
    fun replayOverridesCarryTheSoftFields() {
        val base = CaptureSettings(modeLabel = "conf-soft-override")
        val o = ReplayOverrides(
            confidenceMode = ConfidenceMode.SOFT,
            confidenceSoftExponent = 2f,
            confidenceSoftFloor = 0.1f,
        )
        assertTrue(o.any)
        val applied = o.applyTo(base)
        assertEquals(ConfidenceMode.SOFT, applied.confidenceMode)
        assertEquals(2f, applied.confidenceSoftExponent, 0f)
        assertEquals(0.1f, applied.confidenceSoftFloor, 0f)
        // Provenance untouched.
        assertEquals(ConfidenceMode.HARD, base.confidenceMode)
        assertEquals(1.0f, base.confidenceSoftExponent, 0f)
        assertEquals(0.05f, base.confidenceSoftFloor, 0f)
        // The override recipe records the new fields…
        assertTrue(o.toJson().contains("\"confidenceMode\":\"SOFT\""))
        assertTrue(o.toJson().contains("\"confidenceSoftExponent\":2.0"))
        assertTrue(o.toJson().contains("\"confidenceSoftFloor\":0.1"))
        // …and the applied settings JSON carries the mode for diagnostics.
        assertTrue(applied.toJson().contains("\"confidenceMode\":\"SOFT\""))
    }

    @Test
    fun replayOverridesWithoutSoftFieldsLeaveDefaultsUntouched() {
        val base = CaptureSettings(modeLabel = "conf-soft-default")
        val none = ReplayOverrides()
        assertFalse(none.any)
        val applied = none.applyTo(base)
        assertEquals(base.confidenceMode, applied.confidenceMode)
        assertEquals(base.confidenceSoftExponent, applied.confidenceSoftExponent, 0f)
        assertEquals(base.confidenceSoftFloor, applied.confidenceSoftFloor, 0f)
        assertFalse(none.toJson().contains("confidenceMode"))
    }

    // ── the replay path applies the SOFT override to a recording ────────────

    @Test
    fun softModeOverrideReachesAReplayedRecording() {
        // Packets captured (settings-wise) under the shipped HARD cutoff: the
        // low strips of the striped wall never integrate during replay.
        val captureSettings = CaptureSettings(
            modeLabel = "conf-soft-replay",
            voxelSizeMeters = 0.01f,
            minDepthMeters = 0.2f,
            maxDepthMeters = 3f,
            minConfidence = 128,
            depthStepPixels = 1,
        )
        val packetGrid = TsdfGrid(captureSettings)
        val frames = 4
        val packets = (1L..frames).map { ts ->
            stripedWallPacket(packetGrid, 1.0f, ts, belowConf = 5, atConf = 200)
        }
        fun replay(overrides: ReplayOverrides): FusionReplay.Result =
            FusionReplay.replaySequential(packets.asSequence(), captureSettings, overrides)

        val hard = replay(ReplayOverrides())
        val soft = replay(ReplayOverrides(confidenceMode = ConfidenceMode.SOFT))
        assertNull(hard.failureCode)
        assertNull(soft.failureCode)
        assertNotEquals(
            "the SOFT override must change the replayed geometry",
            hard.meshSha256, soft.meshSha256)
        assertTrue(soft.overridesJson.contains("\"confidenceMode\":\"SOFT\""))
        assertTrue(soft.appliedSettings.toJson().contains("\"confidenceMode\":\"SOFT\""))
        assertEquals(ConfidenceMode.HARD, soft.recordingSettings.confidenceMode)
    }
}
