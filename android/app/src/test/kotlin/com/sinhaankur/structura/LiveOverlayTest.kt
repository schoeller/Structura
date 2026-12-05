package com.sinhaankur.structura

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertSame
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Pure JVM tests for the Phase 3 live-overlay channel contract (`setLiveOverlay`):
 *
 *  - payload validation ([LiveOverlayCodec.parse]): missing/mistyped arguments,
 *    mismatched per-object lengths, sum(counts)·3 ≠ points.size, negative
 *    counts and non-finite values are ALL rejected (the plugin answers
 *    `invalid-overlay` and does not touch what is drawn); an empty payload is
 *    valid and clears;
 *  - fan-triangulation of a closed outline ([LiveOverlayCodec.fanIndices]):
 *    exactly n−2 triangles with the (0, i, i+1) fan and winding;
 *  - the per-class colour table and the global overlay alpha constant;
 *  - the [LiveOverlayObjects] helpers the renderer's upload/draw loops use.
 */
class LiveOverlayTest {

    // ── payload validation ───────────────────────────────────────────────────

    @Test
    fun parse_validMultiObjectPayload_keepsEverythingVerbatim() {
        // object 0: a wall outline (4 vertices), object 1: a ground triangle.
        val points = floatArrayOf(
            0f, 0f, 0f, 1f, 0f, 0f, 1f, 0f, 1f, 0f, 0f, 1f, // wall quad
            2f, -1f, 2f, 3f, -1f, 2f, 2f, -1f, 3f,          // ground triangle
        )
        val counts = intArrayOf(4, 3)
        val classCodes = intArrayOf(LiveOverlayCodec.CLASS_WALL, LiveOverlayCodec.CLASS_GROUND)
        val alphas = floatArrayOf(0.8f, 0.25f)
        val parsed = LiveOverlayCodec.parse(points, counts, classCodes, alphas)
        assertSame(points, parsed.points)
        assertSame(counts, parsed.counts)
        assertSame(classCodes, parsed.classCodes)
        assertSame(alphas, parsed.alphas)
        assertEquals(2, parsed.objectCount)
        assertFalse(parsed.isBlank)
        assertEquals("offsets follow counts order", 0, parsed.pointOffset(0))
        assertEquals(12, parsed.pointOffset(1))
    }

    @Test
    fun parse_emptyPayloadIsValid_andClears() {
        // No objects at all.
        val none = LiveOverlayCodec.parse(FloatArray(0), IntArray(0), IntArray(0), FloatArray(0))
        assertEquals(0, none.objectCount)
        assertTrue(none.isBlank)
        // Objects that all have zero outline vertices — also a clear.
        val zeros = LiveOverlayCodec.parse(
            FloatArray(0), intArrayOf(0, 0), intArrayOf(1, 2), floatArrayOf(0.5f, 0.5f))
        assertEquals(2, zeros.objectCount)
        assertTrue("all-zero counts must draw nothing", zeros.isBlank)
    }

    @Test
    fun parse_missingOrMistypedArgumentsAreRejected() {
        val points = floatArrayOf(0f, 0f, 0f, 1f, 0f, 0f, 1f, 0f, 1f)
        assertThrows(LiveOverlayCodec.InvalidOverlay::class.java) {
            LiveOverlayCodec.parse(null, intArrayOf(3), intArrayOf(2), floatArrayOf(1f))
        }
        assertThrows(LiveOverlayCodec.InvalidOverlay::class.java) {
            LiveOverlayCodec.parse(points, null, intArrayOf(2), floatArrayOf(1f))
        }
        assertThrows(LiveOverlayCodec.InvalidOverlay::class.java) {
            LiveOverlayCodec.parse(points, intArrayOf(3), null, floatArrayOf(1f))
        }
        assertThrows(LiveOverlayCodec.InvalidOverlay::class.java) {
            LiveOverlayCodec.parse(points, intArrayOf(3), intArrayOf(2), null)
        }
    }

