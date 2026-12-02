package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.abs
import kotlin.math.sqrt

/** Absolute-position and winding regressions for center-sampled Surface Nets. */
class GeometryLatticeTest {
    private val vs = 0.01f

    /** sdf = n·(p−p0): negative on the free side, positive in the solid. */
    private fun planeGrid(n: FloatArray, p0: FloatArray, radius: Int = 7): TsdfGrid {
        val grid = TsdfGrid(CaptureSettings(
            modeLabel = "centered-plane", voxelSizeMeters = vs,
            integrationMode = IntegrationMode.VOXEL_CENTER))
        for (x in -radius..radius) for (y in -radius..radius) for (z in -radius..radius) {
            val px = (x + 0.5f) * vs
            val py = (y + 0.5f) * vs
            val pz = (z + 0.5f) * vs
            val voxel = TsdfGrid.Voxel()
            voxel.sdf = n[0] * (px - p0[0]) + n[1] * (py - p0[1]) + n[2] * (pz - p0[2])
            voxel.weight = 1f
            grid.voxels[grid.keyFromIndices(x, y, z)] = voxel
        }
        return grid
    }

    private fun assertPlaneAt(n: FloatArray, p0: FloatArray) {
        val length = sqrt(n[0] * n[0] + n[1] * n[1] + n[2] * n[2])
        val unit = FloatArray(3) { n[it] / length }
        val mesh = SurfaceExtractor.extract(planeGrid(unit, p0))
        assertTrue("plane must produce vertices", mesh.vertexCount > 0)
        assertTrue("plane must produce quads", mesh.quadCount > 0)
        var worst = 0.0
        for (i in 0 until mesh.vertexCount) {
            val residual = unit[0] * (mesh.positions[i * 3] - p0[0]) +
                unit[1] * (mesh.positions[i * 3 + 1] - p0[1]) +
                unit[2] * (mesh.positions[i * 3 + 2] - p0[2])
            worst = maxOf(worst, abs(residual.toDouble()))
            assertTrue("finite position", mesh.positions[i * 3].isFinite() &&
                mesh.positions[i * 3 + 1].isFinite() && mesh.positions[i * 3 + 2].isFinite())
            assertTrue("finite normal", mesh.normals[i * 3].isFinite() &&
                mesh.normals[i * 3 + 1].isFinite() && mesh.normals[i * 3 + 2].isFinite())
        }
        // A linear field interpolates exactly. The old corner-based extraction
        // shifted every vertex by −vs/2 on EVERY axis and cannot meet this bound.
        assertTrue("absolute plane residual $worst", worst < 2e-6)

        // Outward is −gradient. Check actual triangle winding, not vertex normals.
        for (t in mesh.indices.indices step 3) {
            val a = mesh.indices[t]; val b = mesh.indices[t + 1]; val c = mesh.indices[t + 2]
            val ux = mesh.positions[b * 3] - mesh.positions[a * 3]
            val uy = mesh.positions[b * 3 + 1] - mesh.positions[a * 3 + 1]
            val uz = mesh.positions[b * 3 + 2] - mesh.positions[a * 3 + 2]
            val vx = mesh.positions[c * 3] - mesh.positions[a * 3]
            val vy = mesh.positions[c * 3 + 1] - mesh.positions[a * 3 + 1]
            val vz = mesh.positions[c * 3 + 2] - mesh.positions[a * 3 + 2]
            val cx = uy * vz - uz * vy
            val cy = uz * vx - ux * vz
            val cz = ux * vy - uy * vx
            val outwardDot = -(cx * unit[0] + cy * unit[1] + cz * unit[2])
            assertTrue("triangle $t has inward/degenerate winding: $outwardDot", outwardDot > 1e-12f)
        }
    }

    @Test
    fun centeredGridPlaneKeepsKnownAbsoluteSignedOffset() {
        assertPlaneAt(floatArrayOf(1f, 0f, 0f), floatArrayOf(0.007f, 0f, 0f))
    }

