package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The capture-mode → [CaptureSettings] mapping ([CaptureSettings.forMode]):
 * all three presets — room, object, outdoor — with the two SHIPPED presets
 * pinned to their exact legacy numbers (any drift there would silently change
 * what every existing capture integrates), and the outdoor preset honest
 * about what depth-from-motion can deliver.
 */
class CaptureModeSettingsTest {

    // ── room: byte-identical to the legacy inline mapping ────────────────────

    @Test
    fun roomMappingIsByteIdenticalToTheLegacyPreset() {
        val s = CaptureSettings.forMode("room")
        assertEquals("room", s.modeLabel)
        assertEquals(0.03f, s.voxelSizeMeters)
        assertEquals(0.2f, s.minDepthMeters)
        assertEquals(12f, s.maxDepthMeters)
        // Everything the legacy mapping left at defaults must STILL be at
        // defaults — the preset changes only the four fields above.
        assertEquals(25f, s.maxWeight)
        assertEquals(1_500_000, s.hardVoxelCap)
        assertEquals(2, s.depthStepPixels)
        assertEquals(128, s.minConfidence)
        assertEquals(true, s.incidenceEnabled)
        assertEquals(0.15f, s.minIncidenceCos)
        assertEquals(DepthEdgePolicy.KEEP, s.edgePolicy)
        assertEquals(0.5f, s.edgeWeight)
        assertEquals(0.02f, s.edgeThresholdRelative)
        assertEquals(0.006f, s.edgeThresholdMinMeters)
        assertEquals(0.5f, s.missingConfidenceWeight)
        assertEquals(true, s.rejectStalePoseDepthPairs)
        assertEquals(IntegrationMode.RAY_BAND, s.integrationMode)
    }

    // ── object: legacy depth range, full pixel density (review E) ────────────

    @Test
    fun objectMappingKeepsTheLegacyDepthRangeAndUsesEveryDepthPixel() {
        val s = CaptureSettings.forMode("object")
        assertEquals("object", s.modeLabel)
        assertEquals(0.005f, s.voxelSizeMeters)
        assertEquals(0.15f, s.minDepthMeters)
        assertEquals(2.5f, s.maxDepthMeters)
        // Same contract as room: only voxel/depth/step differ from the
        // defaults. The step was measured (synthetic fixture + self-test
        // scene, review E): step 2 leaves ≈49% of the mesh boundary open at
        // Object scale; step 1 closes it for ≈3× integration cost.
        assertEquals(1, s.depthStepPixels)
        assertEquals(25f, s.maxWeight)
        assertEquals(1_500_000, s.hardVoxelCap)
        assertEquals(128, s.minConfidence)
        assertEquals(true, s.incidenceEnabled)
        assertEquals(0.15f, s.minIncidenceCos)
        assertEquals(DepthEdgePolicy.KEEP, s.edgePolicy)
        assertEquals(0.5f, s.edgeWeight)
        assertEquals(0.02f, s.edgeThresholdRelative)
        assertEquals(0.006f, s.edgeThresholdMinMeters)
        assertEquals(0.5f, s.missingConfidenceWeight)
        assertEquals(true, s.rejectStalePoseDepthPairs)
        assertEquals(IntegrationMode.RAY_BAND, s.integrationMode)
    }

    // ── outdoor: coarse voxels, room's honest maximum depth ──────────────────

    @Test
    fun outdoorMappingUsesCoarseVoxelsAndARoomFloorNearCutOff() {
        val outdoor = CaptureSettings.forMode("outdoor")
        val room = CaptureSettings.forMode("room")
        assertEquals("outdoor", outdoor.modeLabel)
        assertEquals(0.05f, outdoor.voxelSizeMeters)
        assertEquals(0.5f, outdoor.minDepthMeters)
        assertEquals(12f, outdoor.maxDepthMeters)

        // The honesty rules the UI repeats: outdoor NEVER claims a longer
        // reach than room (ARCore depth-from-motion's real ceiling), and its
        // voxels are the coarsest preset. The derived TSDF truncation band is
        // 2 × voxel, so ±100 mm here — tolerant of distant-surface noise.
        assertEquals(room.maxDepthMeters, outdoor.maxDepthMeters)
        assertTrue(
            "outdoor voxels must be coarser than room",
            outdoor.voxelSizeMeters > room.voxelSizeMeters,
        )
        // Everything else stays at the shared defaults — exactly how room and
        // object differ from each other (outdoor keeps the room step of 2).
        assertEquals(2, outdoor.depthStepPixels)
        assertEquals(128, outdoor.minConfidence)
        assertEquals(DepthEdgePolicy.KEEP, outdoor.edgePolicy)
        assertEquals(IntegrationMode.RAY_BAND, outdoor.integrationMode)
    }

    // ── unknown modes are rejected, never silently room-scanned ──────────────

    @Test
    fun unknownModeThrows() {
        assertThrows(IllegalArgumentException::class.java) {
            CaptureSettings.forMode("indoor")
        }
        assertThrows(IllegalArgumentException::class.java) {
            CaptureSettings.forMode("")
        }
    }
}
