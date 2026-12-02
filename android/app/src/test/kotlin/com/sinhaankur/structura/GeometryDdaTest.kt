package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.floor

private typealias Cell = Triple<Int, Int, Int>

/** Independent slab-reference tests for the truncation-band DDA. */
class GeometryDdaTest {

    private fun traverse(
        origin: FloatArray,
        direction: FloatArray,
        t0: Float,
        t1: Float,
        vs: Float,
    ): Set<Cell> {
        val cells = ArrayList<Cell>()
        VoxelDda.traverse(origin, direction, t0, t1, vs) { x, y, z ->
            cells.add(Cell(x, y, z))
        }
        assertEquals("DDA must not visit a cell twice", cells.size, cells.toSet().size)
        return cells.toSet()
    }

    /**
     * Independent reference: enumerate cells in the segment bounds and solve
     * their three ray/box slab intersections. Only positive-length intersections
     * count, so a simultaneous edge/corner crossing does not invent side cells.
     */
    private fun reference(
        origin: FloatArray,
        direction: FloatArray,
        t0: Float,
        t1: Float,
        vs: Float,
    ): Set<Cell> {
        val o = origin.map { it.toDouble() }
        val d = direction.map { it.toDouble() }
        val start = DoubleArray(3) { o[it] + t0.toDouble() * d[it] }
        val finish = DoubleArray(3) { o[it] + t1.toDouble() * d[it] }
        val lo = IntArray(3) { floor(minOf(start[it], finish[it]) / vs).toInt() }
        val hi = IntArray(3) { floor(maxOf(start[it], finish[it]) / vs).toInt() }
        val result = HashSet<Cell>()
        for (x in lo[0]..hi[0]) for (y in lo[1]..hi[1]) for (z in lo[2]..hi[2]) {
            val cell = intArrayOf(x, y, z)
            var enter = t0.toDouble()
            var exit = t1.toDouble()
            var intersects = true
            for (axis in 0 until 3) {
                val min = cell[axis] * vs.toDouble()
                val max = (cell[axis] + 1) * vs.toDouble()
                if (d[axis] == 0.0) {
                    if (o[axis] < min || o[axis] > max) intersects = false
                } else {
                    val a = (min - o[axis]) / d[axis]
                    val b = (max - o[axis]) / d[axis]
                    enter = maxOf(enter, minOf(a, b))
                    exit = minOf(exit, maxOf(a, b))
                }
            }
            if (intersects && enter < exit) result.add(Cell(x, y, z))
        }
        return result
    }

    private fun assertMatchesReference(
        origin: FloatArray,
        direction: FloatArray,
        t0: Float,
        t1: Float,
        vs: Float = 1f,
    ): Set<Cell> {
        val expected = reference(origin, direction, t0, t1, vs)
        val actual = traverse(origin, direction, t0, t1, vs)
        assertEquals(expected, actual)
        return actual
    }

    @Test
    fun axialRayMatchesReferenceAndStopsAtT1() {
        val actual = assertMatchesReference(
            floatArrayOf(0.25f, 0.25f, 0.25f),
            floatArrayOf(1f, 0f, 0f),
            t0 = 10f, t1 = 13.25f)
        assertEquals(setOf(Cell(10, 0, 0), Cell(11, 0, 0),
            Cell(12, 0, 0), Cell(13, 0, 0)), actual)
        assertTrue("no cell beyond t1", actual.none { it.first > 13 })
    }

    @Test
    fun offAxisRayMatchesExactReferenceSet() {
        assertMatchesReference(
            floatArrayOf(0.13f, 0.27f, 0.41f),
            floatArrayOf(0.83f, 0.55f, -0.37f),
            t0 = 2.4f, t1 = 5.1f, vs = 0.5f)
    }

    @Test
    fun negativeDirectionsMatchExactReferenceSet() {
        assertMatchesReference(
            floatArrayOf(0.2f, 0.7f, 0.4f),
            floatArrayOf(-0.7f, -0.2f, -0.5f),
            t0 = 3f, t1 = 5f, vs = 0.25f)
    }

    @Test
    fun zeroDirectionsAndTiedCrossingsAreExplicit() {
        val actual = assertMatchesReference(
            floatArrayOf(0.25f, 0.25f, 0.25f),
            floatArrayOf(1f, 1f, 0f),
            t0 = 0f, t1 = 2.1f)
        assertEquals(setOf(Cell(0, 0, 0), Cell(1, 1, 0), Cell(2, 2, 0)), actual)
        assertTrue("zero Z must remain in its initial plane", actual.all { it.third == 0 })
        assertTrue("ties must not add axis-order-dependent side cells",
            actual.none { it.first != it.second })
    }

    @Test
    fun distantWallVisitsOnlyItsLocalBand() {
        val origin = floatArrayOf(0.023f, 0.031f, 0f)
        val direction = floatArrayOf(0f, 0f, -1f)
        val near = assertMatchesReference(origin, direction, 1f, 1.23f, 0.05f)
        val far = assertMatchesReference(origin, direction, 50f, 50.23f, 0.05f)
        assertEquals("band-local count must not grow with absolute depth", near.size, far.size)
        assertTrue("far band visited ${far.size} cells, not depth/voxelSize", far.size < 16)
    }
}
