package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.abs
import kotlin.math.sqrt

/**
 * Milestone 4 + 5 tests: Surface Nets correctness and the surface-only cloud.
 *
 * Pinned here:
 *  - quads ONLY for sign-changing shared primal edges (no interior sheets);
 *  - outward normals + CCW winding ⇒ POSITIVE signed volume ≈ the box volume;
 *  - normals are always finite and unit-length (deterministic fallback);
 *  - closed topology: every edge shared by exactly 2 triangles, χ = 2;
 *  - pack() emits surface-adjacent voxels only — not the TSDF band.
 */
class SurfaceNetsTest {

    /** Fill a grid's voxels directly from an analytic SDF (negative inside). */
    private fun boxGrid(half: Float = 0.06f, vs: Float = 0.01f): TsdfGrid {
        val grid = TsdfGrid(CaptureSettings(modeLabel = "sn-test", voxelSizeMeters = vs))
        val r = (half / vs).toInt() + 2
        for (x in -r..r) for (y in -r..r) for (z in -r..r) {
            val qx = abs(x * vs) - half
            val qy = abs(y * vs) - half
            val qz = abs(z * vs) - half
            val ox = maxOf(qx, 0f); val oy = maxOf(qy, 0f); val oz = maxOf(qz, 0f)
            val outside = sqrt(ox * ox + oy * oy + oz * oz)
            val inside = minOf(maxOf(qx, maxOf(qy, qz)), 0f)
            val d = outside + inside
            // The engine convention: sdf = t − z → NEGATIVE free space. Fill
            // with the NEGATED analytic distance (negative = outside).
            val v = TsdfGrid.Voxel()
            v.sdf = -d
            v.weight = 1f
            grid.voxels[grid.keyFromIndices(x, y, z)] = v
        }
        return grid
    }

    @Test
    fun cubeMeshIsClosedManifoldWithPositiveVolumeAndUnitNormals() {
        val vs = 0.01f
        val half = 0.06f
        val grid = boxGrid(half, vs)
        val mesh = SurfaceExtractor.extract(grid)

        assertTrue("nonzero triangle count", mesh.triangleCount > 0)
        assertEquals("quads triangulate 1:2", mesh.quadCount * 2, mesh.triangleCount)

        // finite + unit normals everywhere
        for (i in 0 until mesh.vertexCount) {
            val nx = mesh.normals[i * 3].toDouble()
            val ny = mesh.normals[i * 3 + 1].toDouble()
            val nz = mesh.normals[i * 3 + 2].toDouble()
            assertTrue("normal finite", nx.isFinite() && ny.isFinite() && nz.isFinite())
            val len = sqrt(nx * nx + ny * ny + nz * nz)
            assertTrue("normal unit (got $len)", abs(len - 1.0) < 1e-3)
        }

        // manifold: every undirected edge exactly twice
        val edges = HashMap<Long, Int>()
        for (t in 0 until mesh.indices.size step 3) {
            for (k in 0 until 3) {
                val a = mesh.indices[t + k]
                val b = mesh.indices[t + (k + 1) % 3]
                val key = if (a < b) a.toLong() * 0x100000000L + b else b.toLong() * 0x100000000L + a
                edges[key] = (edges[key] ?: 0) + 1
            }
        }
        assertTrue("all edges shared by exactly 2 triangles", edges.values.all { it == 2 })
        assertEquals("Euler characteristic of a sphere", 2,
            mesh.vertexCount - edges.size + mesh.triangleCount)

        // signed volume via divergence theorem: positive + ≈ true volume
        var vol = 0.0
        for (t in 0 until mesh.indices.size step 3) {
            fun px(k: Int) = mesh.positions[mesh.indices[t + k] * 3].toDouble()
            fun py(k: Int) = mesh.positions[mesh.indices[t + k] * 3 + 1].toDouble()
            fun pz(k: Int) = mesh.positions[mesh.indices[t + k] * 3 + 2].toDouble()
            val ax = px(0); val ay = py(0); val az = pz(0)
            val bx = px(1); val by = py(1); val bz = pz(1)
            val cx = px(2); val cy = py(2); val cz = pz(2)
            vol += (ax * (by * cz - bz * cy) - ay * (bx * cz - bz * cx) + az * (bx * cy - by * cx)) / 6.0
        }
        val trueVol = (2 * half) * (2 * half) * (2 * half).toDouble()
        assertTrue("signed volume must be POSITIVE (outward winding): $vol", vol > 0)
        assertTrue(
            "volume $vol within 5% of true $trueVol (Surface Nets shrink allowed)",
            abs(vol - trueVol) / trueVol < 0.05,
        )

        // completeness: the mesh spans the cube on every axis
        var minX = Float.MAX_VALUE; var maxX = -Float.MAX_VALUE
        var minY = Float.MAX_VALUE; var maxY = -Float.MAX_VALUE
        var minZ = Float.MAX_VALUE; var maxZ = -Float.MAX_VALUE
        for (i in 0 until mesh.vertexCount) {
            minX = minOf(minX, mesh.positions[i * 3]); maxX = maxOf(maxX, mesh.positions[i * 3])
            minY = minOf(minY, mesh.positions[i * 3 + 1]); maxY = maxOf(maxY, mesh.positions[i * 3 + 1])
            minZ = minOf(minZ, mesh.positions[i * 3 + 2]); maxZ = maxOf(maxZ, mesh.positions[i * 3 + 2])
        }
        assertEquals((2 * half), maxX - minX, 2 * vs)
        assertEquals((2 * half), maxY - minY, 2 * vs)
        assertEquals((2 * half), maxZ - minZ, 2 * vs)
    }