    @Test
    fun parse_mismatchedPerObjectLengthsAreRejected() {
        val points = FloatArray(4 * 3)
        assertThrows(LiveOverlayCodec.InvalidOverlay::class.java) {
            LiveOverlayCodec.parse(points, intArrayOf(4), intArrayOf(2, 2), floatArrayOf(1f))
        }
        assertThrows(LiveOverlayCodec.InvalidOverlay::class.java) {
            LiveOverlayCodec.parse(points, intArrayOf(4), intArrayOf(2), floatArrayOf(1f, 1f))
        }
    }

    @Test
    fun parse_pointLengthDisagreementsAreRejected() {
        // Not a multiple of three.
        assertThrows(LiveOverlayCodec.InvalidOverlay::class.java) {
            LiveOverlayCodec.parse(FloatArray(4), IntArray(0), IntArray(0), FloatArray(0))
        }
        // sum(counts)·3 ≠ points.size (a missing vertex).
        assertThrows(LiveOverlayCodec.InvalidOverlay::class.java) {
            LiveOverlayCodec.parse(
                FloatArray(3 * 3), intArrayOf(4), intArrayOf(2), floatArrayOf(1f))
        }
        // Negative counts are never drawable — rejected, not clamped.
        assertThrows(LiveOverlayCodec.InvalidOverlay::class.java) {
            LiveOverlayCodec.parse(
                FloatArray(3 * 3), intArrayOf(-3), intArrayOf(2), floatArrayOf(1f))
        }
    }

    @Test
    fun parse_nonFinitePointsAndAlphasAreRejected() {
        val good = floatArrayOf(0f, 0f, 0f, 1f, 0f, 0f, 1f, 0f, 1f)
        for (bad in listOf(
            floatArrayOf(Float.NaN, 0f, 0f, 1f, 0f, 0f, 1f, 0f, 1f),
            floatArrayOf(0f, Float.POSITIVE_INFINITY, 0f, 1f, 0f, 0f, 1f, 0f, 1f),
            floatArrayOf(0f, 0f, 0f, 1f, 0f, Float.NEGATIVE_INFINITY, 1f, 0f, 1f),
        )) {
            assertThrows(LiveOverlayCodec.InvalidOverlay::class.java) {
                LiveOverlayCodec.parse(bad, intArrayOf(3), intArrayOf(2), floatArrayOf(1f))
            }
        }
        assertThrows(LiveOverlayCodec.InvalidOverlay::class.java) {
            LiveOverlayCodec.parse(good, intArrayOf(3), intArrayOf(2), floatArrayOf(Float.NaN))
        }
        assertThrows(LiveOverlayCodec.InvalidOverlay::class.java) {
            LiveOverlayCodec.parse(
                good, intArrayOf(3), intArrayOf(2), floatArrayOf(Float.POSITIVE_INFINITY))
        }
        // A valid payload parses after the rejections above: nothing stuck.
        val ok = LiveOverlayCodec.parse(good, intArrayOf(3), intArrayOf(2), floatArrayOf(0.9f))
        assertEquals(1, ok.objectCount)
    }

    // ── fan triangulation ────────────────────────────────────────────────────

    @Test
    fun fanIndices_triangleAndQuadFollowTheVertex0Fan() {
        assertArrayEquals(intArrayOf(0, 1, 2), LiveOverlayCodec.fanIndices(3))
        // A quad fans into two triangles around vertex 0.
        assertArrayEquals(intArrayOf(0, 1, 2, 0, 2, 3), LiveOverlayCodec.fanIndices(4))
    }

    @Test
    fun fanIndices_nVerticesYieldNMinus2Triangles_inTheDeclaredWinding() {
        for (n in 3..24) {
            val idx = LiveOverlayCodec.fanIndices(n)
            assertEquals("3·(n−2) indices", (n - 2) * 3, idx.size)
            for (t in 0 until n - 2) {
                val o = t * 3
                assertEquals("pivot is vertex 0", 0, idx[o])
                assertEquals("consecutive rim vertices", t + 1, idx[o + 1])
                assertEquals("consecutive rim vertices", t + 2, idx[o + 2])
            }
        }
    }

