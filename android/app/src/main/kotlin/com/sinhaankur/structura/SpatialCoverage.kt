package com.sinhaankur.structura

import kotlin.math.atan2
import kotlin.math.abs
import kotlin.math.floor
import kotlin.math.sqrt

/**
 * SpatialCoverage — one live coverage snapshot: which directions around the
 * scan have been observed, expressed as eight wall-sector scores plus a floor
 * and a ceiling score.
 *
 * IMPORTANT SEMANTICS: the scores are RELATIVE TO THE SCAN ITSELF, not an
 * absolute percentage of the room. A sector is "full" once it matches the
 * typical (median) observed sector density of THIS scan; a sparse one-wall
 * scan can therefore show full coverage of the directions it actually saw.
 * The value answers "which directions around me have I looked at", never
 * "how much of the room is captured".
 */
data class SpatialCoverage(
    /** 8 wall-sector scores in [0,1]; sector i spans bearings [45°·i, 45°·(i+1)). */
    val sectors: FloatArray,
    /** Floor-band score in [0,1] (relative, same doctrine as [sectors]). */
    val floor: Float,
    /** Ceiling-band score in [0,1] (relative, same doctrine as [sectors]). */
    val ceiling: Float,
)

/**
 * The pure, JVM-testable, ARCore-free maths behind [SpatialCoverage].
 *
 * (Named `SpatialCoverageMath` because Kotlin cannot declare an object and a
 * class with the same name in one package — the data class keeps the spec'd
 * name [SpatialCoverage].)
 *
 * Convention (matches the geotag code elsewhere in the repo): the world
 * frame's −Z is the direction the phone faced at session start, +X is to its
 * right, +Y is up. Bearing 0° = initial facing, 90° = right, 180° = behind,
 * 270° = left. Elevation e is measured from the origin's horizontal plane:
 * walls live in −30° < e ≤ +30°, the floor at e ≤ −30°, the ceiling at e > +30°.
 */
object SpatialCoverageMath {

    const val SECTOR_COUNT = 8

    /** Degrees per wall sector (360 / [SECTOR_COUNT]). */
    const val SECTOR_DEG = 45.0

    /** Elevation band edges: floor at e ≤ −30°, ceiling at e > +30°. */
    const val FLOOR_BAND_DEG = -30.0
    const val CEILING_BAND_DEG = 30.0

    /** Points closer than this (XZ radius) to the coverage origin are the
     *  camera's own position — no meaningful bearing — and are ignored. */
    const val MIN_HORIZONTAL_METERS = 0.2f

    /** Cap on surface points sampled per coverage pass (stride-sampled). */
    const val MAX_SURFACE_SAMPLES = 20_000

    /**
     * Coverage of a set of observed surface points (interleaved xyz), with the
     * origin derived from the points themselves:
     *
     *   origin = (median X, mean Y, median Z)
     *
     * MEDIAN (not centroid) is the documented choice for X: a one-sided wall
     * drags a centroid to itself, while the median stays with the bulk of the
     * structure; the height is the MEAN, which tracks where the scan's mass
     * vertically sits. A lone flat wall therefore yields an origin ON the wall
     * and meaningless bearings — real scans always have surrounding structure
     * (opposing walls, floor) that puts the origin in the middle; tests that
     * need an arbitrary vantage use [computeWithOrigin] directly.
     */
    fun compute(surfacePointsXyz: FloatArray): SpatialCoverage {
        val n = surfacePointsXyz.size / 3
        if (n == 0) return SpatialCoverage(FloatArray(SECTOR_COUNT), 0f, 0f)
        val xs = FloatArray(n)
        val zs = FloatArray(n)
        var ySum = 0.0
        for (i in 0 until n) {
            xs[i] = surfacePointsXyz[3 * i]
            zs[i] = surfacePointsXyz[3 * i + 2]
            ySum += surfacePointsXyz[3 * i + 1].toDouble()
        }
        xs.sort()
        zs.sort()
        return computeWithOrigin(
            surfacePointsXyz,
            medianOfSorted(xs),
            (ySum / n).toFloat(),
            medianOfSorted(zs),
        )
    }