    @Test
    fun noQuadsAreEmittedDeepInsideTheSolid() {
        // The regression: the shipped code bridged any four vertex-bearing
        // neighbouring cells, stitching interior sheets. Every triangle
        // centroid must lie within the truncation band of the analytic surface.
        val vs = 0.01f
        val half = 0.06f
        val grid = boxGrid(half, vs)
        val mesh = SurfaceExtractor.extract(grid)

        fun analyticSdf(x: Float, y: Float, z: Float): Float {
            val qx = abs(x) - half; val qy = abs(y) - half; val qz = abs(z) - half
            val ox = maxOf(qx, 0f); val oy = maxOf(qy, 0f); val oz = maxOf(qz, 0f)
            return sqrt(ox * ox + oy * oy + oz * oz) + minOf(maxOf(qx, maxOf(qy, qz)), 0f)
        }
        var worst = 0f
        for (t in 0 until mesh.indices.size step 3) {
            val cx = (mesh.positions[mesh.indices[t] * 3] +
                mesh.positions[mesh.indices[t + 1] * 3] +
                mesh.positions[mesh.indices[t + 2] * 3]) / 3f
            val cy = (mesh.positions[mesh.indices[t] * 3 + 1] +
                mesh.positions[mesh.indices[t + 1] * 3 + 1] +
                mesh.positions[mesh.indices[t + 2] * 3 + 1]) / 3f
            val cz = (mesh.positions[mesh.indices[t] * 3 + 2] +
                mesh.positions[mesh.indices[t + 1] * 3 + 2] +
                mesh.positions[mesh.indices[t + 2] * 3 + 2]) / 3f
            worst = maxOf(worst, abs(analyticSdf(cx, cy, cz)))
        }
        assertTrue(
            "every triangle is a surface triangle; worst centroid |sdf| $worst m",
            worst <= vs * 2.5f,
        )
    }

    @Test
    fun missingGradientFallsBackToFiniteUnitNormals() {
        // A single-cell-thick observed shell: dual vertices at the boundary of
        // the observed volume have missing gradient samples and must fall back
        // to the crossing-edge average — finite, unit, deterministic.
        val vs = 0.01f
        val half = 0.05f
        val grid = TsdfGrid(CaptureSettings(modeLabel = "sn-edge", voxelSizeMeters = vs))
        // Only voxels with |sdf| ≤ 1.5 voxels are observed (a 3-voxel band):
        // interior cells have all 8 corners, boundary cells have missing
        // neighbours — exactly where the gradient fallback must engage.
        val r = (half / vs).toInt() + 3
        for (x in -r..r) for (y in -r..r) for (z in -r..r) {
            val qx = abs(x * vs) - half
            val qy = abs(y * vs) - half
            val qz = abs(z * vs) - half
            val ox = maxOf(qx, 0f); val oy = maxOf(qy, 0f); val oz = maxOf(qz, 0f)
            val outside = sqrt(ox * ox + oy * oy + oz * oz)
            val inside = minOf(maxOf(qx, maxOf(qy, qz)), 0f)
            val d = -(outside + inside) // engine convention
            if (abs(d) <= vs * 1.5f) {
                val v = TsdfGrid.Voxel()
                v.sdf = d
                v.weight = 1f
                grid.voxels[grid.keyFromIndices(x, y, z)] = v
            }
        }
        val mesh = SurfaceExtractor.extract(grid)
        assertTrue(mesh.vertexCount > 0)
        for (i in 0 until mesh.vertexCount) {
            val nx = mesh.normals[i * 3].toDouble()
            val ny = mesh.normals[i * 3 + 1].toDouble()
            val nz = mesh.normals[i * 3 + 2].toDouble()
            assertTrue(nx.isFinite() && ny.isFinite() && nz.isFinite())
            val len = sqrt(nx * nx + ny * ny + nz * nz)
            assertTrue("fallback normal unit (got $len)", abs(len - 1.0) < 1e-3)
        }
    }

