package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Pure JVM tests for the camera-image switch:
 *
 *  - the [ShowCameraFlag] defaults FALSE (the capture view starts as one
 *    neutral dark grey — HIDDEN), honours the `setShowCamera` toggles both
 *    ways, and is reset to FALSE for a new start — the plugin's `start` calls
 *    [ShowCameraFlag.resetForNewStart] beside its other per-session resets
 *    (the Dart side re-sends the persisted choice right after start returns);
 *  - the strict argument parse: only a real Boolean passes;
 *  - the neutral background is the NAMED cross-platform constant
 *    [ArDepthRenderer.HIDDEN_CAMERA_COLOR_RGB] — dark grey 0x1C1C1E, the same
 *    single value the iOS side clears to — so a change to it is a conscious
 *    decision.
 *
 * The GL clear itself ([ArDepthRenderer.drawCameraBackground]) needs a live
 * EGL context: android.jar's GLES20 is not implemented in JVM unit tests, so
 * the draw call is exercised only on a device — these tests pin everything
 * the draw call reads (the flag, the method contract, the colour constant).
 */
class ShowCameraFlagTest {

    // ── flag state ───────────────────────────────────────────────────────────

    @Test
    fun flag_defaultsFalse() {
        assertFalse(ShowCameraFlag().enabled)
    }

    @Test
    fun set_followsTheChannelToggle_bothWays() {
        val flag = ShowCameraFlag()
        flag.set(true)
        assertTrue(flag.enabled)
        flag.set(false)
        assertFalse(flag.enabled)
    }

    @Test
    fun resetForNewStart_restoresTheDefault() {
        val flag = ShowCameraFlag()
        flag.set(true)
        flag.resetForNewStart()
        assertFalse("a new start re-arms the default HIDDEN", flag.enabled)
        // …and a flag the user left OFF stays OFF through a start too.
        flag.set(false)
        flag.resetForNewStart()
        assertFalse(flag.enabled)
    }

    // ── channel contract ─────────────────────────────────────────────────────

    @Test
    fun methodAndArgumentNames_matchTheDartContract() {
        assertEquals("setShowCamera", ShowCameraFlag.METHOD)
        assertEquals("enabled", ShowCameraFlag.ARG_ENABLED)
    }

    @Test
    fun parseArgument_acceptsOnlyBooleans() {
        assertEquals(true, ShowCameraFlag.parseArgument(true))
        assertEquals(false, ShowCameraFlag.parseArgument(false))
        assertNull(ShowCameraFlag.parseArgument(null))
        assertNull(ShowCameraFlag.parseArgument("true"))
        assertNull(ShowCameraFlag.parseArgument(1))
    }

    // ── the neutral background's named cross-platform constant ───────────────

    @Test
    fun hiddenCameraColor_isTheSharedDarkGrey() {
        assertEquals(0x1C1C1E, ArDepthRenderer.HIDDEN_CAMERA_COLOR_RGB)
    }
}
