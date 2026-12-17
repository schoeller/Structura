package com.sinhaankur.structura

import java.security.MessageDigest
import kotlin.math.abs
import kotlin.math.sqrt

/**
 * SHA-256 hex digest — the evidence identity for mesh/cloud artifacts in
 * replay reports, evaluation bundles, and cross-process comparisons.
 */
fun sha256Hex(bytes: ByteArray): String {
    val d = MessageDigest.getInstance("SHA-256").digest(bytes)
    val sb = StringBuilder(d.size * 2)
    for (b in d) {
        val v = b.toInt() and 0xFF
        sb.append("0123456789abcdef"[v ushr 4])
        sb.append("0123456789abcdef"[v and 0xF])
    }
    return sb.toString()
}

/**
 * Surface-Nets extraction over a [TsdfGrid], plus the ONE coherent
 * reconstruction result: mesh AND surface cloud from a single pass.
 *
 * Lattice convention: a voxel key (i,j,k) owns [i·vs,(i+1)·vs) on each axis,
 * but its SDF sample is at the voxel CENTRE ((i+0.5)·vs, …). Consequently a
 * dual cell keyed by (i,j,k) spans the eight neighbouring centres from
 * ((i+0.5)·vs, …) through ((i+1.5)·vs, …), not the primal voxel corners.
 *
 * Correctness contract (each point is pinned by a JVM test):
 *
 *  1. Quads are emitted ONLY for sign-changing SHARED PRIMAL EDGES. The
 *     shipped code emitted a quad whenever four neighbouring cells happened to
 *     have vertices — which stitches interior sheets through solid regions.
 *  2. Normals are OUTWARD for the engine's SDF convention (sdf = t − z:
 *     negative = free space, positive = inside the solid): outward = −∇sdf,
 *     central differences with a deterministic crossing-edge fallback. If the
 *     local signed samples are symmetric and no direction is defined, the
 *     normal is explicitly zero rather than an arbitrary axis; otherwise
 *     normals are finite and unit-length.
 *  3. Quad winding is derived deterministically from each primal edge's AXIS
 *     and ENDPOINT SIGNS (the outward reference direction along the edge), not
 *     from an average vertex normal that may be unavailable or inconsistent.
 *  4. SPARSE: cells and edges are enumerated from OCCUPIED voxels — work and
 *     memory scale with occupied geometry, never with the bounding volume
 *     between outliers ([MeshResult.visitedCells] instruments this).
 *  5. Deterministic: candidate cells/edges are processed in sorted-key order,
 *     so output bytes are identical across runs and devices.
 */
class MeshResult(
    val positions: FloatArray,
    val normals: FloatArray,
    val colors: ByteArray,
    val indices: IntArray,
    val quadCount: Int = 0,
    val skippedCells: Int = 0,
    val visitedCells: Int = 0,
    val visitedEdges: Int = 0,
) {
    val vertexCount get() = positions.size / 3
    val triangleCount get() = indices.size / 3

    companion object {
        val EMPTY = MeshResult(FloatArray(0), FloatArray(0), ByteArray(0), IntArray(0))
    }
}

/**
 * ONE production finalization result: the mesh and its surface cloud come
 * from the same extraction — the cloud IS the mesh's vertices (interpolated
 * zero crossings with their fused colours), not a second, coarser
 * voxel-centre layer. Consumers must never receive two disagreeing
 * "surfaces" for the same scan.
 */
class FusionResult(
    val mesh: MeshResult,
    val cloudPositions: FloatArray,
    val cloudColors: ByteArray,
    /** Per cloud point: the number of observations behind it — the MEAN of
     *  its Surface Nets cell's eight corner voxels' [TsdfGrid.Voxel.samples]
     *  counts, rounded to the nearest integer, at least 1. Written as the
     *  STC1 sample-count section (flag 0x4, contract section 2). */
    val cloudSamples: IntArray,
) {
    val vertexCount get() = mesh.vertexCount
    val triangleCount get() = mesh.triangleCount
    val cloudCount get() = cloudPositions.size / 3

    fun meshSha256(): String = sha256Hex(
        StmCodec.encodeStm1(mesh.positions, mesh.normals, mesh.indices, mesh.colors))

    fun cloudSha256(): String =
        sha256Hex(StmCodec.encodeStc1(cloudPositions, cloudColors, cloudSamples))
}

/** A dual vertex built during pass 1: position + fallback outward normal +
 *  the cell's observation count (the rounded mean of its eight corners). */
