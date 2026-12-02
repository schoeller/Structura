package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.cos
import kotlin.math.sin

/**
 * Pure JVM tests for [SpatialCoverageMath] — no TsdfGrid, no Android, no
 * ARCore. Pins the bearing convention (0 = −Z initial facing, 90 = +X right),
 * the elevation bands, the relative sector scoring, the camera dead zone and
 * the empty-input safety of the live spatial-coverage measure.
 */
class SpatialCoverageTest {

    // ── helpers ──────────────────────────────────────────────────────────────

    private fun pt(x: Float, y: Float, z: Float) = floatArrayOf(x, y, z)

    private fun pts(vararg points: FloatArray): FloatArray {
        val out = FloatArray(points.size * 3)
        points.forEachIndexed { i, p -> p.copyInto(out, i * 3) }
        return out
    }

    // ── wall ahead only ──────────────────────────────────────────────────────

    @Test
    fun wallAheadOnly_scoresSector0OthersZero() {
        // A lone wall cannot define its own origin (the point median falls ON
        // the wall), so the vantage is pinned at the camera — where a real
        // scan's surrounding structure puts it. The sector grid is ABSOLUTE
        // (0° = initial facing, widening to the right), so the fixture wall is
        // placed fully inside sector 0's [0°,45°) span — a wall centred
        // exactly on −Z would legitimately straddle sectors 7 and 0.
        val wall = ArrayList<FloatArray>()
        for (x in 0..2) for (j in 0..2) {
            wall.add(pt(0.1f + x * 0.2f, 1.0f + j * 0.25f, -2f))
        }
        val c = SpatialCoverageMath.computeWithOrigin(pts(*wall.toTypedArray()), 0f, 1.25f, 0f)
        assertTrue("sector 0 should be observed, was ${c.sectors[0]}", c.sectors[0] > 0.9f)
        for (s in 1 until 8) assertEquals("sector $s must be 0", 0f, c.sectors[s], 0f)
        assertEquals(0f, c.floor, 0f)
        assertEquals(0f, c.ceiling, 0f)
    }

    // ── full ring of walls ───────────────────────────────────────────────────

    @Test
    fun fullRing_allSectorsRoughlyEqualNearOne() {
        val points = ArrayList<FloatArray>()
        for (k in 0 until 8) {
            val bearing = Math.toRadians(22.5 + k * 45.0) // centre of sector k
            for (j in 0..2) {
                points.add(pt(
                    (3.0 * sin(bearing)).toFloat(),
                    1.4f + j * 0.1f,
                    (-3.0 * cos(bearing)).toFloat()))
            }
        }
        val c = SpatialCoverageMath.compute(pts(*points.toTypedArray()))
        for (i in 0 until 8) {
            assertTrue("sector $i should be ~full, was ${c.sectors[i]}", c.sectors[i] > 0.99f)
        }
        assertEquals(0f, c.floor, 0f)
        assertEquals(0f, c.ceiling, 0f)
    }

    // ── floor only ───────────────────────────────────────────────────────────

    @Test
    fun floorOnly_floorPositiveWallsZero() {
        val points = ArrayList<FloatArray>()
        // A floor ring 0.5 m out: every bandable point lies well below the
        // mean height the origin sits at.
        for (k in 0 until 12) {
            val a = Math.toRadians(k * 30.0)
            points.add(pt((0.5 * cos(a)).toFloat(), 0f, (0.5 * sin(a)).toFloat()))
        }
        // Overhead points DIRECTLY at the camera's XZ position: inside the
        // 0.2 m dead zone, so they band nowhere — but they lift the mean
        // height of the origin, exactly what the dead zone exists for.
        for (j in 0 until 4) points.add(pt(0.03f * j, 2.5f, -0.03f * j))
        val c = SpatialCoverageMath.compute(pts(*points.toTypedArray()))
        assertTrue("floor should be observed, was ${c.floor}", c.floor > 0f)
        for (i in 0 until 8) assertEquals("sector $i must be 0", 0f, c.sectors[i], 0f)
        assertEquals(0f, c.ceiling, 0f)
    }

    // ── bearing convention ───────────────────────────────────────────────────

