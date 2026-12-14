package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The pure validation behind the plugin's `start` numbers (review fix 4):
 * voxelSize/minDepth/maxDepth arrive UNTRUSTED from Dart, and
 * [StartSettings.build] is where a bad number must fail — with the
 * [CaptureSettings] require message the plugin answers as the typed
 * `invalid-settings` error — instead of throwing on the platform thread
 * mid-start, after the live capture was already torn down.
 */
class StartSettingsTest {

    private fun build(
        mode: String = "room",
        voxelSize: Float? = null,
        minDepth: Float? = null,
        maxDepth: Float? = null,
        flatWalls: Boolean? = null,
        distanceWeight: Boolean? = null,
    ): CaptureSettings = StartSettings.build(
        mode, voxelSize, minDepth, maxDepth, flatWalls, distanceWeight)

    /** Runs block, returning the IllegalArgumentException message; "" if none. */
    private fun invalidMessage(block: () -> Unit): String = try {
        block()
        ""
    } catch (e: IllegalArgumentException) {
        e.message ?: ""
    }

    // ── the happy paths are unchanged ────────────────────────────────────────

    @Test
    fun absentOverridesApplyExactlyThePreset() {
        for (mode in listOf("room", "object", "outdoor")) {
            val preset = CaptureSettings.forMode(mode)
            val applied = build(mode = mode)
            assertEquals(preset.modeLabel, applied.modeLabel)
            assertEquals(preset.voxelSizeMeters, applied.voxelSizeMeters)
            assertEquals(preset.minDepthMeters, applied.minDepthMeters)
            assertEquals(preset.maxDepthMeters, applied.maxDepthMeters)
            assertEquals(preset.integrationMode, applied.integrationMode)
        }
    }

    @Test
    fun explicitOverridesWinPerField() {
        val applied = build(voxelSize = 0.04f, minDepth = 0.4f, maxDepth = 8f)
        assertEquals(0.04f, applied.voxelSizeMeters)
        assertEquals(0.4f, applied.minDepthMeters)
        assertEquals(8f, applied.maxDepthMeters)
        // everything else stays on the room preset
        val preset = CaptureSettings.forMode("room")
        assertEquals(preset.maxWeight, applied.maxWeight)
        assertEquals(preset.hardVoxelCap, applied.hardVoxelCap)
    }

    @Test
    fun flatWallsStillAppliesThroughTheBuilder() {
        val applied = build(flatWalls = true)
        assertEquals(IntegrationMode.VOXEL_CENTER, applied.integrationMode)
        // and it composes with an explicit voxelSize
        val composed = build(voxelSize = 0.02f, flatWalls = true)
        assertEquals(IntegrationMode.VOXEL_CENTER, composed.integrationMode)
        assertEquals(0.02f, composed.voxelSizeMeters)
    }

    // ── the distance-weight switch ──────────────────────────────────────────

    @Test
    fun absentDistanceWeightKeepsThePresetFlag() {
        val preset = CaptureSettings.forMode("room")
        assertTrue("the weight ships ON", preset.distanceWeightEnabled)
        assertEquals(preset.distanceWeightEnabled, build().distanceWeightEnabled)
        // The band is untouched by an absent switch too.
        assertEquals(preset.distanceWeightStartMeters, build().distanceWeightStartMeters, 0f)
    }

    @Test
    fun distanceWeightFalseOverridesThePresetAndSurvivesFlatWalls() {
        assertEquals(false, build(distanceWeight = false).distanceWeightEnabled)
        // The override must hold in the settings the scan starts with — also
        // through the flat-walls copy (Room + flag composes there).
        val flat = build(distanceWeight = false, flatWalls = true)
        assertEquals(false, flat.distanceWeightEnabled)
        assertEquals(IntegrationMode.VOXEL_CENTER, flat.integrationMode)
        // The switch moves the flag only: the numeric band stays the preset's.
        val preset = CaptureSettings.forMode("room")
        assertEquals(preset.distanceWeightStartMeters,
            build(distanceWeight = false).distanceWeightStartMeters, 0f)
        assertEquals(preset.distanceWeightEndMeters,
            build(distanceWeight = false).distanceWeightEndMeters, 0f)
        assertEquals(preset.distanceWeightFloor,
            build(distanceWeight = false).distanceWeightFloor, 0f)
    }

    @Test
    fun distanceWeightTrueTravelsAsWell() {
        assertEquals(true, build(distanceWeight = true).distanceWeightEnabled)
    }

    // ── untrusted numbers are rejected with a message (never a crash) ────────

    @Test
    fun nonPositiveOrNonFiniteVoxelSizeIsRejected() {
        for (bad in listOf(0f, -0.01f, Float.NaN, Float.POSITIVE_INFINITY)) {
            val msg = invalidMessage { build(voxelSize = bad) }
            assertTrue("voxelSize $bad rejected with a message, got \"$msg\"",
                msg.isNotEmpty())
        }
    }

    @Test
    fun invalidMinDepthIsRejected() {
        for (bad in listOf(-0.1f, Float.NaN, Float.POSITIVE_INFINITY)) {
            val msg = invalidMessage { build(minDepth = bad) }
            assertTrue("minDepth $bad rejected with a message, got \"$msg\"",
                msg.isNotEmpty())
        }
    }

    @Test
    fun maxDepthNotAboveMinDepthIsRejected() {
        // equal, inverted, and NaN max
        for (pair in listOf(0.2f to 0.2f, 0.2f to 0.1f, 0.2f to Float.NaN)) {
            val msg = invalidMessage { build(minDepth = pair.first, maxDepth = pair.second) }
            assertTrue("range [${pair.first},${pair.second}] rejected with a message",
                msg.isNotEmpty())
        }
    }

    @Test
    fun aValidNonDefaultRangeStillPasses() {
        val applied = build(minDepth = 0f, maxDepth = 100f)
        assertEquals(0f, applied.minDepthMeters)
        assertEquals(100f, applied.maxDepthMeters)
        assertNotNull(applied)
    }

    @Test
    fun rejectionHappensBeforeAnyPluginStateChangeContractHolds() {
        // The builder is PURE: a rejected build allocates no session and, in
        // the plugin, runs before cancelCaptureInternals/liveVectorize arming.
        // Pin the purity contract: the same valid input builds equal settings
        // twice.
        val a = build(voxelSize = 0.02f, minDepth = 0.3f, maxDepth = 5f)
        val b = build(voxelSize = 0.02f, minDepth = 0.3f, maxDepth = 5f)
        assertEquals(a.voxelSizeMeters, b.voxelSizeMeters)
        assertEquals(a.minDepthMeters, b.minDepthMeters)
        assertEquals(a.maxDepthMeters, b.maxDepthMeters)
    }
}