private class DualVertex(
    @JvmField var x: Float, @JvmField var y: Float, @JvmField var z: Float,
    @JvmField var nx: Float, @JvmField var ny: Float, @JvmField var nz: Float,
    @JvmField var r: Float, @JvmField var g: Float, @JvmField var b: Float,
    @JvmField var samples: Int,
)

object SurfaceExtractor {

    /**
     * Extract the quad mesh. Cells with any absent/zero-weight corner are
     * skipped, so unobserved space stays open — the honest scan boundary.
     */
    fun extract(grid: TsdfGrid): MeshResult = extractAll(grid).mesh

    /**
     * The single production finalization: mesh + coherent surface cloud.
     * Sparse — iterates candidate cells and sign-changing primal edges derived
     * from OCCUPIED voxels, never the XYZ bounding volume.
     */
    fun extractAll(grid: TsdfGrid): FusionResult {
        val vs = grid.settings.voxelSizeMeters
        if (grid.voxels.isEmpty()) return FusionResult(MeshResult.EMPTY, FloatArray(0), ByteArray(0), IntArray(0))

        // ── candidate cells from OCCUPIED voxels (sparse) ────────────────────
        // Each occupied voxel is a corner of up to 8 cells; the union of those
        // cells is exactly the set that can contain a dual vertex. Sorted for
        // byte-deterministic output regardless of hash-map order.
        val voxelsSorted = grid.voxels.keys.toLongArray()
        voxelsSorted.sort()
        // Primitive-friendly candidate buffer (8 per occupied voxel), sorted
        // and deduped IN PLACE. The boxed HashSet<Long> this replaced cost
        // ≈56 B per unique cell (node + boxed key + table slot) and dominated
        // the extraction's transient heap on large grids; the primitive pass
        // is 8 B/slot with zero boxing and yields the identical sorted cell
        // sequence (same output bytes).
        val cellBuf = LongArray(voxelsSorted.size * 8)
        var cellN = 0
        for (key in voxelsSorted) {
            val xi = grid.signed21((key ushr 42).toInt())
            val yi = grid.signed21(((key ushr 21) and 0x1FFFFF).toInt())
            val zi = grid.signed21((key and 0x1FFFFF).toInt())
            for (c in 0 until 8) {
                cellBuf[cellN++] = grid.keyFromIndices(
                    xi - (c and 1), yi - (c shr 1 and 1), zi - (c shr 2 and 1))
            }
        }
        java.util.Arrays.sort(cellBuf, 0, cellN)
        var uniq = 1
        for (i in 1 until cellN) {
            if (cellBuf[i] != cellBuf[uniq - 1]) cellBuf[uniq++] = cellBuf[i]
        }
        val cells = if (uniq == cellBuf.size) cellBuf else cellBuf.copyOf(uniq)
        val visitedCells = uniq

        val cellVert = HashMap<Long, Int>()
        val duals = ArrayList<DualVertex>(1024)
        var skippedCells = 0
        val corners = arrayOfNulls<TsdfGrid.Voxel>(8)

        // ── PASS 1 — one dual vertex per sign-changing cell ──────────────────
        for (cellKey in cells) {
            val xi = grid.signed21((cellKey ushr 42).toInt())
            val yi = grid.signed21(((cellKey ushr 21) and 0x1FFFFF).toInt())
            val zi = grid.signed21((cellKey and 0x1FFFFF).toInt())
            var valid = true
            var neg = 0
            for (c in 0 until 8) {
                val v = grid.voxelAt(xi + (c and 1), yi + (c shr 1 and 1), zi + (c shr 2 and 1))
                corners[c] = v
                if (v == null || v.weight <= 0f) { valid = false; break }
                if (v.sdf < 0f) neg++
            }
            if (!valid) { skippedCells++; continue }
            if (neg !in 1..7) continue

            // Vertex = average of zero crossings along the 12 edges.
            var px = 0f; var py = 0f; var pz = 0f; var n = 0
            // Deterministic fallback outward normal = −(average crossing-edge
            // direction): sdf increases INTO the solid, so the outward
            // direction opposes the edge's sdf increase.
            var fnx = 0f; var fny = 0f; var fnz = 0f
            var rS = 0f; var gS = 0f; var bS = 0f; var colN = 0
            for (c in 0 until 8) {
                val cv = corners[c]!!
                if (cv.hasColor) { rS += cv.r; gS += cv.g; bS += cv.b; colN++ }
            }
            var e = 0
            while (e < CORNER_EDGES.size) {
                val a = CORNER_EDGES[e]; val b = CORNER_EDGES[e + 1]
                val va = corners[a]!!; val vb = corners[b]!!
                if ((va.sdf < 0f) != (vb.sdf < 0f)) {
                    val t = (va.sdf / (va.sdf - vb.sdf)).coerceIn(0f, 1f)
                    // SDF values live at voxel CENTRES. The dual cell spans
                    // centre (xi,yi,zi) through centre (xi+1,yi+1,zi+1).
                    val ax = (xi + (a and 1) + 0.5f) * vs
                    val ay = (yi + (a shr 1 and 1) + 0.5f) * vs
                    val az = (zi + (a shr 2 and 1) + 0.5f) * vs
                    val bx = (xi + (b and 1) + 0.5f) * vs
                    val by = (yi + (b shr 1 and 1) + 0.5f) * vs
                    val bz = (zi + (b shr 2 and 1) + 0.5f) * vs
                    px += ax + t * (bx - ax)
                    py += ay + t * (by - ay)
                    pz += az + t * (bz - az)
                    n++
                    // outward = away from the negative (free-space) end
                    var dx = bx - ax; var dy = by - ay; var dz = bz - az
                    if (va.sdf < 0f) { dx = -dx; dy = -dy; dz = -dz }
                    val dl = sqrt(dx * dx + dy * dy + dz * dz)
                    if (dl > 1e-9f) { fnx += dx / dl; fny += dy / dl; fnz += dz / dl }
                }
                e += 2
            }
            if (n > 0) {
                val nl = sqrt(fnx * fnx + fny * fny + fnz * fnz)
                if (nl > 1e-9f) { fnx /= nl; fny /= nl; fnz /= nl }
                else { fnx = 0f; fny = 0f; fnz = 0f } // genuinely ambiguous: no invented +Y
                val cr = if (colN > 0) rS / colN else TsdfGrid.NEUTRAL_R
                val cg = if (colN > 0) gS / colN else TsdfGrid.NEUTRAL_G
                val cb = if (colN > 0) bS / colN else TsdfGrid.NEUTRAL_B
                // The vertex's sample count: the MEAN of its cell's eight
                // corners' observation counts (voxel.samples; every corner is
                // observed here — the valid check above), rounded to the
                // nearest integer, at least 1 for a vertex that exists. NOT
                // the sum: a corner voxel belongs to up to eight cells, so a
                // sum would overstate the observations behind one vertex
                // about eightfold. The mean is the count comparable with
                // iOS's "depth samples per voxel" (one iOS point is one
                // voxel's mean) — contract section 2.
                var sSum = 0
                for (c in 0 until 8) sSum += corners[c]!!.samples
                val cellSamples = Math.round(sSum / 8f).coerceAtLeast(1)
                cellVert[cellKey] = duals.size
                duals.add(DualVertex(px / n, py / n, pz / n, fnx, fny, fnz, cr, cg, cb, cellSamples))
            }
        }

        if (duals.isEmpty()) return FusionResult(MeshResult.EMPTY, FloatArray(0), ByteArray(0), IntArray(0))

        // ── PASS 2 — outward normals: −∇sdf (central differences), fallback to
        // the pass-1 edge-direction average when any of the 6 samples is absent.
        val positions = FloatArray(duals.size * 3)
        val normals = FloatArray(duals.size * 3)
        val colors = ByteArray(duals.size * 4)
        val vertexSamples = IntArray(duals.size)
        for (i in duals.indices) vertexSamples[i] = duals[i].samples
        for (i in duals.indices) {
            val d = duals[i]
            positions[i * 3] = d.x; positions[i * 3 + 1] = d.y; positions[i * 3 + 2] = d.z
            var nx = 0f; var ny = 0f; var nz = 0f; var got = true
            // Invert the centre-sample coordinate (i+0.5)·vs, including for
            // negative positions. round(d/vs) would select a primal corner and
            // reintroduce the old half-voxel bias.
            val bx = Math.round(d.x / vs - 0.5f)
            val by = Math.round(d.y / vs - 0.5f)
            val bz = Math.round(d.z / vs - 0.5f)
            val sPos = grid.voxelAt(bx + 1, by, bz)?.sdf
            val sNeg = grid.voxelAt(bx - 1, by, bz)?.sdf
            val sPosY = grid.voxelAt(bx, by + 1, bz)?.sdf
            val sNegY = grid.voxelAt(bx, by - 1, bz)?.sdf
            val sPosZ = grid.voxelAt(bx, by, bz + 1)?.sdf
            val sNegZ = grid.voxelAt(bx, by, bz - 1)?.sdf
            if (sPos == null || sNeg == null || sPosY == null || sNegY == null || sPosZ == null || sNegZ == null) {
                got = false
            } else {
                val gx = sPos - sNeg; val gy = sPosY - sNegY; val gz = sPosZ - sNegZ
                val len = sqrt(gx * gx + gy * gy + gz * gz)
                if (len < 1e-9f) got = false
                else { nx = -gx / len; ny = -gy / len; nz = -gz / len } // OUTWARD = −∇sdf
            }
            if (!got) { nx = d.nx; ny = d.ny; nz = d.nz }
            normals[i * 3] = nx; normals[i * 3 + 1] = ny; normals[i * 3 + 2] = nz
            colors[i * 4] = (d.r * 255f).toInt().coerceIn(0, 255).toByte()
            colors[i * 4 + 1] = (d.g * 255f).toInt().coerceIn(0, 255).toByte()
            colors[i * 4 + 2] = (d.b * 255f).toInt().coerceIn(0, 255).toByte()
            colors[i * 4 + 3] = 255.toByte()
        }

        // ── PASS 3 — one quad per sign-changing SHARED PRIMAL EDGE, enumerated
        // from OCCUPIED voxels (each occupied voxel owns its 3 forward edges).
        var idxArr = IntArray(4096)
        var idxLen = 0
        var quadCount = 0
        var visitedEdges = 0
        // Area, not just cross-product length: this scales as voxelSize² and
        // remains meaningful for both millimetre and room-scale lattices.
        val minTriangleArea = vs.toDouble() * vs.toDouble() * 1e-6
        val minTriangleAreaSq = minTriangleArea * minTriangleArea

        fun pushIndex(i: Int) {
            if (idxLen == idxArr.size) {
                val grown = IntArray(idxArr.size * 2)
                idxArr.copyInto(grown)
                idxArr = grown
            }
            idxArr[idxLen++] = i
        }

        fun pushNonDegenerateTriangle(a: Int, b: Int, c: Int) {
            // Double precision avoids underflow and cancellation at small vs.
            val ux = positions[b * 3].toDouble() - positions[a * 3]
            val uy = positions[b * 3 + 1].toDouble() - positions[a * 3 + 1]
            val uz = positions[b * 3 + 2].toDouble() - positions[a * 3 + 2]
            val vx = positions[c * 3].toDouble() - positions[a * 3]
            val vy = positions[c * 3 + 1].toDouble() - positions[a * 3 + 1]
            val vz = positions[c * 3 + 2].toDouble() - positions[a * 3 + 2]
            val cx = uy * vz - uz * vy
            val cy = uz * vx - ux * vz
            val cz = ux * vy - uy * vx
            val areaSq = (cx * cx + cy * cy + cz * cz) * 0.25
            if (!areaSq.isFinite() || areaSq <= minTriangleAreaSq) return
            pushIndex(a); pushIndex(b); pushIndex(c)
        }

        fun cellVertexAt(x: Int, y: Int, z: Int): Int? = cellVert[grid.keyFromIndices(x, y, z)]

        /**
         * Emit the quad for one sign-changing primal edge. Winding is decided
         * by [refDir] — the OUTWARD direction along the edge's axis, derived
         * from the edge endpoint sdf signs (outward = decreasing sdf) — never
         * from an averaged vertex normal.
         */
        fun emitQuadForEdge(
            axis: Int, // 0 = x, 1 = y, 2 = z
            refDirPositive: Boolean,
            q0: Int, q1: Int, q2: Int, q3: Int,
        ) {
            val ax = positions[q1 * 3] - positions[q0 * 3]
            val ay = positions[q1 * 3 + 1] - positions[q0 * 3 + 1]
            val az = positions[q1 * 3 + 2] - positions[q0 * 3 + 2]
            val bx = positions[q2 * 3] - positions[q0 * 3]
            val by = positions[q2 * 3 + 1] - positions[q0 * 3 + 1]
            val bz = positions[q2 * 3 + 2] - positions[q0 * 3 + 2]
            val gx = ay * bz - az * by; val gy = az * bx - ax * bz; val gz = ax * by - ay * bx
            val ref = if (refDirPositive) 1f else -1f
            // the geometric normal must point along refDir's OWN axis: dot the
            // edge-axis component of the normal with the reference sign (the
            // shipped draft dotted the x component for every edge, which
            // flipped y/z quads essentially at random and broke the volume).
            val axisComponent = when (axis) {
                0 -> gx; 1 -> gy; else -> gz
            }
            if (axisComponent * ref < 0f) {
                pushNonDegenerateTriangle(q0, q2, q1)
                pushNonDegenerateTriangle(q0, q3, q2)
            } else {
                pushNonDegenerateTriangle(q0, q1, q2)
                pushNonDegenerateTriangle(q0, q2, q3)
            }
            quadCount++
        }

        for (key in voxelsSorted) {
            val xi = grid.signed21((key ushr 42).toInt())
            val yi = grid.signed21(((key ushr 21) and 0x1FFFFF).toInt())
            val zi = grid.signed21((key and 0x1FFFFF).toInt())
            val v0 = grid.voxelAt(xi, yi, zi) ?: continue

            // X-edge: (xi,yi,zi) → (xi+1,yi,zi); 4 cells at (xi, yi−1..yi, zi−1..zi)
            run {
                val v1 = grid.voxelAt(xi + 1, yi, zi)
                if (v1 != null && v0.weight > 0f && v1.weight > 0f &&
                    (v0.sdf < 0f) != (v1.sdf < 0f)
                ) {
                    val a = cellVertexAt(xi, yi - 1, zi - 1)
                    val b = cellVertexAt(xi, yi, zi - 1)
                    val c = cellVertexAt(xi, yi, zi)
                    val d = cellVertexAt(xi, yi - 1, zi)
                    if (a != null && b != null && c != null && d != null) {
                        visitedEdges++
                        // ring (y−1,z−1)→(y,z−1)→(y,z)→(y−1,z) is CCW around +x
                        emitQuadForEdge(axis = 0, refDirPositive = v0.sdf > v1.sdf, a, b, c, d)
                    }
                }
            }
            // Y-edge: (xi,yi,zi) → (xi,yi+1,zi); cells at (xi−1..xi, yi, zi−1..zi)
            run {
                val v1 = grid.voxelAt(xi, yi + 1, zi)
                if (v1 != null && v0.weight > 0f && v1.weight > 0f &&
                    (v0.sdf < 0f) != (v1.sdf < 0f)
                ) {
                    val a = cellVertexAt(xi - 1, yi, zi - 1)
                    val b = cellVertexAt(xi, yi, zi - 1)
                    val c = cellVertexAt(xi, yi, zi)
                    val d = cellVertexAt(xi - 1, yi, zi)
                    if (a != null && b != null && c != null && d != null) {
                        visitedEdges++
                        emitQuadForEdge(axis = 1, refDirPositive = v0.sdf > v1.sdf, a, b, c, d)
                    }
                }
            }
            // Z-edge: (xi,yi,zi) → (xi,yi,zi+1); cells at (xi−1..xi, yi−1..yi, zi)
            run {
                val v1 = grid.voxelAt(xi, yi, zi + 1)
                if (v1 != null && v0.weight > 0f && v1.weight > 0f &&
                    (v0.sdf < 0f) != (v1.sdf < 0f)
                ) {
                    val a = cellVertexAt(xi - 1, yi - 1, zi)
                    val b = cellVertexAt(xi, yi - 1, zi)
                    val c = cellVertexAt(xi, yi, zi)
                    val d = cellVertexAt(xi - 1, yi, zi)
                    if (a != null && b != null && c != null && d != null) {
                        visitedEdges++
                        emitQuadForEdge(axis = 2, refDirPositive = v0.sdf > v1.sdf, a, b, c, d)
                    }
                }
            }
        }

        // Pass 1 can create a dual vertex at an observed boundary whose four
        // neighbouring cells are incomplete. Such a vertex has no quad and must
        // not leak into either artifact. Compact in original sorted-cell order,
        // then remap every triangle index so output remains byte-deterministic.
        val remap = IntArray(duals.size) { -1 }
        for (i in 0 until idxLen) remap[idxArr[i]] = 0
        var vertexCount = 0
        for (old in remap.indices) {
            if (remap[old] == 0) remap[old] = vertexCount++
        }
        val compactPositions = FloatArray(vertexCount * 3)
        val compactNormals = FloatArray(vertexCount * 3)
        val compactColors = ByteArray(vertexCount * 4)
        val compactSamples = IntArray(vertexCount)
        for (old in remap.indices) {
            val new = remap[old]
            if (new < 0) continue
            positions.copyInto(compactPositions, new * 3, old * 3, old * 3 + 3)
            normals.copyInto(compactNormals, new * 3, old * 3, old * 3 + 3)
            colors.copyInto(compactColors, new * 4, old * 4, old * 4 + 4)
            compactSamples[new] = vertexSamples[old]
        }
        val indices = IntArray(idxLen) { remap[idxArr[it]] }
        val mesh = MeshResult(
            compactPositions, compactNormals, compactColors, indices,
            quadCount, skippedCells, visitedCells, visitedEdges)

        // ONE coherent surface: the cloud IS the compacted mesh's vertex set,
        // not a second layer and never a collection of unreferenced duals.
        return FusionResult(
            mesh, compactPositions.copyOf(), compactColors.copyOf(), compactSamples.copyOf())
    }

