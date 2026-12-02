package com.sinhaankur.structura

import kotlin.math.abs
import kotlin.math.sqrt

/**
 * Surface-Nets extraction over a [TsdfGrid] + surface-only cloud packing.
 *
 * Correctness contract (each point is pinned by a JVM test):
 *
 *  1. Quads are emitted ONLY for sign-changing SHARED PRIMAL EDGES. The shipped
 *     code emitted a quad whenever four neighbouring cells happened to have
 *     vertices — which stitches interior sheets through solid regions.
 *  2. Normals/winding are OUTWARD for the engine's SDF convention
 *     (sdf = t − z: negative = free space, positive = inside the solid). The
 *     outward direction is −∇sdf. Faces are wound CCW seen from outside, so a
 *     closed surface has POSITIVE signed volume.
 *  3. Missing gradients never produce zero/NaN normals: every dual vertex
 *     falls back to the deterministic average direction of its cell's
 *     sign-crossing edges.
 */
class MeshResult(
    val positions: FloatArray,
    val normals: FloatArray,
    val colors: ByteArray,
    val indices: IntArray,
    val quadCount: Int = 0,
    val skippedCells: Int = 0,
) {
    val vertexCount get() = positions.size / 3
    val triangleCount get() = indices.size / 3

    companion object {
        val EMPTY = MeshResult(FloatArray(0), FloatArray(0), ByteArray(0), IntArray(0))
    }
}

/** A dual vertex built during pass 1: position + fallback outward normal. */
private class DualVertex(
    @JvmField var x: Float, @JvmField var y: Float, @JvmField var z: Float,
    @JvmField var nx: Float, @JvmField var ny: Float, @JvmField var nz: Float,
    @JvmField var r: Float, @JvmField var g: Float, @JvmField var b: Float,
    @JvmField val cellKey: Long,
)

object SurfaceExtractor {

    /**
     * Extract the quad mesh. Cells with any absent/zero-weight corner are
     * skipped, so unobserved space stays open — the honest scan boundary.
     */
    fun extract(grid: TsdfGrid): MeshResult {
        val vs = grid.settings.voxelSizeMeters
        if (grid.voxels.isEmpty) return MeshResult.EMPTY
        val bounds = grid.boundsIndices() ?: return MeshResult.EMPTY
        val minX = bounds[0]; val minY = bounds[1]; val minZ = bounds[2]
        val maxX = bounds[3]; val maxY = bounds[4]; val maxZ = bounds[5]

        val cellVert = HashMap<Long, Int>()
        val duals = ArrayList<DualVertex>(grid.voxels.size / 4)
        var skippedCells = 0
        val corners = arrayOfNulls<TsdfGrid.Voxel>(8)

        // ── PASS 1 — one dual vertex per sign-changing cell ──────────────────
        var xi = minX
        while (xi < maxX) {
            var yi = minY
            while (yi < maxY) {
                var zi = minZ
                while (zi < maxZ) {
                    var valid = true
                    var neg = 0
                    for (c in 0 until 8) {
                        val v = grid.voxelAt(xi + (c and 1), yi + (c shr 1 and 1), zi + (c shr 2 and 1))
                        corners[c] = v
                        if (v == null || v.weight <= 0f) { valid = false; break }
                        if (v.sdf < 0f) neg++
                    }
                    if (!valid) { skippedCells++; zi++; continue }
                    if (neg !in 1..7) { zi++; continue }

                    // Vertex = average of zero crossings along the 12 edges.
                    var px = 0f; var py = 0f; var pz = 0f; var n = 0
                    // Deterministic fallback outward normal = −(average crossing-
                    // edge direction): sdf increases INTO the solid, so the
                    // outward direction opposes the edge's sdf increase.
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
                            val ax = (xi + (a and 1)) * vs
                            val ay = (yi + (a shr 1 and 1)) * vs
                            val az = (zi + (a shr 2 and 1)) * vs
                            val bx = (xi + (b and 1)) * vs
                            val by = (yi + (b shr 1 and 1)) * vs
                            val bz = (zi + (b shr 2 and 1)) * vs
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
                        var nl = sqrt(fnx * fnx + fny * fny + fnz * fnz)
                        if (nl < 1e-9f) { fnx = 0f; fny = 1f; fnz = 0f; nl = 1f }
                        val cr = if (colN > 0) rS / colN else TsdfGrid.NEUTRAL_R
                        val cg = if (colN > 0) gS / colN else TsdfGrid.NEUTRAL_G
                        val cb = if (colN > 0) bS / colN else TsdfGrid.NEUTRAL_B
                        val key = grid.keyFromIndices(xi, yi, zi)
                        cellVert[key] = duals.size
                        duals.add(DualVertex(px / n, py / n, pz / n, fnx / nl, fny / nl, fnz / nl, cr, cg, cb, key))
                    }
                    zi++
                }
                yi++
            }
            xi++
        }

        if (duals.isEmpty()) return MeshResult.EMPTY