    /**
     * Coverage with an explicit origin — the geometry core [compute] delegates
     * to, and the entry point tests use to pin a vantage.
     */
    fun computeWithOrigin(
        surfacePointsXyz: FloatArray,
        originX: Float,
        originY: Float,
        originZ: Float,
    ): SpatialCoverage {
        val counts = IntArray(SECTOR_COUNT)
        var floorCount = 0
        var ceilingCount = 0
        val n = surfacePointsXyz.size / 3
        for (i in 0 until n) {
            val dx = surfacePointsXyz[3 * i] - originX
            val dy = surfacePointsXyz[3 * i + 1] - originY
            val dz = surfacePointsXyz[3 * i + 2] - originZ
            val horizontal = sqrt(dx * dx + dz * dz)
            if (horizontal < MIN_HORIZONTAL_METERS) continue // the camera's own position
            val e = Math.toDegrees(atan2(dy.toDouble(), horizontal.toDouble()))
            if (e <= FLOOR_BAND_DEG) {
                floorCount++
            } else if (e > CEILING_BAND_DEG) {
                ceilingCount++
            } else {
                counts[sectorIndexForBearing(bearingDeg(dx, dz))]++
            }
        }
        return SpatialCoverage(
            sectorScores(counts),
            bandScore(floorCount, counts.sum()),
            bandScore(ceilingCount, counts.sum()),
        )
    }

    /**
     * Wall-sector scores, RELATIVE to the scan itself. A sector is "full"
     * (1.0) once its point count reaches the median count of the sectors that
     * observed anything; below that it scores count/median linearly; sectors
     * with nothing stay at 0.
     *
     * Design note (documented deviation from the "count/(3·median-of-8)"
     * one-liner): with fewer than five observed directions the all-sector
     * median is 0, which would zero EVERY score — including the one wall the
     * user did scan — and a uniformly scanned ring can never exceed 1/3 under
     * it. Taking the median over NON-EMPTY sectors keeps both cases honest
     * while preserving the intended meaning: scores compare each sector
     * against this scan's own typical observed sector, never against an
     * absolute room percentage.
     */
    private fun sectorScores(counts: IntArray): FloatArray {
        val sectors = FloatArray(SECTOR_COUNT)
        val nonEmpty = counts.filter { it > 0 }.sorted()
        if (nonEmpty.isEmpty()) return sectors
        val medianCount =
            (nonEmpty[(nonEmpty.size - 1) / 2] + nonEmpty[nonEmpty.size / 2]) / 2.0
        if (medianCount <= 0.0) return sectors
        for (i in 0 until SECTOR_COUNT) {
            sectors[i] = (counts[i] / medianCount).coerceAtMost(1.0).toFloat()
        }
        return sectors
    }

    /**
     * Floor/ceiling band score: half as many points as the wall total counts
     * as fully observed. When NO wall points exist, any observed floor/ceiling
     * point is by definition the whole observed scan, so the band scores full
     * (same relative-to-scan doctrine; the alternative — 0 — would hide the
     * one direction a floor-only scan genuinely covered).
     */
    private fun bandScore(bandCount: Int, wallCount: Int): Float {
        if (wallCount <= 0) return if (bandCount > 0) 1f else 0f
        return (bandCount / (0.5 * wallCount)).coerceAtMost(1.0).toFloat()
    }

    /** Bearing of (dx, dz) in degrees [0,360): 0 = −Z (initial facing), 90 = +X. */
    fun bearingDeg(dx: Float, dz: Float): Double {
        val deg = Math.toDegrees(atan2(dx.toDouble(), (-dz).toDouble()))
        return (deg % 360.0 + 360.0) % 360.0
    }