    @Test
    fun fanIndices_degenerateOutlinesYieldNoTriangles() {
        for (n in intArrayOf(0, 1, 2, -5)) {
            assertEquals(0, LiveOverlayCodec.fanIndices(n).size)
        }
    }

    @Test
    fun fanIndices_windingIsConsistentlyCounterClockwiseForACcwPolygon() {
        // Unit square in CCW order: every fan triangle must keep positive
        // signed area (the same triangle order the renderer uploads).
        val square = arrayOf(
            floatArrayOf(0f, 0f), floatArrayOf(1f, 0f),
            floatArrayOf(1f, 1f), floatArrayOf(0f, 1f))
        val idx = LiveOverlayCodec.fanIndices(4)
        for (t in 0 until 2) {
            val a = square[idx[t * 3]]
            val b = square[idx[t * 3 + 1]]
            val c = square[idx[t * 3 + 2]]
            val area2 = (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0])
            assertTrue("fan triangle $t must preserve CCW winding", area2 > 0f)
        }
    }

    // ── per-class colour table + alpha constant ──────────────────────────────

    private fun assertRgb(expected: FloatArray, actual: FloatArray) =
        assertArrayEquals(expected, actual, 1e-6f)

    @Test
    fun classColours_matchTheContractTable() {
        // Ground: green-ish — green clearly dominant.
        val ground = LiveOverlayCodec.classColour(LiveOverlayCodec.CLASS_GROUND)
        assertTrue(ground[1] > ground[0] && ground[1] > ground[2])
        // Road: dark grey — equal channels, well below white.
        val road = LiveOverlayCodec.classColour(LiveOverlayCodec.CLASS_ROAD)
        assertEquals(road[0], road[1], 1e-6f)
        assertEquals(road[1], road[2], 1e-6f)
        assertTrue(road[0] < 0.5f)
        // Wall: the brand cyan 0x4CC2FF.
        assertRgb(floatArrayOf(0x4C / 255f, 0xC2 / 255f, 0xFF / 255f),
            LiveOverlayCodec.classColour(LiveOverlayCodec.CLASS_WALL))
        // Sheet pile: amber — red dominant, blue near zero.
        val pile = LiveOverlayCodec.classColour(LiveOverlayCodec.CLASS_SHEET_PILE)
        assertTrue(pile[0] > 0.9f && pile[1] > 0.6f && pile[2] < 0.2f)
        // Unclassified: white — and ANY unknown code falls back to white too.
        assertRgb(floatArrayOf(1f, 1f, 1f),
            LiveOverlayCodec.classColour(LiveOverlayCodec.CLASS_UNCLASSIFIED_PLANE))
        assertRgb(floatArrayOf(1f, 1f, 1f), LiveOverlayCodec.classColour(99))
        assertRgb(floatArrayOf(1f, 1f, 1f), LiveOverlayCodec.classColour(-1))
        // Ceiling (the code Dart's _classCode sends for a ceiling): a light
        // blue-violet of its own — no longer the unclassified white, and
        // clearly apart from the wall cyan and the sheet-pile amber.
        assertEquals(5, LiveOverlayCodec.CLASS_CEILING)
        val ceiling = LiveOverlayCodec.classColour(LiveOverlayCodec.CLASS_CEILING)
        assertRgb(LiveOverlayCodec.COLOR_CEILING, ceiling)
        assertTrue("blue dominant", ceiling[2] > ceiling[0] && ceiling[2] > ceiling[1])
        assertTrue("violet: more red than green", ceiling[0] > ceiling[1])
        assertTrue("light", ceiling[1] > 0.5f)
        assertRgb(floatArrayOf(1f, 1f, 1f), LiveOverlayCodec.classColour(6))
        val wall = LiveOverlayCodec.classColour(LiveOverlayCodec.CLASS_WALL)
        assertTrue("distinct from the wall cyan",
            (ceiling[0] - wall[0]) * (ceiling[0] - wall[0]) +
                (ceiling[1] - wall[1]) * (ceiling[1] - wall[1]) +
                (ceiling[2] - wall[2]) * (ceiling[2] - wall[2]) > 0.1f)
        val amber = LiveOverlayCodec.classColour(LiveOverlayCodec.CLASS_SHEET_PILE)
        assertTrue("distinct from the sheet-pile amber",
            (ceiling[0] - amber[0]) * (ceiling[0] - amber[0]) +
                (ceiling[1] - amber[1]) * (ceiling[1] - amber[1]) +
                (ceiling[2] - amber[2]) * (ceiling[2] - amber[2]) > 0.1f)
    }

    @Test
    fun ceilingClassCodeIsAcceptedByTheOverlayPayload() {
        // Code 5 is a valid class: the strict payload parser must not reject it.
        val snapshot = LiveOverlayCodec.parse(
            points = floatArrayOf(0f, 0f, 0f, 1f, 0f, 0f, 0f, 1f, 0f),
            counts = intArrayOf(3),
            classCodes = intArrayOf(LiveOverlayCodec.CLASS_CEILING),
            alphas = floatArrayOf(0.8f),
        )
        assertEquals(LiveOverlayCodec.CLASS_CEILING, snapshot.classCodes.single())
    }

    @Test
    fun globalOverlayAlpha_isTheNamedConstant() {
        // Composition (alpha × OVERLAY_ALPHA) happens in the GL pass; the
        // constant itself is pinned here so a change is a conscious decision.
        assertEquals(0.45f, LiveOverlayCodec.OVERLAY_ALPHA, 0f)
    }

    // ── renderer-facing helpers ──────────────────────────────────────────────

    @Test
    fun liveOverlayObjects_triangleCountsAndOffsetsFollowCounts() {
        val parsed = LiveOverlayCodec.parse(
            FloatArray((4 + 3 + 5) * 3),
            intArrayOf(4, 3, 5),
            intArrayOf(2, 0, 3),
            floatArrayOf(1f, 0.5f, 0.25f),
        )
        // n−2 triangles: 4 → 2, 3 → 1, 5 → 3.
        assertEquals(2, parsed.triangleCount(0))
        assertEquals(1, parsed.triangleCount(1))
        assertEquals(3, parsed.triangleCount(2))
        assertEquals(0, parsed.pointOffset(0))
        assertEquals(4 * 3, parsed.pointOffset(1))
        assertEquals((4 + 3) * 3, parsed.pointOffset(2))
        assertFalse(parsed.isBlank)
    }

    @Test
    fun liveOverlayObjects_degenerateOutlinesAreSkippedNotFatal() {
        val parsed = LiveOverlayCodec.parse(
            FloatArray((2 + 5 + 0) * 3),
            intArrayOf(2, 5, 0),
            intArrayOf(1, 2, 3),
            floatArrayOf(1f, 1f, 1f),
        )
        assertEquals(0, parsed.triangleCount(0))
        assertEquals(3, parsed.triangleCount(1))
        assertEquals(0, parsed.triangleCount(2))
        assertFalse(parsed.isBlank)
        // Offsets still respect the raw counts (a 2-vertex outline occupies its slot).
        assertEquals(0, parsed.pointOffset(0))
        assertEquals(2 * 3, parsed.pointOffset(1))
        assertEquals((2 + 5) * 3, parsed.pointOffset(2))
    }

    @Test
    fun fanAndObjectHelpers_agreeOnTriangleVertexTotals() {
        // The upload loop stages triangleCount(i)·3 vertices per object; the
        // tested fanIndices pattern must produce exactly that many indices.
        val counts = intArrayOf(3, 4, 6, 2)
        var total = 0
        for (n in counts) {
            val fan = LiveOverlayCodec.fanIndices(n)
            assertEquals(maxOf(0, n - 2) * 3, fan.size)
            total += fan.size
        }
        assertEquals("total staged vertices = Σ 3·max(0, n−2)",
            counts.sumOf { maxOf(0, it - 2) * 3 }, total)
    }
}