    @Test
    fun bearingConvention_minusZ0_plusX2_plusZ4_minusX6() {
        assertEquals(0.0, SpatialCoverageMath.bearingDeg(0f, -2f), 1e-9)
        assertEquals(90.0, SpatialCoverageMath.bearingDeg(2f, 0f), 1e-9)
        assertEquals(180.0, SpatialCoverageMath.bearingDeg(0f, 2f), 1e-9)
        assertEquals(270.0, SpatialCoverageMath.bearingDeg(-2f, 0f), 1e-9)
        assertEquals(0, SpatialCoverageMath.sectorIndexForBearing(0.0))
        assertEquals(2, SpatialCoverageMath.sectorIndexForBearing(90.0))
        assertEquals(4, SpatialCoverageMath.sectorIndexForBearing(180.0))
        assertEquals(6, SpatialCoverageMath.sectorIndexForBearing(270.0))
        // End-to-end: one point straight ahead lands in sector 0.
        val c = SpatialCoverageMath.computeWithOrigin(pts(pt(0f, 1.5f, -2f)), 0f, 1.5f, 0f)
        assertEquals(1f, c.sectors[0], 1e-4f)
    }

    @Test
    fun compute_originIsMedianXZAndMeanHeight() {
        // Two opposing walls: the point medians sit halfway between them, so
        // the walls are seen LEFT (-X → sector 6) and RIGHT (+X → sector 2).
        // All points lie exactly on each wall's bearing ray (z = 0) — any
        // ±z spread would rotate the wall's outer points across the sector
        // boundary (bearing is absolute, not per-wall).
        val c = SpatialCoverageMath.compute(pts(
            pt(-1f, 1.4f, 0f), pt(-1f, 1.5f, 0f), pt(-1f, 1.6f, 0f),
            pt(1f, 1.4f, 0f), pt(1f, 1.5f, 0f), pt(1f, 1.6f, 0f),
        ))
        assertEquals(1f, c.sectors[2], 1e-3f)
        assertEquals(1f, c.sectors[6], 1e-3f)
        for (i in intArrayOf(0, 1, 3, 4, 5, 7)) assertEquals(0f, c.sectors[i], 0f)
    }

    // ── camera yaw ───────────────────────────────────────────────────────────

    @Test
    fun cameraYaw_matchesBearingConvention() {
        assertEquals(0.0, SpatialCoverageMath.cameraYawDeg(0f, -1f), 1e-9)
        assertEquals(90.0, SpatialCoverageMath.cameraYawDeg(1f, 0f), 1e-9)
        assertEquals(180.0, SpatialCoverageMath.cameraYawDeg(0f, 1f), 1e-9)
        assertEquals(270.0, SpatialCoverageMath.cameraYawDeg(-1f, 0f), 1e-9)
        // Just shy of due north-of-initial: wraps near 360, not 0.
        assertEquals(359.0, SpatialCoverageMath.cameraYawDeg(-0.01745f, -0.99985f), 0.01)
    }

    // ── largest gap ──────────────────────────────────────────────────────────

    @Test
    fun largestGap_lowestSectorFirstOnTies() {
        assertEquals(3, SpatialCoverageMath.largestGap(
            floatArrayOf(1f, 1f, 1f, 0f, 0.5f, 1f, 1f, 1f)))
        assertEquals(5, SpatialCoverageMath.largestGap(
            floatArrayOf(1f, 1f, 1f, 1f, 0.5f, 0.2f, 1f, 0.5f)))
        // All equal → the first index.
        assertEquals(0, SpatialCoverageMath.largestGap(
            floatArrayOf(1f, 1f, 1f, 1f, 1f, 1f, 1f, 1f)))
    }

    // ── dead zone ────────────────────────────────────────────────────────────

    @Test
    fun nearPointsAreIgnored() {
        // Two points inside the 0.2 m XZ dead zone create no coverage…
        val c = SpatialCoverageMath.computeWithOrigin(
            pts(pt(0.1f, 1.5f, 0f), pt(0f, 1.6f, 0.1f)), 0f, 1.5f, 0f)
        for (i in 0 until 8) assertEquals(0f, c.sectors[i], 0f)
        assertEquals(0f, c.floor, 0f)
        assertEquals(0f, c.ceiling, 0f)
        // …while the same direction beyond the dead zone does.
        val c2 = SpatialCoverageMath.computeWithOrigin(pts(pt(2f, 1.5f, 0f)), 0f, 1.5f, 0f)
        assertTrue(c2.sectors[2] > 0f)
    }

    // ── empty input ──────────────────────────────────────────────────────────

    @Test
    fun emptyInput_allZerosWithoutThrowing() {
        val c = SpatialCoverageMath.compute(FloatArray(0))
        for (i in 0 until 8) assertEquals(0f, c.sectors[i], 0f)
        assertEquals(0f, c.floor, 0f)
        assertEquals(0f, c.ceiling, 0f)
        val c2 = SpatialCoverageMath.computeWithOrigin(FloatArray(0), 0f, 0f, 0f)
        assertEquals(0, SpatialCoverageMath.largestGap(c2.sectors))
    }
}
