package com.sinhaankur.structura

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * Pure JVM tests for the point-occlusion decision behind the "hide points
 * behind nearer objects" switch ([OcclusionBand]), its screen-position →
 * depth-texture lookup ([OcclusionUvMap]), the RGBA packing the WP_FRAGMENT
 * shader reads, and the [PointOcclusionFlag] switch itself. Every number
 * pinned here is a starting value that has never run on a phone: a change
 * to one of them must be a conscious decision.
 */
class OcclusionBandTest {

    private val eps = 1e-6f

    // ── the band ─────────────────────────────────────────────────────────────

    @Test
    fun invalidLiveDepth_failsOpen() {
        assertEquals(1f, OcclusionBand.alphaFor(3f, 0f, 255), eps)
        assertEquals(1f, OcclusionBand.alphaFor(3f, -0.5f, 255), eps)
        // NaN is "no depth" too, not a comparison that slips through.
        assertEquals(1f, OcclusionBand.alphaFor(3f, Float.NaN, 255), eps)
    }

    @Test
    fun lowConfidence_failsOpen_evenWhenTheSurfaceIsClearlyNearer() {
        assertEquals(1f, OcclusionBand.alphaFor(3f, 1f, OcclusionBand.MIN_CONFIDENCE - 1), eps)
        // A missing confidence image arrives as 255: reliable, so the depth
        // decides.
        assertEquals(0f, OcclusionBand.alphaFor(3f, 1f, 255), eps)
    }

    @Test
    fun liveDepthAtOrBeyondThePoint_isFullyVisible() {
        assertEquals(1f, OcclusionBand.alphaFor(3f, 3f, 255), eps)
        assertEquals(1f, OcclusionBand.alphaFor(3f, 4f, 255), eps)
        // A near surface INSIDE the near tolerance: still fully visible.
        assertEquals(1f, OcclusionBand.alphaFor(3f, 3f - 0.05f, 255), eps)
        assertEquals(1f, OcclusionBand.alphaFor(3f, 3f - OcclusionBand.NEAR_TOLERANCE_METERS, 255), eps)
    }

    @Test
    fun clearlyNearerLiveDepth_isFullyHidden() {
        assertEquals(0f, OcclusionBand.alphaFor(3f, 1f, 255), eps)
        val far = OcclusionBand.farTolerance(3f)
        assertEquals(0f, OcclusionBand.alphaFor(3f, 3f - far, 255), eps)
        assertEquals(0f, OcclusionBand.alphaFor(3f, 3f - far - 0.5f, 255), eps)
    }

    @Test
    fun betweenTheTolerances_theAlphaIsLinear() {
        val near = OcclusionBand.NEAR_TOLERANCE_METERS
        val far = OcclusionBand.farTolerance(3f)
        // Half way between the two edges: half visible.
        val half = 3f - (near + far) / 2f
        assertEquals(0.5f, OcclusionBand.alphaFor(3f, half, 255), 1e-4f)
        // Quarter of the band above the hide edge: a quarter visible.
        val quarter = 3f - far + (far - near) / 4f
        assertEquals(0.25f, OcclusionBand.alphaFor(3f, quarter, 255), 1e-4f)
    }

    @Test
    fun farTolerance_hasAFloorAndGrowsWithDistance() {
        assertEquals(OcclusionBand.FAR_TOLERANCE_MIN_METERS, OcclusionBand.farTolerance(1f), eps)
        assertEquals(OcclusionBand.FAR_TOLERANCE_MIN_METERS, OcclusionBand.farTolerance(5f), eps)
        // 2 % of 20 m = 0.4 m — wider than the floor, and wider than near.
        assertEquals(0.4f, OcclusionBand.farTolerance(20f), 1e-5f)
        assertTrue(OcclusionBand.farTolerance(20f) > OcclusionBand.farTolerance(5f))
        // The band always has a positive width (never a division by zero).
        assertTrue(OcclusionBand.farTolerance(0.1f) > OcclusionBand.NEAR_TOLERANCE_METERS)
    }