    @Test
    fun coherentCloudIsTheMeshSurfaceItself() {
        // ONE coherent result: the cloud IS the mesh's vertex set (interpolated
        // zero crossings) — never a second voxel-centre layer.
        val vs = 0.01f
        val half = 0.06f
        val grid = boxGrid(half, vs)
        val fr = SurfaceExtractor.extractAll(grid)
        val count = fr.cloudCount
        assertTrue("cloud non-empty", count > 0)
        assertEquals("cloud == mesh vertices", fr.mesh.vertexCount, count)
        assertEquals("colours per point", count * 4, fr.cloudColors.size)

        fun analyticSdf(x: Float, y: Float, z: Float): Float {
            val qx = abs(x) - half; val qy = abs(y) - half; val qz = abs(z) - half
            val ox = maxOf(qx, 0f); val oy = maxOf(qy, 0f); val oz = maxOf(qz, 0f)
            return sqrt(ox * ox + oy * oy + oz * oz) + minOf(maxOf(qx, maxOf(qy, qz)), 0f)
        }
        var nearSurface = 0
        for (i in 0 until count) {
            val d = abs(analyticSdf(
                fr.cloudPositions[i * 3], fr.cloudPositions[i * 3 + 1], fr.cloudPositions[i * 3 + 2]))
            // dual vertices are interpolated zero crossings — on the surface
            // to within the lattice resolution
            if (d <= vs * 1.5f) nearSurface++
        }
        assertEquals("every cloud point is a surface point", count, nearSurface)
    }

    @Test
    fun extractionIsSparseInThePresenceOfFarOutliers() {
        // Work and memory must scale with OCCUPIED geometry, not the distance
        // between outliers: a stray voxel 300 cells away must not make the
        // extractor visit a range³ volume.
        val vs = 0.01f
        val half = 0.06f
        val grid = boxGrid(half, vs)
        val clean = SurfaceExtractor.extractAll(grid)
        val occupied = grid.voxels.size

        // one stray observed voxel far away
        val stray = TsdfGrid.Voxel()
        stray.sdf = -vs // free-space sample; alone it creates no sign change
        stray.weight = 1f
        grid.voxels[grid.keyFromIndices(300, -260, 210)] = stray

        val withStray = SurfaceExtractor.extractAll(grid)
        assertTrue(
            "visited cells ${withStray.mesh.visitedCells} must scale with occupied " +
                "geometry (~$occupied voxels), not the outlier distance",
            withStray.mesh.visitedCells < occupied * 8 + 64,
        )
        // and the stray voxel alone produces NO geometry: byte-identical output
        assertTrue(
            clean.meshSha256() == withStray.meshSha256(),
        )
        assertTrue(clean.cloudSha256() == withStray.cloudSha256())
    }

    @Test
    fun outputIsByteDeterministicAcrossRuns() {
        val grid1 = boxGrid()
        val grid2 = boxGrid()
        val a = SurfaceExtractor.extractAll(grid1)
        val b = SurfaceExtractor.extractAll(grid2)
        assertTrue(a.meshSha256() == b.meshSha256())
        assertTrue(a.cloudSha256() == b.cloudSha256())
        // and identical blobs through the production encoder
        assertTrue(
            StmCodec.encodeStc1(a.cloudPositions, a.cloudColors)
                .contentEquals(StmCodec.encodeStc1(b.cloudPositions, b.cloudColors)),
        )
    }
}