    @Test
    fun negativeAndOppositeFacingPlaneDoesNotShiftHalfVoxel() {
        assertPlaneAt(floatArrayOf(-1f, 0f, 0f), floatArrayOf(-0.013f, 0f, 0f))
    }

    @Test
    fun obliqueTranslatedPlaneUsesCenterToCenterCrossings() {
        // Nonzero component sum makes the old (−vs/2,−vs/2,−vs/2) displacement
        // visible in the absolute plane residual (it cannot hide in the plane).
        assertPlaneAt(floatArrayOf(1f, -2f, 3f), floatArrayOf(-0.013f, 0.007f, 0.021f))
    }

    @Test
    fun previewUsesTheSameCenterConventionForNegativeIndices() {
        val grid = TsdfGrid(CaptureSettings(voxelSizeMeters = vs))
        for ((x, sdf) in listOf(-1 to -0.001f, 0 to 0.001f)) {
            val voxel = TsdfGrid.Voxel()
            voxel.sdf = sdf
            voxel.weight = 1f
            grid.voxels[grid.keyFromIndices(x, 0, 0)] = voxel
        }
        val (samples, count) = SurfaceExtractor.snapshotSurface(grid, 10)
        assertEquals(2, count)
        val xs = (0 until count).map { samples[it * 6] }.sorted()
        assertEquals(-0.5f * vs, xs[0], 1e-8f)
        assertEquals(0.5f * vs, xs[1], 1e-8f)
    }

    @Test
    fun ambiguousCrossingConfigurationHasZeroNormalNotInventedPlusY() {
        val grid = TsdfGrid(CaptureSettings(voxelSizeMeters = vs))
        // A 3×3×3 checkerboard gives complete, quad-producing dual cells. All
        // 12 crossing-edge directions cancel in each cell, and opposite central
        // samples also cancel. Referenced vertices must retain an honest zero
        // normal rather than receiving a fabricated axis.
        for (x in 0..2) for (y in 0..2) for (z in 0..2) {
            val voxel = TsdfGrid.Voxel()
            voxel.sdf = if ((x xor y xor z) and 1 == 0) 0.001f else -0.001f
            voxel.weight = 1f
            grid.voxels[grid.keyFromIndices(x, y, z)] = voxel
        }
        val mesh = SurfaceExtractor.extract(grid)
        assertTrue(mesh.vertexCount > 0)
        assertTrue(mesh.quadCount > 0)
        for (i in 0 until mesh.vertexCount) {
            assertEquals(0f, mesh.normals[i * 3], 0f)
            assertEquals(0f, mesh.normals[i * 3 + 1], 0f)
            assertEquals(0f, mesh.normals[i * 3 + 2], 0f)
            assertFalse("zero is honest here; +Y would be fabricated",
                mesh.normals[i * 3 + 1] == 1f)
        }
    }

    @Test
    fun dualVertexWithoutAnyQuadIsNotExportedAsAnOrphan() {
        val grid = TsdfGrid(CaptureSettings(voxelSizeMeters = vs))
        // One isolated sign-changing cell has a dual vertex, but no primal edge
        // has the four cells required for a quad. Mesh and cloud must be empty.
        for (c in 0 until 8) {
            val voxel = TsdfGrid.Voxel()
            voxel.sdf = if ((c xor (c shr 1) xor (c shr 2)) and 1 == 0) 0.001f else -0.001f
            voxel.weight = 1f
            grid.voxels[grid.keyFromIndices(c and 1, c shr 1 and 1, c shr 2 and 1)] = voxel
        }
        val result = SurfaceExtractor.extractAll(grid)
        assertEquals(0, result.mesh.quadCount)
        assertEquals(0, result.mesh.vertexCount)
        assertEquals(0, result.mesh.indices.size)
        assertEquals(0, result.cloudCount)
    }
}