    @Test
    fun fartherPoints_needABiggerGapBeforeTheyHide() {
        // A 0.2 m nearer surface hides a 3 m point (far tolerance 0.16)…
        assertEquals(0f, OcclusionBand.alphaFor(3f, 2.8f, 255), eps)
        // …but a 20 m point keeps a faint share (far tolerance 0.4).
        assertTrue(OcclusionBand.alphaFor(20f, 19.8f, 255) > 0.5f)
    }

    @Test
    fun startingValues_areTheDocumentedOnes() {
        assertEquals(0.08f, OcclusionBand.NEAR_TOLERANCE_METERS, 0f)
        assertEquals(0.16f, OcclusionBand.FAR_TOLERANCE_MIN_METERS, 0f)
        assertEquals(0.02f, OcclusionBand.FAR_TOLERANCE_FRACTION, 0f)
        assertEquals(64, OcclusionBand.MIN_CONFIDENCE)
    }

    // ── copy freshness ───────────────────────────────────────────────────────

    @Test
    fun copyFreshness_failsOpenWithoutACopyOrWhenTooOld() {
        assertFalse(OcclusionBand.isCopyFresh(0L, 1_000L))
        val copied = 10_000_000_000L
        assertTrue(OcclusionBand.isCopyFresh(copied, copied))
        assertTrue(OcclusionBand.isCopyFresh(copied, copied + OcclusionBand.MAX_COPY_AGE_NANOS))
        assertFalse(OcclusionBand.isCopyFresh(copied, copied + OcclusionBand.MAX_COPY_AGE_NANOS + 1))
        // A copy stamped in the future is not a usable copy either.
        assertFalse(OcclusionBand.isCopyFresh(copied, copied - 1))
    }

    // ── the texture packing ──────────────────────────────────────────────────

    @Test
    fun pack_splitsTheMillimetresIntoTwoBytesAndKeepsConfidenceBeside() {
        // 2×2 depth with two padding bytes per row (stride 6); confidence
        // 200, 10 / 200, 200 with two padding bytes per row (stride 4).
        // Depths: 1000 mm, 300 mm / 10000 mm, 2000 mm.
        val depth = bytes(
            0xE8, 0x03, 0x2C, 0x01, 0x00, 0x00,
            0x10, 0x27, 0xD0, 0x07, 0x00, 0x00,
        )
        val conf = bytes(200, 10, 0, 0, 200, 200, 0, 0)
        val dst = ByteBuffer.allocate(OcclusionBand.textureBytes(2, 2))

        OcclusionBand.pack(dst, depth, 6, conf, 4, 2, 2)

        // 1000 mm = 0x03E8 (little-endian) → r = low byte, g = high byte.
        // Ready for glTexSubImage2D: position 0, limit = the payload.
        assertEquals(0, dst.position())
        assertEquals(16, dst.limit())
        assertArrayEquals(
            byteArray(
                0xE8, 0x03, 200, 255, 0x2C, 0x01, 10, 255,
                0x10, 0x27, 200, 255, 0xD0, 0x07, 200, 255,
            ),
            ByteArray(16).also { dst.get(it) },
        )
        // The millimetre values the shader recombines (r·255 + g·255·256).
        assertEquals(1000, (0xE8 and 0xFF) + (0x03 and 0xFF) * 256)
        assertEquals(300, (0x2C and 0xFF) + (0x01 and 0xFF) * 256)
        assertEquals(10000, (0x10 and 0xFF) + (0x27 and 0xFF) * 256)
        assertEquals(2000, (0xD0 and 0xFF) + (0x07 and 0xFF) * 256)
    }

    @Test
    fun pack_withoutConfidence_writesReliable255() {
        val depth = bytes(0x10, 0x27, 0x00, 0x00, 0xD0, 0x07, 0x00, 0x00) // 10000, 2000
        val dst = ByteBuffer.allocate(OcclusionBand.textureBytes(1, 2))

        // One pixel per row (stride 4: two bytes of padding each).
        OcclusionBand.pack(dst, depth, 4, null, 0, 1, 2)

        assertArrayEquals(
            byteArray(0x10, 0x27, 255, 255, 0xD0, 0x07, 255, 255),
            ByteArray(8).also { dst.get(it) },
        )
    }

