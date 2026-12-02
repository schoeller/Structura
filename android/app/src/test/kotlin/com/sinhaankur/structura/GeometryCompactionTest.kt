package com.sinhaankur.structura

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** Triangle acceptance, referenced-vertex compaction, and cloud identity. */
class GeometryCompactionTest {
    private fun voxel(grid: TsdfGrid, x: Int, y: Int, z: Int, sdf: Float) {
        val v = TsdfGrid.Voxel()
        v.sdf = sdf
        v.weight = 1f
        grid.voxels[grid.keyFromIndices(x, y, z)] = v
    }

    /** A finite, genuinely open plane patch with complete quads. */
    private fun planePatch(vs: Float = 0.01f): TsdfGrid {
        val grid = TsdfGrid(CaptureSettings(
            modeLabel = "compaction-plane", voxelSizeMeters = vs,
            integrationMode = IntegrationMode.VOXEL_CENTER))
        for (x in -3..3) for (y in -3..3) for (z in -3..3) {
            voxel(grid, x, y, z, (x + 0.5f) * vs - 0.003f)
        }
        return grid
    }

    private fun assertCompactAndCoherent(result: FusionResult, vs: Float) {
        val mesh = result.mesh
        assertEquals(mesh.vertexCount * 3, mesh.normals.size)
        assertEquals(mesh.vertexCount * 4, mesh.colors.size)
        assertEquals(0, mesh.indices.size % 3)
        val referenced = BooleanArray(mesh.vertexCount)
        for (index in mesh.indices) {
            assertTrue("index $index outside ${mesh.vertexCount} vertices",
                index >= 0 && index < mesh.vertexCount)
            referenced[index] = true
        }
        for (i in referenced.indices) {
            assertTrue("orphan vertex $i survived compaction", referenced[i])
        }
        assertEquals("every compacted vertex has at least one reference",
            mesh.vertexCount, mesh.indices.toSet().size)

        assertEquals(mesh.vertexCount, result.cloudCount)
        assertArrayEquals("cloud positions must be the compacted mesh positions",
            mesh.positions, result.cloudPositions, 0f)
        assertArrayEquals("cloud colours must be the compacted mesh colours",
            mesh.colors, result.cloudColors)

        val minArea = vs.toDouble() * vs.toDouble() * 1e-6
        for (t in mesh.indices.indices step 3) {
            val a = mesh.indices[t]; val b = mesh.indices[t + 1]; val c = mesh.indices[t + 2]
            val ux = mesh.positions[b * 3].toDouble() - mesh.positions[a * 3]
            val uy = mesh.positions[b * 3 + 1].toDouble() - mesh.positions[a * 3 + 1]
            val uz = mesh.positions[b * 3 + 2].toDouble() - mesh.positions[a * 3 + 2]
            val vx = mesh.positions[c * 3].toDouble() - mesh.positions[a * 3]
            val vy = mesh.positions[c * 3 + 1].toDouble() - mesh.positions[a * 3 + 1]
            val vz = mesh.positions[c * 3 + 2].toDouble() - mesh.positions[a * 3 + 2]
            val cx = uy * vz - uz * vy
            val cy = uz * vx - ux * vz
            val cz = ux * vy - uy * vx
            val area = kotlin.math.sqrt(cx * cx + cy * cy + cz * cz) * 0.5
            assertTrue("zero-area triangle at $t", area > minArea)
        }
    }

    @Test
    fun isolatedUnusedDualDoesNotChangeMeshOrCloud() {
        val grid = planePatch()
        val baseline = SurfaceExtractor.extractAll(grid)
        assertTrue(baseline.mesh.triangleCount > 0)
        assertCompactAndCoherent(baseline, grid.settings.voxelSizeMeters)

        // Far from the plane patch, this checkerboard cell creates one genuine
        // dual but no complete primal-edge quad: it must not become an orphan.
        for (c in 0 until 8) {
            val sdf = if ((c xor (c shr 1) xor (c shr 2)) and 1 == 0) 0.001f else -0.001f
            voxel(grid, 30 + (c and 1), 30 + (c shr 1 and 1), 30 + (c shr 2 and 1), sdf)
        }
        val result = SurfaceExtractor.extractAll(grid)
        assertCompactAndCoherent(result, grid.settings.voxelSizeMeters)
        assertEquals(baseline.mesh.vertexCount, result.mesh.vertexCount)
        assertEquals(baseline.mesh.triangleCount, result.mesh.triangleCount)
        assertArrayEquals(baseline.mesh.indices, result.mesh.indices)
        assertEquals("orphan changed mesh identity", baseline.meshSha256(), result.meshSha256())
        assertEquals("orphan changed cloud identity", baseline.cloudSha256(), result.cloudSha256())
    }

    @Test
    fun usedVerticesOnOpenBoundariesAreRetained() {
        val grid = planePatch()
        val result = SurfaceExtractor.extractAll(grid)
        assertCompactAndCoherent(result, grid.settings.voxelSizeMeters)
        val mesh = result.mesh
        val edgeUses = HashMap<Long, Int>()
        for (t in mesh.indices.indices step 3) {
            for (corner in 0 until 3) {
                val a = mesh.indices[t + corner]
                val b = mesh.indices[t + (corner + 1) % 3]
                val lo = minOf(a, b); val hi = maxOf(a, b)
                val key = (lo.toLong() shl 32) or (hi.toLong() and 0xffffffffL)
                edgeUses[key] = (edgeUses[key] ?: 0) + 1
            }
        }
        val openEdges = edgeUses.filterValues { it == 1 }
        assertTrue("fixture must have a real open boundary", openEdges.isNotEmpty())
        val boundaryVertices = openEdges.keys.flatMap { key ->
            listOf((key ushr 32).toInt(), key.toInt())
        }.toSet()
        assertTrue(boundaryVertices.isNotEmpty())
        // Membership in an emitted boundary edge is precisely the usage that
        // compaction must preserve; the generic reference assertion above
        // verifies that none of these vertices was discarded.
        assertTrue(boundaryVertices.all { it in mesh.indices.toSet() })
    }

    @Test
    fun coincidentDualsProduceNoDegenerateTrianglesOrCloud() {
        for (vs in floatArrayOf(0.01f, 0.001f)) {
            val grid = TsdfGrid(CaptureSettings(
                modeLabel = "degenerate-duals", voxelSizeMeters = vs))
            for (x in -1..1) for (y in -1..1) for (z in -1..1) {
                // Zero is on the nonnegative side. Every surrounding cell's
                // crossings therefore average to this same centre position.
                voxel(grid, x, y, z, if (x == 0 && y == 0 && z == 0) 0f else -vs)
            }
            val result = SurfaceExtractor.extractAll(grid)
            assertTrue("fixture contains candidate quads", result.mesh.quadCount > 0)
            assertEquals("all candidate triangles are coincident", 0, result.mesh.triangleCount)
            assertCompactAndCoherent(result, vs)
            assertEquals(0, result.mesh.vertexCount)
            assertEquals(0, result.cloudCount)
        }
    }
}