    /** Wall-sector index [0,7] for a bearing in [0,360). */
    fun sectorIndexForBearing(bearingDeg: Double): Int =
        floor(bearingDeg / SECTOR_DEG).toInt().coerceIn(0, SECTOR_COUNT - 1)

    /** Yaw of the camera's forward vector in the same convention as
     *  [bearingDeg] (0 = the direction the phone faced at session start). */
    fun cameraYawDeg(forwardX: Float, forwardZ: Float): Double =
        bearingDeg(forwardX, forwardZ)

    /** Index of the lowest-scoring wall sector (first one on ties) — the
     *  direction to point the user at next. All-equal input → 0. */
    fun largestGap(sectors: FloatArray): Int {
        var best = 0
        for (i in 1 until minOf(SECTOR_COUNT, sectors.size)) {
            if (sectors[i] < sectors[best]) best = i
        }
        return best
    }

    /**
     * World-space camera forward (x, y, z): the pose's rotation applied to the
     * camera's −Z axis (ARCore convention: right-handed, +Y up, −Z forward —
     * exactly what [FramePose.rotateVector] implements).
     */
    fun cameraForward(pose: FramePose): FloatArray {
        val out = FloatArray(3)
        pose.rotateVector(CAMERA_FORWARD, 0, out, 0)
        return out
    }

    private val CAMERA_FORWARD = floatArrayOf(0f, 0f, -1f)

    /**
     * Cheap live surface sample for coverage: the voxel CENTRES of observed
     * voxels whose |sdf| lies within the truncation band (trunc = 2·voxelSize,
     * the same band every observation is written into — in RAY_BAND, sdf =
     * t − z is only ever produced inside ±trunc of the measured surface, and
     * VOXEL_CENTER rejects observations beyond it). The band hugs the observed
     * surfaces, so bearings to band voxels are bearings to real surfaces; this
     * is deliberately NOT the extractor's sign-change surface test — no
     * neighbour probes, one field read per voxel — and it is strided so at
     * most [maxSamples] points come back. Never runs Surface-Nets.
     *
     * COST, stated honestly: the stride bounds the OUTPUT, not the work —
     * the voxel map is a HashMap with no random access, so every entry is
     * visited to keep the sample uniform (early exit would bias toward the
     * map's head). One pass is O(voxels); at the hard voxel cap that is tens
     * of ms on the fusion worker. The caller paces this ([ScanFusion]
     * `maybeEmitProgress` runs it every 36th integrated frame) instead of
     * pretending the iteration itself is bounded.
     */
    fun sampleBandSurfacePoints(grid: TsdfGrid, maxSamples: Int): FloatArray {
        val voxels = grid.voxels
        if (voxels.isEmpty() || maxSamples <= 0) return FloatArray(0)
        val vs = grid.settings.voxelSizeMeters
        val trunc = vs * 2f
        val total = voxels.size
        val stride = if (total <= maxSamples) 1 else total / maxSamples + 1
        val out = FloatArray((total / stride + 1) * 3)
        var o = 0
        var seen = 0
        for ((key, v) in voxels) {
            if (v.weight <= 0f) continue
            if (abs(v.sdf) > trunc) continue
            seen++
            if ((seen - 1) % stride != 0) continue
            if (o + 3 > out.size) break
            out[o] = (grid.signed21((key ushr 42).toInt()) + 0.5f) * vs
            out[o + 1] = (grid.signed21(((key ushr 21) and 0x1FFFFF).toInt()) + 0.5f) * vs
            out[o + 2] = (grid.signed21((key and 0x1FFFFF).toInt()) + 0.5f) * vs
            o += 3
        }
        return if (o == out.size) out else out.copyOf(o)
    }

    /** Median of an ALREADY-SORTED array (average of the two middle values). */
    private fun medianOfSorted(sorted: FloatArray): Float {
        val m = sorted.size / 2
        return if (sorted.size % 2 == 1) sorted[m] else (sorted[m - 1] + sorted[m]) / 2f
    }
}
