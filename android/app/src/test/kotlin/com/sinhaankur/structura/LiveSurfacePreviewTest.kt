package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Pure JVM tests for the whole-camera-view surface preview:
 *
 *  - the [LiveSurfacePreviewFlag] defaults TRUE, honours the
 *    `setLiveSurfacePreview` toggles both ways, and is reset to TRUE for a
 *    new start — the plugin's `start` calls [LiveSurfacePreviewFlag.resetForNewStart]
 *    beside its other per-session resets (the Dart side re-sends the
 *    persisted choice right after start returns);
 *  - the strict argument parse: only a real Boolean passes;
 *  - the world-point pass draws with the NAMED constants — 3 dp point size
 *    scaled by display density and alpha 0.55 ([WorldPointPreview]) — so a
 *    change to either is a conscious decision.
 */
class LiveSurfacePreviewTest {

    // ── flag state ───────────────────────────────────────────────────────────

    @Test
    fun flag_defaultsTrue() {
        assertTrue(LiveSurfacePreviewFlag().enabled)
    }

    @Test
    fun set_followsTheChannelToggle_bothWays() {
        val flag = LiveSurfacePreviewFlag()
        flag.set(false)
        assertFalse(flag.enabled)
        flag.set(true)
        assertTrue(flag.enabled)
    }

    @Test
    fun resetForNewStart_restoresTheDefault() {
        val flag = LiveSurfacePreviewFlag()
        flag.set(false)
        flag.resetForNewStart()
        assertTrue("a new start re-arms the default ON", flag.enabled)
        // …and a flag the user left ON stays ON through a start too.
        flag.set(true)
        flag.resetForNewStart()
        assertTrue(flag.enabled)
    }

    // ── channel contract ─────────────────────────────────────────────────────

    @Test
    fun methodAndArgumentNames_matchTheDartContract() {
        assertEquals("setLiveSurfacePreview", LiveSurfacePreviewFlag.METHOD)
        assertEquals("enabled", LiveSurfacePreviewFlag.ARG_ENABLED)
    }

    @Test
    fun parseArgument_acceptsOnlyBooleans() {
        assertEquals(true, LiveSurfacePreviewFlag.parseArgument(true))
        assertEquals(false, LiveSurfacePreviewFlag.parseArgument(false))
        assertNull(LiveSurfacePreviewFlag.parseArgument(null))
        assertNull(LiveSurfacePreviewFlag.parseArgument("true"))
        assertNull(LiveSurfacePreviewFlag.parseArgument(1))
    }

    // ── the point pass's named style constants ───────────────────────────────

    @Test
    fun pointPassParameters_comeFromTheNamedConstants() {
        assertEquals(3f, WorldPointPreview.POINT_SIZE_DP, 0f)
        assertEquals(0.55f, WorldPointPreview.POINT_ALPHA, 0f)
    }

    @Test
    fun pointSize_scalesTheConstantByDisplayDensity() {
        assertEquals(3f, WorldPointPreview.pointSize(1f), 1e-6f)
        assertEquals(8.25f, WorldPointPreview.pointSize(2.75f), 1e-4f)
    }
}