        // ── PASS 2 — outward normals: −∇sdf (central differences), fallback to
        // the pass-1 edge-direction average when any of the 6 samples is absent.
        val positions = FloatArray(duals.size * 3)
        val normals = FloatArray(duals.size * 3)
        val colors = ByteArray(duals.size * 4)
        for (i in duals.indices) {
            val d = duals[i]
            positions[i * 3] = d.x; positions[i * 3 + 1] = d.y; positions[i * 3 + 2] = d.z
            var nx = 0f; var ny = 0f; var nz = 0f; var got = true
            // +∇sdf sampled at the 6 face neighbours of the nearest lattice point
            val bx = Math.round(d.x / vs)
            val by = Math.round(d.y / vs)
            val bz = Math.round(d.z / vs)
            var gx = 0f; var gy = 0f; var gz = 0f
            val sPos = grid.voxelAt(bx + 1, by, bz)?.sdf
            val sNeg = grid.voxelAt(bx - 1, by, bz)?.sdf
            val sPosy = grid.voxelAt(bx, by + 1, bz)?.sdf
            val sNegy = grid.voxelAt(bx, by - 1, bz)?.sdf
            val sPosz = grid.voxelAt(bx, by, bz + 1)?.sdf
            val sNegz = grid.voxelAt(bx, by, bz - 1)?.sdf
            if (sPos == null || sNeg == null || sPosy == null || sNegy == null || sPosz == null || sNegz == null) {
                got = false
            } else {
                gx = sPos - sNeg; gy = sPosy - sNegy; gz = sPosz - sNegz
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

        // ── PASS 3 — one quad per sign-changing SHARED PRIMAL EDGE ───────────
        // Growable PRIMITIVE index array — a boxed ArrayList<Int> here cost
        // ~16 bytes per index plus the Object[] backing array, which was
        // enough to OOM low-end heaps on dense extractions.
        var idxArr = IntArray(4096)
        var idxLen = 0
        var quadCount = 0

        fun pushIndex(i: Int) {
            if (idxLen == idxArr.size) {
                val grown = IntArray(idxArr.size * 2)
                idxArr.copyInto(grown)
                idxArr = grown
            }
            idxArr[idxLen++] = i
        }

        fun v(x: Int, y: Int, z: Int): Int? = cellVert[grid.keyFromIndices(x, y, z)]

        fun emitQuad(q0: Int, q1: Int, q2: Int, q3: Int) {
            // Orient CCW-seen-from-outside: compare the geometric normal of
            // (q0,q1,q2) with the average outward normal of the quad.
            val ax = positions[q1 * 3] - positions[q0 * 3]
            val ay = positions[q1 * 3 + 1] - positions[q0 * 3 + 1]
            val az = positions[q1 * 3 + 2] - positions[q0 * 3 + 2]
            val bx = positions[q2 * 3] - positions[q0 * 3]
            val by = positions[q2 * 3 + 1] - positions[q0 * 3 + 1]
            val bz = positions[q2 * 3 + 2] - positions[q0 * 3 + 2]
            val gx = ay * bz - az * by; val gy = az * bx - ax * bz; val gz = ax * by - ay * bx
            val nx = normals[q0 * 3] + normals[q1 * 3] + normals[q2 * 3] + normals[q3 * 3]
            val ny = normals[q0 * 3 + 1] + normals[q1 * 3 + 1] + normals[q2 * 3 + 1] + normals[q3 * 3 + 1]
            val nz = normals[q0 * 3 + 2] + normals[q1 * 3 + 2] + normals[q2 * 3 + 2] + normals[q3 * 3 + 2]
            val dot = gx * nx + gy * ny + gz * nz
            if (dot < 0f) {
                pushIndex(q0); pushIndex(q2); pushIndex(q1)
                pushIndex(q0); pushIndex(q3); pushIndex(q2)
            } else {
                pushIndex(q0); pushIndex(q1); pushIndex(q2)
                pushIndex(q0); pushIndex(q2); pushIndex(q3)
            }
            quadCount++
        }

        /** The four cells sharing a primal edge must ALL have dual vertices. */
        fun quadForEdge(
            e0: TsdfGrid.Voxel?, e1: TsdfGrid.Voxel?,
            c0: Int?, c1: Int?, c2: Int?, c3: Int?,
        ): Boolean {
            if (e0 == null || e1 == null || e0.weight <= 0f || e1.weight <= 0f) return false
            if ((e0.sdf < 0f) == (e1.sdf < 0f)) return false // THE gate the old code lacked
            if (c0 == null || c1 == null || c2 == null || c3 == null) return false
            emitQuad(c0, c1, c2, c3)
            return true
        }

        xi = minX + 1
        while (xi < maxX) {
            var yi = minY + 1
            while (yi < maxY) {
                var zi = minZ + 1
                while (zi < maxZ) {
                    // X-edge at lattice corner (xi,yi,zi): (xi..xi+1, yi, zi)
                    quadForEdge(
                        grid.voxelAt(xi, yi, zi), grid.voxelAt(xi + 1, yi, zi),
                        v(xi, yi - 1, zi - 1), v(xi, yi, zi - 1), v(xi, yi, zi), v(xi, yi - 1, zi),
                    )
                    // Y-edge: (xi, yi..yi+1, zi)
                    quadForEdge(
                        grid.voxelAt(xi, yi, zi), grid.voxelAt(xi, yi + 1, zi),
                        v(xi - 1, yi, zi - 1), v(xi, yi, zi - 1), v(xi, yi, zi), v(xi - 1, yi, zi),
                    )
                    // Z-edge: (xi, yi, zi..zi+1)
                    quadForEdge(
                        grid.voxelAt(xi, yi, zi), grid.voxelAt(xi, yi, zi + 1),
                        v(xi - 1, yi - 1, zi), v(xi, yi - 1, zi), v(xi, yi, zi), v(xi - 1, yi, zi),
                    )
                    zi++
                }
                yi++
            }
            xi++
        }

        return MeshResult(positions, normals, colors, idxArr.copyOf(idxLen), quadCount, skippedCells)
    }

    /**
     * Surface-only cloud: voxel centres whose 6-neighbourhood contains a sign
     * change (both voxels observed, positive weight). This replaces packing the
     * ENTIRE TSDF band — a thick slab of hollow shell — with the actual surface.
     */
    fun packSurfaceCloud(grid: TsdfGrid): Pair<FloatArray, ByteArray> {
        val vs = grid.settings.voxelSizeMeters
        // Sorted by voxel key: pack() output is byte-identical across runs and
        // devices regardless of hash-map iteration order — the determinism the
        // replay tests pin. LongArray (8 B/voxel) — no boxed keys.
        val sorted = grid.voxels.keys.toLongArray()
        sorted.sort()

        // Two passes with EXACT primitive outputs. The shipped-first-draft
        // boxed ArrayList<Float>/ArrayList<Byte> pre-sized to the total voxel
        // count cost ~16 bytes per element plus the Object[] backing arrays —
        // a transient spike big enough to OutOfMemoryError on-device (the
        // self-test crash). Same predicate both passes ⇒ same selection.
        var count = 0
        for (key in sorted) {
            val v = grid.voxels[key] ?: continue
            if (v.weight <= 0f) continue
            val xi = grid.signed21((key ushr 42).toInt())
            val yi = grid.signed21(((key ushr 21) and 0x1FFFFF).toInt())
            val zi = grid.signed21((key and 0x1FFFFF).toInt())
            if (isSurfaceVoxel(grid, xi, yi, zi, v.sdf < 0f)) count++
        }
        val positions = FloatArray(count * 3)
        val colors = ByteArray(count * 4)
        var i = 0
        for (key in sorted) {
            val v = grid.voxels[key] ?: continue
            if (v.weight <= 0f) continue
            val xi = grid.signed21((key ushr 42).toInt())
            val yi = grid.signed21(((key ushr 21) and 0x1FFFFF).toInt())
            val zi = grid.signed21((key and 0x1FFFFF).toInt())
            if (!isSurfaceVoxel(grid, xi, yi, zi, v.sdf < 0f)) continue
            positions[i * 3] = (xi + 0.5f) * vs
            positions[i * 3 + 1] = (yi + 0.5f) * vs
            positions[i * 3 + 2] = (zi + 0.5f) * vs
            val r = if (v.hasColor) v.r else TsdfGrid.NEUTRAL_R
            val g = if (v.hasColor) v.g else TsdfGrid.NEUTRAL_G
            val b = if (v.hasColor) v.b else TsdfGrid.NEUTRAL_B
            colors[i * 4] = (r * 255f).toInt().coerceIn(0, 255).toByte()
            colors[i * 4 + 1] = (g * 255f).toInt().coerceIn(0, 255).toByte()
            colors[i * 4 + 2] = (b * 255f).toInt().coerceIn(0, 255).toByte()
            colors[i * 4 + 3] = 255.toByte()
            i++
        }
        return Pair(positions, colors)
    }

    /** A voxel is a surface voxel when a face-neighbour shows the opposite
     *  sign (both observed, positive weight). One predicate, two passes. */
    private fun isSurfaceVoxel(grid: TsdfGrid, xi: Int, yi: Int, zi: Int, negative: Boolean): Boolean {
        for (dir in NEIGHBORS6) {
            val nb = grid.voxelAt(xi + dir[0], yi + dir[1], zi + dir[2]) ?: continue
            if (nb.weight > 0f && (nb.sdf < 0f) != negative) return true
        }
        return false
    }

    /** Surface-only preview snapshot in interleaved xyzrgb — for the live inset.
     *  Two passes over primitive arrays: this runs every 30 frames during LIVE
     *  capture, so a boxed ArrayList<Float> pre-sized to the voxel count (the
     *  original draft) spiked the heap 3× per snapshot. */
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
