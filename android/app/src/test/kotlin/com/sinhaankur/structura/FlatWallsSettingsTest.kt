package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The opt-in experimental flatter-walls flag behind the Dart `start`
 * argument ([FlatWallsSettings]): Room + true is the ONLY combination that
 * switches the integration strategy (RAY_BAND → VOXEL_CENTER). Every other
 * mode, and every falsy/absent flag, keeps the preset byte-identical — the
 * default capture path must never move.
 */
class FlatWallsSettingsTest {

    // ── room: the only mode the flag is honoured for ─────────────────────────

    @Test
    fun roomWithTheFlagUsesVoxelCenter() {
        val applied = FlatWallsSettings.apply("room", true, CaptureSettings.forMode("room"))
        assertEquals(IntegrationMode.VOXEL_CENTER, applied.integrationMode)
        assertEquals("room", applied.modeLabel)
    }

    @Test
    fun roomWithoutTheFlagStaysRayBand() {
        for (flag in listOf(false, null)) {
            val applied = FlatWallsSettings.apply("room", flag, CaptureSettings.forMode("room"))
            assertEquals(IntegrationMode.RAY_BAND, applied.integrationMode)
        }
    }

    @Test
    fun roomApplicationChangesOnlyTheIntegrationMode() {
        val preset = CaptureSettings.forMode("room")
        val applied = FlatWallsSettings.apply("room", true, preset)
        assertEquals(preset.modeLabel, applied.modeLabel)
        assertEquals(preset.voxelSizeMeters, applied.voxelSizeMeters)
        assertEquals(preset.minDepthMeters, applied.minDepthMeters)
        assertEquals(preset.maxDepthMeters, applied.maxDepthMeters)
        assertEquals(preset.maxWeight, applied.maxWeight)
        assertEquals(preset.hardVoxelCap, applied.hardVoxelCap)
        assertEquals(preset.depthStepPixels, applied.depthStepPixels)
        assertEquals(preset.minConfidence, applied.minConfidence)
        assertEquals(preset.incidenceEnabled, applied.incidenceEnabled)
        assertEquals(preset.minIncidenceCos, applied.minIncidenceCos)
        assertEquals(preset.edgePolicy, applied.edgePolicy)
        assertEquals(preset.edgeWeight, applied.edgeWeight)
        assertEquals(preset.edgeThresholdRelative, applied.edgeThresholdRelative)
        assertEquals(preset.edgeThresholdMinMeters, applied.edgeThresholdMinMeters)
        assertEquals(preset.missingConfidenceWeight, applied.missingConfidenceWeight)
        assertEquals(preset.rejectStalePoseDepthPairs, applied.rejectStalePoseDepthPairs)
        // And the wire/replay-visible settings JSON says so verbatim.
        assertTrue(
            "applied settings JSON must record the VOXEL_CENTER mode",
            applied.toJson().contains("\"integrationMode\":\"VOXEL_CENTER\""),
        )
    }

    // ── object / outdoor: the flag is ignored, out loud or not ───────────────

    @Test
    fun objectAndOutdoorIgnoreTheFlag() {
        for (mode in listOf("object", "outdoor")) {
            val preset = CaptureSettings.forMode(mode)
            val applied = FlatWallsSettings.apply(mode, true, preset)
            assertEquals(IntegrationMode.RAY_BAND, applied.integrationMode)
            // Ignoring means ignoring ENTIRELY: the same preset instance
            // comes back, so no other field can drift either.
            assertSame(preset, applied)
        }
    }
}