    @Test
    fun pack_doesNotMoveTheCallersBuffers() {
        val depth = bytes(0x01, 0x00, 0x02, 0x00)
        depth.position(0)
        val conf = bytes(7, 9)
        val dst = ByteBuffer.allocate(OcclusionBand.textureBytes(2, 1))

        OcclusionBand.pack(dst, depth, 2, conf, 2, 2, 1)

        assertEquals(0, depth.position())
        assertEquals(0, conf.position())
        assertArrayEquals(byteArray(1, 0, 7, 255, 2, 0, 9, 255), ByteArray(8).also { dst.get(it) })
    }

    // ── the NDC → depth-texture lookup ───────────────────────────────────────

    @Test
    fun uvMap_reproducesEveryCornerOfAnAffineQuad() {
        // A flip + scale + shift, like a rotated display: (-1,-1)→(0,1),
        // (1,-1)→(1,1), (-1,1)→(0,0), (1,1)→(1,0).
        val map = OcclusionUvMap.fromQuad(floatArrayOf(0f, 1f, 1f, 1f, 0f, 0f, 1f, 0f))
        assertNotNull(map)
        assertEquals(0f, map!![0] + map[2] * -1 + map[4] * -1, eps)
        assertEquals(1f, map[1] + map[3] * -1 + map[5] * -1, eps)
        assertEquals(0f, map[1] + map[3] * 1 + map[5] * 1, eps)
        assertEquals(1f, map[0] + map[2] * 1 + map[4] * 1, eps)
        // The screen centre lands on the texture centre (the intercept).
        assertEquals(0.5f, map[0], eps)
        assertEquals(0.5f, map[1], eps)
    }

    @Test
    fun uvMap_rejectsAQuadThatIsNotAffineOrIsUnusable() {
        // The fourth corner does not fit the plane of the other three.
        assertNull(OcclusionUvMap.fromQuad(floatArrayOf(0f, 0f, 1f, 0f, 0f, 1f, 0.9f, 0.9f)))
        assertNull(OcclusionUvMap.fromQuad(floatArrayOf(0f, 0f, 1f, 0f, 0f, 1f)))
        assertNull(OcclusionUvMap.fromQuad(floatArrayOf(Float.NaN, 0f, 1f, 0f, 0f, 1f, 1f, 1f)))
    }

    // ── the switch ───────────────────────────────────────────────────────────

    @Test
    fun flag_defaultsFalse() {
        assertFalse(PointOcclusionFlag().enabled)
    }

    @Test
    fun set_followsTheChannelToggle_bothWays() {
        val flag = PointOcclusionFlag()
        flag.set(true)
        assertTrue(flag.enabled)
        flag.set(false)
        assertFalse(flag.enabled)
    }

    @Test
    fun resetForNewStart_restoresTheDefaultOff() {
        val flag = PointOcclusionFlag()
        flag.set(true)
        flag.resetForNewStart()
        assertFalse("a new start re-arms the default OFF", flag.enabled)
    }

    @Test
    fun methodAndArgumentNames_matchTheDartContract() {
        assertEquals("setPointOcclusion", PointOcclusionFlag.METHOD)
        assertEquals("enabled", PointOcclusionFlag.ARG_ENABLED)
    }

    @Test
    fun parseArgument_acceptsOnlyBooleans() {
        assertEquals(true, PointOcclusionFlag.parseArgument(true))
        assertEquals(false, PointOcclusionFlag.parseArgument(false))
        assertNull(PointOcclusionFlag.parseArgument(null))
        assertNull(PointOcclusionFlag.parseArgument("true"))
        assertNull(PointOcclusionFlag.parseArgument(1))
    }

    // ── helpers ──────────────────────────────────────────────────────────────

    private fun bytes(vararg v: Int): ByteBuffer =
        ByteBuffer.allocateDirect(v.size).order(ByteOrder.nativeOrder()).also {
            v.forEach { b -> it.put(b.toByte()) }
            it.flip()
        }

    private fun byteArray(vararg v: Int): ByteArray =
        ByteArray(v.size) { i -> v[i].toByte() }
}