    /**
     * Live preview snapshot (interleaved xyzrgb) for the capture inset: a
     * LIGHTWEIGHT surface sample pass — this runs every 30 frames during live
     * capture and must never be confused with the coherent [extractAll]
     * finalization (which is the single production result). Two passes over
     * primitive arrays; no boxed collections.
     */
    fun snapshotSurface(grid: TsdfGrid, budget: Int): Pair<FloatArray, Int> {
        val vs = grid.settings.voxelSizeMeters
        // pass 1: count surface voxels (same predicate as pass 2)
        var count = 0
        for ((key, v) in grid.voxels) {
            if (v.weight <= 0f) continue
            val xi = grid.signed21((key ushr 42).toInt())
            val yi = grid.signed21(((key ushr 21) and 0x1FFFFF).toInt())
            val zi = grid.signed21((key and 0x1FFFFF).toInt())
            if (isSurfaceVoxel(grid, xi, yi, zi, v.sdf < 0f)) count++
        }
        if (count == 0) return Pair(FloatArray(0), 0)
        val stride = if (count <= budget) 1 else count / budget + 1
        val kept = count / stride + 1
        val out = FloatArray(kept * 6)
        var o = 0
        var seen = 0
        for ((key, v) in grid.voxels) {
            if (v.weight <= 0f) continue
            val xi = grid.signed21((key ushr 42).toInt())
            val yi = grid.signed21(((key ushr 21) and 0x1FFFFF).toInt())
            val zi = grid.signed21((key and 0x1FFFFF).toInt())
            if (!isSurfaceVoxel(grid, xi, yi, zi, v.sdf < 0f)) continue
            seen++
            if ((seen - 1) % stride != 0) continue
            if (o + 6 > out.size) break
            out[o] = (xi + 0.5f) * vs
            out[o + 1] = (yi + 0.5f) * vs
            out[o + 2] = (zi + 0.5f) * vs
            out[o + 3] = if (v.hasColor) v.r else TsdfGrid.NEUTRAL_R
            out[o + 4] = if (v.hasColor) v.g else TsdfGrid.NEUTRAL_G
            out[o + 5] = if (v.hasColor) v.b else TsdfGrid.NEUTRAL_B
            o += 6
        }
        return Pair(out, o / 6)
    }

    /** A voxel is a surface voxel when a face-neighbour shows the opposite
     *  sign (both observed, positive weight). One predicate, shared by the
     *  preview snapshot passes. */
    private fun isSurfaceVoxel(grid: TsdfGrid, xi: Int, yi: Int, zi: Int, negative: Boolean): Boolean {
        for (dir in NEIGHBORS6) {
            val nb = grid.voxelAt(xi + dir[0], yi + dir[1], zi + dir[2]) ?: continue
            if (nb.weight > 0f && (nb.sdf < 0f) != negative) return true
        }
        return false
    }

    // corner c of a cell: x bit0, y bit1, z bit2 of c
    private val CORNER_EDGES = intArrayOf(
        0, 1, 2, 3, 4, 5, 6, 7, // x edges
        0, 2, 1, 3, 4, 6, 5, 7, // y edges
        0, 4, 1, 5, 2, 6, 3, 7  // z edges
    )

    private val NEIGHBORS6 = arrayOf(
        intArrayOf(1, 0, 0), intArrayOf(-1, 0, 0),
        intArrayOf(0, 1, 0), intArrayOf(0, -1, 0),
        intArrayOf(0, 0, 1), intArrayOf(0, 0, -1),
    )
}
