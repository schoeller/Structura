package com.sinhaankur.structura

import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.abs
import kotlin.math.floor
import kotlin.math.pow
import kotlin.math.sqrt

/**
 * Amanatides–Woo traversal over the centre-sampled voxel lattice.
 *
 * [origin] is the world-space ray origin at absolute ray parameter zero and
 * [t0]/[t1] are absolute parameters. Internally every boundary time is relative
 * to the point at [t0], so a distant wall cannot turn its truncation band into
 * a walk from the camera. A tied edge/corner crossing advances all tied axes at
 * once; zero direction components never step and never generate a crossing.
 * The cell containing [t0] is visited, while a cell entered exactly at [t1] is
 * not (the traversal has zero length in that cell).
 */
internal object VoxelDda {
    inline fun traverse(
        origin: FloatArray,
        direction: FloatArray,
        t0: Float,
        t1: Float,
        voxelSize: Float,
        visit: (Int, Int, Int) -> Unit,
    ) {
        require(origin.size == 3 && direction.size == 3)
        require(voxelSize > 0f && voxelSize.isFinite())
        require(t0.isFinite() && t1.isFinite() && t1 >= t0)
        if (t1 == t0) return

        val startX = origin[0] + t0 * direction[0]
        val startY = origin[1] + t0 * direction[1]
        val startZ = origin[2] + t0 * direction[2]
        var ix = floor(startX / voxelSize).toInt()
        var iy = floor(startY / voxelSize).toInt()
        var iz = floor(startZ / voxelSize).toInt()
        val stepX = if (direction[0] > 0f) 1 else if (direction[0] < 0f) -1 else 0
        val stepY = if (direction[1] > 0f) 1 else if (direction[1] < 0f) -1 else 0
        val stepZ = if (direction[2] > 0f) 1 else if (direction[2] < 0f) -1 else 0

        // Relative to startX/startY/startZ, hence t = 0 at absolute t0.
        var tMaxX = if (stepX == 0) Float.POSITIVE_INFINITY else
            ((ix + (if (stepX > 0) 1 else 0)) * voxelSize - startX) / direction[0]
        var tMaxY = if (stepY == 0) Float.POSITIVE_INFINITY else
            ((iy + (if (stepY > 0) 1 else 0)) * voxelSize - startY) / direction[1]
        var tMaxZ = if (stepZ == 0) Float.POSITIVE_INFINITY else
            ((iz + (if (stepZ > 0) 1 else 0)) * voxelSize - startZ) / direction[2]
        val tDeltaX = if (stepX == 0) Float.POSITIVE_INFINITY else voxelSize / abs(direction[0])
        val tDeltaY = if (stepY == 0) Float.POSITIVE_INFINITY else voxelSize / abs(direction[1])
        val tDeltaZ = if (stepZ == 0) Float.POSITIVE_INFINITY else voxelSize / abs(direction[2])
        val end = t1 - t0
        var t = 0f

        while (t < end) {
            visit(ix, iy, iz)
            val next = minOf(tMaxX, tMaxY, tMaxZ)
            if (!next.isFinite() || next >= end) break

            // Advancing just one arm at a tie would add arbitrary zero-length
            // side cells and make diagonal traversal depend on axis ordering.
            if (tMaxX == next) { ix += stepX; tMaxX += tDeltaX }
            if (tMaxY == next) { iy += stepY; tMaxY += tDeltaY }
            if (tMaxZ == next) { iz += stepZ; tMaxZ += tDeltaZ }
            t = next
        }
    }
}

/**
 * FusionCore — the PURE-Kotlin fusion engine: immutable frame packets, the
 * owned buffer pool, the TSDF grid, Surface-Nets extraction, and the
 * surface-only cloud packing.
 *
 * Nothing in this file imports Android or ARCore. The GL render thread wraps
 * ARCore types ([com.google.ar.core.Pose], [com.google.ar.core.CameraIntrinsics])
 * into the plain-value types below at acquisition time, so the engine — and
 * every correctness test for it — runs on the JVM with no device attached.
 *
 * Threading contract: a [TsdfGrid] is confined to ONE thread (the fusion
 * worker). [RawFramePacket] is deeply immutable and safe to cross threads;
 * its pooled buffers must be returned via [RawFramePacket.releaseInto] exactly
 * once after the last reader is done — the pool rejects double-returns.
 */

// ── colour mapping contract ──────────────────────────────────────────────────

/**
 * The depth-pixel → TEXTURE_NORMALIZED lookup grid handed to
 * [com.google.ar.core.Frame.transformCoordinates2d].
 *
 * Contract (verified on-device with vertically separated coloured markers):
 * Google's documented depth→CPU conversion feeds NORMALIZED DEPTH COORDINATES
 * directly — s = (u + 0.5)/w, t = (v + 0.5)/h — with NO manual vertical flip
 * (the earlier `t = 1 − v` guess double-flipped the colour lookup on some
 * devices). ARCore owns every crop/rotation/aspect step from here to the CPU
 * image. The geometric Y conversion in the fusion is INDEPENDENT of this and
 * must not be changed together with it.
 */
object DepthColorMapping {
    /** Build the w·h·2 (s, t) grid for every depth pixel, row-major. */
    fun normalizedDepthGrid(width: Int, height: Int): FloatArray {
        val grid = FloatArray(width * height * 2)
        var i = 0
        for (v in 0 until height) {
            for (u in 0 until width) {
                grid[i++] = (u + 0.5f) / width
                grid[i++] = (v + 0.5f) / height
            }
        }
        return grid
    }
}

// ── logging seam ─────────────────────────────────────────────────────────────

/**
 * Logging seam so the engine stays android-free. The Android plugin installs
 * [AndroidLogSink] at startup; tests install a capturing sink or use the
 * default no-op.
 */
object FusionLog {
    fun interface Sink {
        fun log(priority: Int, tag: String, message: String)
    }

    const val DEBUG = 3
    const val INFO = 4
    const val WARN = 5
    const val ERROR = 6

    @Volatile var sink: Sink = Sink { _, _, _ -> }

    fun d(tag: String, msg: String) = sink.log(DEBUG, tag, msg)
    fun i(tag: String, msg: String) = sink.log(INFO, tag, msg)
    fun w(tag: String, msg: String) = sink.log(WARN, tag, msg)
    fun e(tag: String, msg: String) = sink.log(ERROR, tag, msg)
}

// ── pose ─────────────────────────────────────────────────────────────────────

/**
 * Immutable rigid transform: translation + rotation quaternion, ARCore camera
 * convention (right-handed, +Y up, −Z forward). Pure float maths — identical
 * results on device and on the JVM.
 *
 * [tx,ty,tz] metres; [qx,qy,qz,qw] unit rotation (world-from-camera).
 */
class FramePose(
    val tx: Float, val ty: Float, val tz: Float,
    val qx: Float, val qy: Float, val qz: Float, val qw: Float,
) {
    /** out[off..off+2] = R·p + t */
    fun transformPoint(p: FloatArray, pOff: Int, out: FloatArray, outOff: Int) {
        val x = p[pOff]; val y = p[pOff + 1]; val z = p[pOff + 2]
        // t = 2·(q_vec × v); v' = v + qw·t + (q_vec × t)
        val tx2 = 2f * (qy * z - qz * y)
        val ty2 = 2f * (qz * x - qx * z)
        val tz2 = 2f * (qx * y - qy * x)
        out[outOff] = x + qw * tx2 + (qy * tz2 - qz * ty2) + this.tx
        out[outOff + 1] = y + qw * ty2 + (qz * tx2 - qx * tz2) + this.ty
        out[outOff + 2] = z + qw * tz2 + (qx * ty2 - qy * tx2) + this.tz
    }

    fun transformPoint(p: FloatArray): FloatArray =
        p.copyOf().also { transformPoint(p, 0, it, 0) }

    /** out[off..off+2] = R·v (no translation) */
    fun rotateVector(v: FloatArray, vOff: Int, out: FloatArray, outOff: Int) {
        val x = v[vOff]; val y = v[vOff + 1]; val z = v[vOff + 2]
        val tx2 = 2f * (qy * z - qz * y)
        val ty2 = 2f * (qz * x - qx * z)
        val tz2 = 2f * (qx * y - qy * x)
        out[outOff] = x + qw * tx2 + (qy * tz2 - qz * ty2)
        out[outOff + 1] = y + qw * ty2 + (qz * tx2 - qx * tz2)
        out[outOff + 2] = z + qw * tz2 + (qx * ty2 - qy * tx2)
    }

    /** Inverse transform (world → camera): R⁻¹·(p − t) with R⁻¹ = conjugate. */
    fun inverseTransformPoint(p: FloatArray, pOff: Int, out: FloatArray, outOff: Int) {
        val x = p[pOff] - tx; val y = p[pOff + 1] - ty; val z = p[pOff + 2] - tz
        val nx = -qx; val ny = -qy; val nz = -qz
        val tx2 = 2f * (ny * z - nz * y)
        val ty2 = 2f * (nz * x - nx * z)
        val tz2 = 2f * (nx * y - ny * x)
        out[outOff] = x + qw * tx2 + (ny * tz2 - nz * ty2)
        out[outOff + 1] = y + qw * ty2 + (nz * tx2 - nx * tz2)
        out[outOff + 2] = z + qw * tz2 + (nx * ty2 - ny * tx2)
    }

    override fun toString(): String =
        "FramePose(t=[$tx,$ty,$tz], q=[$qx,$qy,$qz,$qw])"

    companion object {
        fun fromTranslationRotation(translation: FloatArray, rotation: FloatArray): FramePose =
            FramePose(
                translation[0], translation[1], translation[2],
                rotation[0], rotation[1], rotation[2], rotation[3],
            )

        /** Yaw-only pose about the world Y axis at (ex, ey, ez), −Z facing the origin. */
        fun yawAt(ex: Float, ey: Float, ez: Float, angRad: Float): FramePose {
            val half = angRad * 0.5f
            return FramePose(ex, ey, ez, 0f, kotlin.math.sin(half), 0f, kotlin.math.cos(half))
        }
    }
}

// ── intrinsics ───────────────────────────────────────────────────────────────

/** Pinhole intrinsics in the pixel space of the image they belong to. */
class Intrinsics(
    val fx: Float,
    val fy: Float,
    val cx: Float,
    val cy: Float,
    val width: Int,
    val height: Int,
) {
    /** Scale to a different image size (same field of view, e.g. texture → depth dims). */
    fun scaledTo(width: Int, height: Int): Intrinsics {
        if (width == this.width && height == this.height) return this
        val sx = if (this.width > 0) width.toFloat() / this.width else 1f
        val sy = if (this.height > 0) height.toFloat() / this.height else 1f
        return Intrinsics(fx * sx, fy * sy, cx * sx, cy * sy, width, height)
    }

    override fun toString(): String =
        "Intrinsics(f=$fx,$fy c=$cx,$cy ${width}x$height)"
}

// ── capture settings ─────────────────────────────────────────────────────────

/** TSDF integration strategy. VOXEL_CENTER is a measured ablation, not a default. */
enum class IntegrationMode {
    /** March each pixel ray through the ±trunc band; sdf = t − z (shipped behaviour). */
    RAY_BAND,

    /** Same band traversal, but sdf is sampled at each voxel CENTRE by projecting
     *  it back into the depth map (projective TSDF) instead of reusing t − z. */
    VOXEL_CENTER,
}

/** Policy for pixels whose local depth gradient is unreliable (depth edges). */
enum class DepthEdgePolicy {
    /** Keep edge pixels, unweighted (shipped behaviour). */
    KEEP,

    /** Drop edge pixels entirely (ablation: cleaner silhouettes, less complete). */
    DROP,
}

/**
 * Confidence gating policy. HARD is the shipped behaviour and the default, so
 * every existing recording, preset and replay reproduces today's integration
 * byte-for-bit; SOFT is the measured corridor ablation.
 */
enum class ConfidenceMode {
    /**
     * Pixels whose confidence byte is below [CaptureSettings.minConfidence]
     * are REJECTED (shipped behaviour). Measured on a real corridor recording:
     * at the default cutoff of 128 the mesh holds ≈6 m² of wall.
     */
    HARD,

    /**
     * The cutoff is REPLACED by weighting: no pixel is ever rejected for
     * confidence ([CaptureSettings.minConfidence] is ignored for rejection
     * and kept in the settings JSON for provenance only). Each pixel's
     * integration weight is multiplied by
     * `max(confidenceSoftFloor, (c / 255)^confidenceSoftExponent)` where `c`
     * is the pixel's confidence byte. Measured on the same recording: no
     * cutoff at all holds ≈43 m² but noisier; the soft weight keeps the
     * coverage without letting the noisiest points dominate.
     */
    SOFT,
}

/**
 * Everything a capture session fixes up front. Immutable once created; every
 * [RawFramePacket] carries the exact instance it was captured under, so a
 * replay reproduces the integration decisions bit-for-bit.
 */
class CaptureSettings(
    val modeLabel: String = "room",           // explicit Room/Object selection
    val voxelSizeMeters: Float = 0.03f,
    val minDepthMeters: Float = 0.2f,
    val maxDepthMeters: Float = 12f,
    val maxWeight: Float = 25f,
    val hardVoxelCap: Int = 1_500_000,
    val depthStepPixels: Int = 2,             // pixel decimation along u and v
    val minConfidence: Int = 128,             // 0 disables HARD confidence gating; ignored for rejection in SOFT mode (kept in JSON for provenance)
    val incidenceEnabled: Boolean = true,
    val minIncidenceCos: Float = 0.15f,
    val edgePolicy: DepthEdgePolicy = DepthEdgePolicy.KEEP,
    /**
     * Weight of depth-DISCONTINUITY pixels (unreliable local gradient) when
     * kept under [DepthEdgePolicy.KEEP]. Discontinuities used to receive the
     * maximum weight (1.0) by default — the least trustworthy observations
     * were the most trusted. They now weigh half a normal observation.
     */
    val edgeWeight: Float = 0.5f,
    /**
     * Depth-difference threshold that classifies a pixel as a depth edge is
     * DISTANCE-SCALED: a fixed 6 cm step is a silhouette at 0.5 m and mere
     * noise at 8 m. [edgeThresholdMeters] takes
     * max([edgeThresholdMinMeters], [edgeThresholdRelative]·z), so the
     * historical behaviour is preserved at z = 3 m (0.02·3 = 6 cm).
     */
    val edgeThresholdRelative: Float = 0.02f,
    val edgeThresholdMinMeters: Float = 0.006f,
    /**
     * Weight of observations from a packet that carries NO confidence image
     * while gating is configured (minConfidence > 0). Such pixels cannot
     * prove their quality; they used to pass UNGATED at full weight — the
     * least verifiable observations were the most trusted. 0 disables the
     * missing-confidence contributions entirely; 1 restores full trust.
     */
    val missingConfidenceWeight: Float = 0.5f,
    /**
     * HARD (default) keeps today's cutoff: pixels below [minConfidence] are
     * rejected. SOFT never rejects for confidence — every pixel's weight is
     * scaled by a confidence ratio instead (see [ConfidenceMode.SOFT]).
     */
    val confidenceMode: ConfidenceMode = ConfidenceMode.HARD,
    /**
     * SOFT-mode exponent of the confidence ratio: the weight factor is
     * `(c / 255)^confidenceSoftExponent` (floored by
     * [confidenceSoftFloor]). 1.0 is linear trust; 2.0 discounts a
     * confidence-128 pixel to ≈0.25 of full trust. Must be > 0 and ≤ 4.
     */
    val confidenceSoftExponent: Float = 1.0f,
    /**
     * SOFT-mode weight floor: the confidence ratio never discounts an
     * observation below this fraction of the weight the HARD path would use,
     * so a confidence-0 pixel still counts a little. Must be in 0..1.
     */
    val confidenceSoftFloor: Float = 0.05f,
    /**
     * Distance weight for far depth (Android): pixels past
     * [distanceWeightStartMeters] weigh LINEARLY less, reaching
     * [distanceWeightFloor] at [distanceWeightEndMeters] and keeping the
     * floor beyond — far surfaces count less but are never cut off, so a
     * large room keeps its far walls (at reduced trust) where a hard cutoff
     * would delete them. Measured evidence (three Android STR1 recordings,
     * measured offline; the measurement script is kept with the project
     * records, not in the repo):
     * the dominant-plane depth residual is FLAT ≈0.8–0.9 cm at every
     * distance, while the reported confidence collapses (≈1.0 near → ≈0.4
     * at 3–4 m → ≈0.06 past 6 m, normalised) and the valid-pixel share
     * falls to ≈1% past 6 m — the curve follows that collapse plus the
     * Scan3D precedent (their claim: Android depth noisy past ≈3 m, dropped
     * past 4 m). The fusion OUTCOME of the weight is not device-validated.
     * [distanceWeightEnabled] = false (or end ≤ start) restores the old
     * behaviour exactly.
     */
    val distanceWeightEnabled: Boolean = true,
    val distanceWeightStartMeters: Float = 4f,
    val distanceWeightEndMeters: Float = 6f,
    val distanceWeightFloor: Float = 0.25f,
    /**
     * Skip a frame whose depth image timestamp is far from its camera pose
     * timestamp: pairing the CURRENT pose with an OLD depth image smears the
     * geometry along the camera path. The gap limit is 2× the measured
     * fresh-depth interval (see [FusionCounters.depthIntervalMsAvg]); until
     * an interval is measured the gate stays open. Applies to live capture
     * (renderer) and replay (packet frame/depth timestamps).
     */
    val rejectStalePoseDepthPairs: Boolean = true,
    val integrationMode: IntegrationMode = IntegrationMode.RAY_BAND,
    /**
     * LIVE VECTORIZE (Phase 2/3): how many INTEGRATED frames pass between two
     * live snapshots (the inset preview AND, flag ON, the live-fit event).
     * Recorded in the STR1 settings block since version 3 so a replay emits
     * the same snapshot sequence live produced; recordings older than that
     * read as [DEFAULT_LIVE_SNAPSHOT_FRAMES].
     */
    val liveSnapshotFrames: Int = DEFAULT_LIVE_SNAPSHOT_FRAMES,
) {
    init {
        require(voxelSizeMeters > 0f) { "voxelSizeMeters must be positive" }
        require(minDepthMeters >= 0f && maxDepthMeters > minDepthMeters) {
            "depth range invalid: [$minDepthMeters, $maxDepthMeters]"
        }
        require(maxWeight >= 1f) { "maxWeight must be >= 1" }
        require(depthStepPixels >= 1) { "depthStepPixels must be >= 1" }
        require(minConfidence in 0..255) { "minConfidence out of range" }
        require(minIncidenceCos in 0f..1f) { "minIncidenceCos out of range" }
        require(edgeWeight in 1e-3f..1f) { "edgeWeight must be in (0, 1]" }
        require(edgeThresholdRelative >= 0f) { "edgeThresholdRelative must be >= 0" }
        require(edgeThresholdMinMeters >= 0f) { "edgeThresholdMinMeters must be >= 0" }
        require(missingConfidenceWeight in 0f..1f) { "missingConfidenceWeight out of range" }
        require(confidenceSoftExponent > 0f && confidenceSoftExponent <= 4f) {
            "confidenceSoftExponent must be in (0, 4]"
        }
        require(confidenceSoftFloor in 0f..1f) { "confidenceSoftFloor out of range" }
        require(distanceWeightStartMeters > 0f) {
            "distanceWeightStartMeters must be positive"
        }
        require(distanceWeightEndMeters >= distanceWeightStartMeters) {
            "distanceWeightEndMeters must be >= distanceWeightStartMeters"
        }
        require(distanceWeightFloor in 0f..1f) { "distanceWeightFloor out of range" }
        require(liveSnapshotFrames >= 1) { "liveSnapshotFrames must be >= 1" }
    }

    /** Distance-scaled depth-edge threshold at depth [z] (metres). */
    fun edgeThresholdMeters(z: Float): Float =
        maxOf(edgeThresholdMinMeters, edgeThresholdRelative * z)

    /**
     * Distance weight factor at depth [z] (metres): 1 at or inside
     * [distanceWeightStartMeters], linear down to [distanceWeightFloor] at
     * [distanceWeightEndMeters], flat floor beyond. Exactly 1 everywhere
     * when the feature is off or the band is degenerate (end ≤ start), so
     * callers may multiply unconditionally.
     */
    fun distanceWeightScale(z: Float): Float {
        if (!distanceWeightEnabled ||
            distanceWeightEndMeters <= distanceWeightStartMeters) return 1f
        if (z <= distanceWeightStartMeters) return 1f
        if (z >= distanceWeightEndMeters) return distanceWeightFloor
        val t = (z - distanceWeightStartMeters) /
            (distanceWeightEndMeters - distanceWeightStartMeters)
        return 1f + (distanceWeightFloor - 1f) * t
    }

    companion object {
        /**
         * LIVE VECTORIZE snapshot cadence — the pre-existing inset snapshot
         * rate (every 30th INTEGRATED frame, ≈1 s at 30 fused fps), named by
         * the Phase 2 channel contract and shared by live capture ([ScanFusion]),
         * the STR1 recording settings and the replay. Unvalidated until
         * device-tested.
         */
        const val DEFAULT_LIVE_SNAPSHOT_FRAMES = 30

        /**
         * The canonical mode-string → settings mapping — the single source of
         * truth behind the plugin's `start` handling (which currently builds
         * room/object inline; `outdoor` MUST route through here to be applied).
         *
         * Per-mode choices, and WHY:
         * - room: the shipped defaults themselves (30 mm voxels, 0.2–12 m).
         *   Values here are byte-identical to the legacy inline mapping.
         * - object: close range (5 mm voxels, 0.15–2.5 m, every depth
         *   pixel) — fine detail wins; see the measured evidence at
         *   [depthStepPixels] above.
         * - outdoor: large outdoor structures (roads, buildings, bridges,
         *   pits, sheet-pile walls).
         *   * voxel 50 mm — the coarsest setting: big surfaces, distant
         *     views; also, the TSDF truncation band is derived as
         *     2 × voxel (±100 mm here), which tolerates the noisier,
         *     sparser depth that ARCore depth-from-motion returns at range
         *     without any further tuning.
         *   * minDepth 0.5 m — cuts near-ground clutter when standing in
         *     front of a façade or pit edge, where the phone is metres from
         *     the structure, not centimetres.
         *   * maxDepth 12 m — DELIBERATELY the same maximum room uses, NOT
         *     larger. ARCore depth-from-motion has a limited honest range
         *     and no absolute scale; inventing a longer reach would promise
         *     precision the hardware cannot deliver. Outdoor scans are
         *     approximate by nature; the UI says so.
         *   * everything else (maxWeight, voxel cap, depth step, confidence
         *     gate, incidence gate, edge policy, integration mode) stays at
         *     the shared defaults — exactly how room and object differ from
         *     each other today, so outdoor changes only resolution/range.
         *
         * Unknown modes throw: an unrecognised string is an integration bug,
         * never something to silently scan with room defaults.
         */
        fun forMode(mode: String): CaptureSettings = when (mode) {
            // Room: confidence cutoff 64 (was 128). On a real corridor
            // recording the higher cutoff discarded most of the depth measured
            // on plain white walls; 64 doubled the wall surface with a modest
            // increase in roughness. One recording: unvalidated beyond it.
            "room" -> CaptureSettings(modeLabel = "room", minConfidence = 64)
            "object" -> CaptureSettings(
                modeLabel = "object",
                voxelSizeMeters = 0.005f,
                minDepthMeters = 0.15f,
                maxDepthMeters = 2.5f,
                // Full pixel density (precision review E): at Object range the
                // subject fills the frame, and decimation starves Surface
                // Nets — measured on the synthetic fixture at 5 mm voxels,
                // step 2 leaves ≈49% of the mesh boundary open and volume at
                // ≈31% of truth; step 1 closes it to ≈6% open / ≈90% volume
                // and improves the fusion RMS (2.0 → 1.48 mm) for ≈3×
                // integration cost (≈1.4 → ≈4 ms/frame on the JVM for 7
                // frames — far under the frame budget at Object range).
                depthStepPixels = 1,
            )
            "outdoor" -> CaptureSettings(
                modeLabel = "outdoor",
                voxelSizeMeters = 0.05f,
                minDepthMeters = 0.5f,
                maxDepthMeters = 12f,
            )
            else -> throw IllegalArgumentException("Unknown capture mode: $mode")
        }
    }

    fun toJson(): String {
        val b = StringBuilder("{")
        b.append("\"mode\":\"$modeLabel\"")
        b.append(",\"voxelMeters\":$voxelSizeMeters")
        b.append(",\"minDepthMeters\":$minDepthMeters")
        b.append(",\"maxDepthMeters\":$maxDepthMeters")
        b.append(",\"maxWeight\":$maxWeight")
        b.append(",\"voxelCap\":$hardVoxelCap")
        b.append(",\"depthStepPixels\":$depthStepPixels")
        b.append(",\"minConfidence\":$minConfidence")
        b.append(",\"incidenceEnabled\":$incidenceEnabled")
        b.append(",\"minIncidenceCos\":$minIncidenceCos")
        b.append(",\"edgePolicy\":\"$edgePolicy\"")
        b.append(",\"edgeWeight\":$edgeWeight")
        b.append(",\"edgeThresholdRelative\":$edgeThresholdRelative")
        b.append(",\"edgeThresholdMinMeters\":$edgeThresholdMinMeters")
        b.append(",\"missingConfidenceWeight\":$missingConfidenceWeight")
        b.append(",\"confidenceMode\":\"$confidenceMode\"")
        b.append(",\"confidenceSoftExponent\":$confidenceSoftExponent")
        b.append(",\"confidenceSoftFloor\":$confidenceSoftFloor")
        b.append(",\"distanceWeightEnabled\":$distanceWeightEnabled")
        b.append(",\"distanceWeightStartMeters\":$distanceWeightStartMeters")
        b.append(",\"distanceWeightEndMeters\":$distanceWeightEndMeters")
        b.append(",\"distanceWeightFloor\":$distanceWeightFloor")
        b.append(",\"rejectStalePoseDepthPairs\":$rejectStalePoseDepthPairs")
        b.append(",\"integrationMode\":\"$integrationMode\"")
        b.append(",\"liveSnapshotFrames\":$liveSnapshotFrames")
        b.append("}")
        return b.toString()
    }
}

// ── owned buffer pool ────────────────────────────────────────────────────────

/**
 * One pooled direct [ByteBuffer]. [inUse] flips false→true on acquire and
 * true→false on release; a buffer can never be owned by two packets at once.
 */
class PooledBuffer internal constructor(
    val capacityBytes: Int,
    val buffer: ByteBuffer,
    /** False for buffers allocated outside the pool (tests, replay) — the pool
     *  accepts their single release but never re-lists them. */
    val ownedByPool: Boolean = false,
) {
    private val inUse = AtomicBoolean(false)

    /** @return true exactly once per acquire/release cycle. */
    fun release(): Boolean = inUse.compareAndSet(true, false)

    internal fun markAcquired(): Boolean = inUse.compareAndSet(false, true)

    /** CRC32 of the used prefix — the content-hash used by immutability tests. */
    fun contentHash(limit: Int): Long {
        val view = buffer.duplicate().order(ByteOrder.LITTLE_ENDIAN)
        view.position(0)
        view.limit(limit.coerceAtMost(buffer.capacity()))
        var crc = 0L
        while (view.hasRemaining()) crc = crc32Byte(crc, view.get().toInt() and 0xFF)
        return crc
    }

    companion object {
        fun allocate(capacityBytes: Int): PooledBuffer =
            PooledBuffer(
                capacityBytes,
                ByteBuffer.allocateDirect(capacityBytes).order(ByteOrder.nativeOrder()),
                ownedByPool = false,
            ).apply {
                // Buffers allocated outside the pool start ACQUIRED by their
                // creator — a later single release() must succeed (and be the
                // only one).
                markAcquired()
            }

        internal fun pooled(capacityBytes: Int): PooledBuffer =
            PooledBuffer(
                capacityBytes,
                ByteBuffer.allocateDirect(capacityBytes).order(ByteOrder.nativeOrder()),
                ownedByPool = true,
            )
    }
}

/** CRC-32 (IEEE) helpers live in Recording.kt (shared by writer/reader/tests). */

/**
 * Fixed-size pool of direct byte buffers owned by the capture pipeline.
 *
 * Protocol: the GL thread ACQUIRES before copying ARCore image data; when the
 * pool is exhausted it DROPS the frame before copying (never blocks, never
 * recycles a buffer still in flight). The fusion worker RELEASES each buffer
 * exactly once after the packet's last reader (recording + integration) is
 * done. [PooledBuffer.release] is atomic — a double-return is rejected, so a
 * protocol bug can never alias two packets onto one buffer.
 */
class FrameBufferPool(
    private val maxBuffers: Int,
    /** Additional TOTAL-BYTES bound: acquires beyond this drop, so a single
     *  oversized frame size can never balloon the pool's footprint. */
    private val maxTotalBytes: Long = DEFAULT_MAX_TOTAL_BYTES,
) {
    private val lock = Any()
    private val free = ArrayList<PooledBuffer>()
    private var allocated = 0
    private var allocatedBytes = 0L

    init {
        require(maxBuffers >= 1) { "maxBuffers must be >= 1" }
        require(maxTotalBytes >= 1) { "maxTotalBytes must be >= 1" }
    }

    /** Buffers currently checked out (diagnostics). */
    val inFlight: Int
        get() = synchronized(lock) { allocated - free.size }

    val totalAllocated: Int
        get() = synchronized(lock) { allocated }

    val totalAllocatedBytes: Long
        get() = synchronized(lock) { allocatedBytes }

    /**
     * Take a buffer with at least [capacityBytes]; null when every allocated
     * buffer is in flight and the cap (count OR total bytes) is reached — the
     * caller drops the frame BEFORE copying anything.
     */
    fun acquire(capacityBytes: Int): PooledBuffer? {
        synchronized(lock) {
            var best = -1
            var bestCap = Int.MAX_VALUE
            for (i in free.indices) {
                val b = free[i]
                if (b.capacityBytes >= capacityBytes && b.capacityBytes < bestCap) {
                    best = i; bestCap = b.capacityBytes
                }
            }
            val b: PooledBuffer = if (best >= 0) {
                free.removeAt(best)
            } else {
                if (allocated >= maxBuffers ||
                    allocatedBytes + capacityBytes.toLong() > maxTotalBytes) {
                    return null
                }
                allocated++
                allocatedBytes += capacityBytes.toLong()
                PooledBuffer.pooled(capacityBytes)
            }
            b.markAcquired()
            b.buffer.clear()
            b.buffer.limit(b.capacityBytes)
            return b
        }
    }

    /** Return a buffer. Idempotent per acquire; unknown/double returns are false.
     *  Buffers the pool never allocated are accepted (single-release enforced)
     *  but not re-listed — they never come back from [acquire]. */
    fun release(b: PooledBuffer): Boolean {
        val wasInUse = b.release()
        if (wasInUse && b.ownedByPool) {
            synchronized(lock) { free.add(b) }
        }
        return wasInUse
    }

    companion object {
        /** Depth (2 B/px) + confidence + YUV for a few 1080p frames in flight:
         *  the byte ceiling that bounds the pool when frame sizes grow. */
        const val DEFAULT_MAX_TOTAL_BYTES = 48L * 1024 * 1024
    }
}

// ── immutable frame packet ───────────────────────────────────────────────────

/** ARCore tracking-state mirror (stable ints for the recording format). */
object TrackingStates {
    const val TRACKING = 0
    const val PAUSED = 1
    const val STOPPED = 2
    fun name(state: Int): String = when (state) {
        TRACKING -> "TRACKING"; PAUSED -> "PAUSED"; else -> "STOPPED"
    }
}

/** Copied YUV_420_888 CPU camera image (colour source), all planes owned. */
class CameraYuvPlanes(
    val y: PooledBuffer,
    val u: PooledBuffer,
    val v: PooledBuffer,
    val width: Int,
    val height: Int,
    val yRowStride: Int,
    val uRowStride: Int,
    val vRowStride: Int,
    val yPixelStride: Int,
    val uPixelStride: Int,
    val vPixelStride: Int,
) {
    /** Accessible bytes through the last sample, excluding unmapped padding. */
    val yUsedBytes: Int get() = yRowStride * (height - 1) + yPixelStride * (width - 1) + 1
    val uUsedBytes: Int get() = uRowStride * (height / 2 - 1) + uPixelStride * (width / 2 - 1) + 1
    val vUsedBytes: Int get() = vRowStride * (height / 2 - 1) + vPixelStride * (width / 2 - 1) + 1
}

/**
 * Plain per-frame light estimate — the payload of the STR1 v6 light section
 * (contract 4a). Deliberately carries NO ARCore type: the recorder and the
 * JVM tests must be able to write every section, so the live renderer hands
 * the recorder plain values copied out of `frame.lightEstimate` and
 * `frame.imageMetadata`.
 *
 * [lightMode]: 0 none; 1 ambient intensity + colour temperature (iOS);
 * 2 pixel intensity + RGB correction (ARCore `AMBIENT_INTENSITY`);
 * 3 environmental HDR (ARCore).
 */
class FrameLightSample(
    val lightMode: Int,
    /** ARCore `getPixelIntensity` (gamma space, 0..1); 0 when absent. */
    val ambientIntensity: Float,
    /** Kelvin; 0 when absent (ARCore has no colour temperature). */
    val colorTemperature: Float,
    /** Colour correction converted to LINEAR RGB (see [rgbCorrectionFromGamma]). */
    val rgbCorrection: FloatArray,
    /** Exposure duration, nanoseconds; 0 when absent. */
    val exposureNanos: Long,
    /** iOS `exposureOffset`; 0 on Android (absent). */
    val exposureOffset: Float,
    /** ARCore `SENSOR_SENSITIVITY`; 0 when absent. */
    val sensitivityIso: Int,
    /** ARCore `CONTROL_AWB_MODE`; -1 when absent. */
    val awbMode: Int,
    /** ARCore `SENSOR_NEUTRAL_COLOR_POINT` r and g; 0, 0 when absent. */
    val neutralColorPoint: FloatArray,
) {
    init {
        require(rgbCorrection.size == 3) { "rgbCorrection must hold 3 floats" }
        require(neutralColorPoint.size == 2) { "neutralColorPoint must hold r and g" }
    }
}

/**
 * ARCore colour correction → the STR1 v6 `rgbCorrection` field (linear RGB).
 *
 * ARCore `LightEstimate.getColorCorrection(out, 0)` reports THREE GAMMA-space
 * RGB scale factors (red, green — always 1.0, the reference baseline — blue)
 * plus the pixel intensity in a FOUR-component array; it is NOT an XYZ
 * tristimulus and must never be multiplied with a colour matrix. The ARCore
 * reference (`com.google.ar.core.LightEstimate`) says: "Color correction
 * values are reported in gamma color space. ... If rendering in linear
 * space, first convert the values to linear space by rising to the power
 * 2.2." So: each factor to the power 2.2, clamped at 0 (a negative, NaN or
 * infinite factor becomes 0) — no matrix (CONTRACT.md erratum E-1).
 */
fun rgbCorrectionFromGamma(r: Float, g: Float, b: Float): FloatArray =
    floatArrayOf(gammaToLinear(r), gammaToLinear(g), gammaToLinear(b))

private fun gammaToLinear(factor: Float): Float =
    if (!factor.isFinite() || factor <= 0f) 0f
    else factor.toDouble().pow(2.2).toFloat()

/**
 * Plain per-frame pose correction — the payload of the STR1 v6
 * pose-correction section (contract 4a): the pose the fusion actually used
 * when the frame's own pose was corrected, plus the floor estimate behind the
 * correction. Android writes NO correction in this round (contract section 7:
 * no floor estimate per frame yet) — the live writer always emits
 * `hasPoseFix = 0`; the reader reads the section and the replay uses it.
 */
class PoseFixSample(
    /** tx, ty, tz, qx, qy, qz, qw: the pose the fusion used. */
    val correctedPose: FramePose,
    /** Unit normal of the floor estimate, world frame. */
    val floorNormal: FloatArray,
    /** Signed distance of the plane from the world origin along [floorNormal], metres. */
    val floorOffset: Float,
    /** 1 the frame's own depth; 2 the platform's horizontal plane; 0 carried over. */
    val source: Int,
    /** Inliers of the fit; 0 when carried over. */
    val inliers: Int,
) {
    init {
        require(floorNormal.size == 3) { "floorNormal must hold 3 floats" }
    }
}

/**
 * One accepted capture frame — DEEPLY IMMUTABLE and session-scoped.
 *
 * Every field is copied at acquisition time from ARCore objects that would
 * otherwise be recycled by the next `session.update()`. Pooled buffers stay
 * valid until [releaseInto] is called, so the worker (and the optional
 * recording writer) can lag arbitrarily far behind the GL thread without ever
 * observing mutated data.
 */
class RawFramePacket(
    val packetId: Long,
    val frameTimestampNanos: Long,   // ARCore Frame.timestamp (camera image)
    val depthTimestampNanos: Long,   // depth image stream timestamp
    val cameraTimestampNanos: Long,  // CPU YUV image timestamp; 0 when absent
    val trackingState: Int,
    val pose: FramePose,
    /** Intrinsics matching the depth image's field of view (texture intrinsics). */
    val depthIntrinsics: Intrinsics,
    /** CPU camera image intrinsics (diagnostics + replay audit). Null when absent. */
    val cpuIntrinsics: Intrinsics?,
    val depth: PooledBuffer,
    val depthWidth: Int,
    val depthHeight: Int,
    val depthRowStride: Int,
    val confidence: PooledBuffer?,
    val confidenceRowStride: Int,
    val cameraYuv: CameraYuvPlanes?,
    /**
     * Per-depth-pixel colour lookup: for depth pixel (u,v), the CPU camera
     * image pixel at uv[2·(v·w+u)], uv[2·(v·w+u)+1]. Built on the GL thread via
     * Frame.transformCoordinates2d(TEXTURE_NORMALIZED → IMAGE_PIXELS), so crop,
     * rotation and aspect differences between the texture and CPU images are
     * handled by ARCore. Null when the transform was unavailable (no colour).
     */
    val depthToCameraPixels: FloatArray?,
    val settings: CaptureSettings,
    // ── STR1 v6 section payloads (contract 4a); absent on live packets unless
    // noted. Kept apart from the legacy fields so every existing constructor
    // call site compiles unchanged.
    /** Light estimate of the frame; null = the frame has none. */
    val light: FrameLightSample? = null,
    /** Pose correction of the frame; null in every live packet this round. */
    val poseFix: PoseFixSample? = null,
    /** FULL depth image (u16 mm, 0 invalid) — recorded only under `recordFullDepth`. */
    val fullDepth: PooledBuffer? = null,
    val fullDepthWidth: Int = 0,
    val fullDepthHeight: Int = 0,
    val fullDepthRowStride: Int = 0,
    val fullDepthUsedBytes: Int = 0,
    val fullDepthIntrinsics: Intrinsics? = null,
) {
    init {
        require(depthRowStride >= depthWidth * 2) { "depth rowStride narrower than width" }
        require(depthToCameraPixels == null || depthToCameraPixels.size == depthWidth * depthHeight * 2) {
            "depthToCameraPixels must hold w·h·2 floats"
        }
        // Validate every copied length/stride BEFORE the packet can enter the
        // pipeline: a mis-measured copy would otherwise read out of bounds in
        // the worker (or silently fuse padding).
        val depthNeeded = depthRowStride * (depthHeight - 1) + 2 * depthWidth
        require(depthNeeded <= depth.capacityBytes) {
            "depth buffer too small: need $depthNeeded, have ${depth.capacityBytes}"
        }
        confidence?.let {
            val needed = confidenceUsedBytes
            require(confidenceRowStride >= depthWidth) {
                "confidence rowStride narrower than width"
            }
            require(needed <= it.capacityBytes) {
                "confidence buffer too small: need $needed, have ${it.capacityBytes}"
            }
        }
        cameraYuv?.let { yuv ->
            val h2 = yuv.height / 2
            // Match Image.Plane's contract: data is guaranteed only through
            // the final sample, not through trailing padding after that row.
            val yNeeded = yuv.yRowStride * (yuv.height - 1) +
                yuv.yPixelStride * (yuv.width - 1) + 1
            val uNeeded = yuv.uRowStride * (h2 - 1) +
                yuv.uPixelStride * (yuv.width / 2 - 1) + 1
            val vNeeded = yuv.vRowStride * (h2 - 1) +
                yuv.vPixelStride * (yuv.width / 2 - 1) + 1
            require(yNeeded <= yuv.y.capacityBytes) {
                "Y plane too small: need $yNeeded, have ${yuv.y.capacityBytes}"
            }
            require(uNeeded <= yuv.u.capacityBytes) {
                "U plane too small: need $uNeeded, have ${yuv.u.capacityBytes}"
            }
            require(vNeeded <= yuv.v.capacityBytes) {
                "V plane too small: need $vNeeded, have ${yuv.v.capacityBytes}"
            }
        }
        fullDepth?.let {
            require(fullDepthRowStride >= fullDepthWidth * 2) {
                "fullDepth rowStride narrower than width"
            }
            require(fullDepthUsedBytes in 1..it.capacityBytes) {
                "fullDepth buffer too small: used ${fullDepthUsedBytes}, have ${it.capacityBytes}"
            }
        }
    }

    /** Bytes actually holding valid DEPTH16 data (last row may be unpadded). */
    val depthUsedBytes: Int
        get() = depthRowStride * (depthHeight - 1) + 2 * depthWidth

    /** Confidence is one byte/pixel; no trailing padding is required after the
     * final pixel. This is also the logical byte count for recording/hashing. */
    val confidenceUsedBytes: Int
        get() = if (confidence == null) 0 else
            confidenceRowStride * (depthHeight - 1) + depthWidth

    /**
     * Return ALL owned buffers to the pool. ATOMIC and once-only AT THE
     * PACKET level: the first call releases the buffers; any later call —
     * even after those buffers were reacquired and reassigned to a NEW packet
     * by the pool — is rejected without touching them, so a stale release can
     * never alias a live packet's memory.
     */
    fun releaseInto(pool: FrameBufferPool): Boolean {
        if (!releasedOnce.compareAndSet(false, true)) return false
        released = true
        var ok = pool.release(depth)
        confidence?.let { ok = pool.release(it) && ok }
        cameraYuv?.let {
            ok = pool.release(it.y) && ok
            ok = pool.release(it.u) && ok
            ok = pool.release(it.v) && ok
        }
        fullDepth?.let { ok = pool.release(it) && ok }
        return ok
    }

    /** Set once the packet's buffers go back to the pool — content may change after this. */
    @Volatile var released: Boolean = false
        private set
    private val releasedOnce = AtomicBoolean(false)

    /**
     * A copy of this packet with the pose substituted — the replay's
     * pose-correction path (contract section 6): every buffer reference is
     * SHARED (release either copy, never both), only the pose differs.
     */
    fun withPose(pose: FramePose): RawFramePacket = RawFramePacket(
        packetId = packetId,
        frameTimestampNanos = frameTimestampNanos,
        depthTimestampNanos = depthTimestampNanos,
        cameraTimestampNanos = cameraTimestampNanos,
        trackingState = trackingState,
        pose = pose,
        depthIntrinsics = depthIntrinsics,
        cpuIntrinsics = cpuIntrinsics,
        depth = depth,
        depthWidth = depthWidth,
        depthHeight = depthHeight,
        depthRowStride = depthRowStride,
        confidence = confidence,
        confidenceRowStride = confidenceRowStride,
        cameraYuv = cameraYuv,
        depthToCameraPixels = depthToCameraPixels,
        settings = settings,
        light = light,
        poseFix = poseFix,
        fullDepth = fullDepth,
        fullDepthWidth = fullDepthWidth,
        fullDepthHeight = fullDepthHeight,
        fullDepthRowStride = fullDepthRowStride,
        fullDepthUsedBytes = fullDepthUsedBytes,
        fullDepthIntrinsics = fullDepthIntrinsics,
    )

    /** Nanosecond submit timestamp, written by the GL thread before enqueue. */
    @Volatile var enqueuedAtNanos: Long = 0L

    /** Session generation this packet belongs to (set by [ScanFusion.submit]);
     *  stale-generation work can never affect a later scan. */
    @Volatile var generation: Int = 0

    /** CRC32 over every copied payload — the immutability contract of a packet. */
    fun contentHash(): Long {
        var crc = depth.contentHash(depthUsedBytes)
        confidence?.let { crc = crc32Byte(crc, 0x5A) }
        confidence?.let { crc = crc.mix(it.contentHash(confidenceUsedBytes)) }
        cameraYuv?.let {
            crc = crc32Byte(crc, 0xC3)
            crc = crc.mix(it.y.contentHash(it.yUsedBytes))
            crc = crc.mix(it.u.contentHash(it.uUsedBytes))
            crc = crc.mix(it.v.contentHash(it.vUsedBytes))
        }
        depthToCameraPixels?.let {
            crc = crc32Byte(crc, 0x77)
            for (value in it) {
                // Feed every float through CRC32 instead of the lossy diagnostic
                // mix(): a long UV array must not shift earlier plane hashes out.
                var bits = java.lang.Float.floatToIntBits(value)
                repeat(4) {
                    crc = crc32Byte(crc, bits and 0xFF)
                    bits = bits ushr 8
                }
            }
        }
        fullDepth?.let {
            crc = crc32Byte(crc, 0x2D)
            crc = crc.mix(it.contentHash(fullDepthUsedBytes))
        }
        return crc
    }

    private fun Long.mix(v: Long): Long = (this ushr 1) xor (v * -0x61c8864680b583ebL)
}

// ── counters + per-frame statistics (milestone 8) ────────────────────────────

/**
 * Acquisition/fusion counters and statistics. Written from several threads
 * (GL thread counts acquisition drops, the worker counts integration outcomes);
 * every field is an atomic long so reads are always consistent per field.
 */
class FusionCounters {
    val acquired = AtomicLong()        // raw-depth images obtained from ARCore
    val fresh = AtomicLong()           // …whose depth timestamp was genuinely new
    val staleSkipped = AtomicLong()    // reprojections of the previous depth image
    val submitted = AtomicLong()       // packets accepted by the fusion queue
    val droppedQueueFull = AtomicLong()// dropped: worker backlog
    val droppedNoBuffer = AtomicLong() // dropped: pool exhausted (dropped BEFORE copying)
    val integrated = AtomicLong()      // packets fused without error
    val failedFrames = AtomicLong()    // packets that threw during integration

    /** Frames skipped because the depth image timestamp is far from the
     *  camera pose timestamp (older than 2× the measured fresh-depth
     *  interval) while [CaptureSettings.rejectStalePoseDepthPairs] is on. */
    val stalePairSkipped = AtomicLong()

    /** Distinct ARCore point-cloud feature ids tracked at least once this
     *  session (the rawFeaturePoints parity counter): the GL renderer's
     *  [FeaturePointCloud] accumulator reports every NEWLY tracked id and the
     *  renderer adds it here. Shipped in the diagnostics JSON counters. */
    val featurePointsTracked = AtomicLong()

    val queueLatencyAvgMs = AtomicLong(0) // submit → process start, EMA ×100
    val queueLatencyMaxMs = AtomicLong(0)

    // ── capture-throughput timings (EMA ×100 ms; 0 = not yet sampled) ───────
    val acquireMsAvg = AtomicLong(0)    // GL: acquire depth + confidence + CPU image
    val copyMsAvg = AtomicLong(0)       // GL: copy every plane into pool buffers
    val recordMsAvg = AtomicLong(0)     // worker: append one packet to the recording
    /** GL: interval between genuinely fresh depth timestamps — the real depth
     *  update rate, independent of the render rate. */
    val depthIntervalMsAvg = AtomicLong(0)
    val depthIntervalMsMax = AtomicLong(0)

    /** Exponential moving average (α = 0.2) of a millisecond value, stored ×100. */
    fun emaMs(counter: AtomicLong, ms: Float) {
        counter.updateAndGet { prev ->
            if (prev == 0L) (ms * 100).toLong()
            else (prev * 0.8 + ms * 100 * 0.2).toLong()
        }
    }

    fun snapshot(): Map<String, Long> = linkedMapOf(
        "acquired" to acquired.get(),
        "fresh" to fresh.get(),
        "staleSkipped" to staleSkipped.get(),
        "submitted" to submitted.get(),
        "droppedQueueFull" to droppedQueueFull.get(),
        "droppedNoBuffer" to droppedNoBuffer.get(),
        "integrated" to integrated.get(),
        "failedFrames" to failedFrames.get(),
        "stalePairSkipped" to stalePairSkipped.get(),
        "queueLatencyAvgMs" to queueLatencyAvgMs.get(),
        "queueLatencyMaxMs" to queueLatencyMaxMs.get(),
        "acquireMsAvg" to acquireMsAvg.get(),
        "copyMsAvg" to copyMsAvg.get(),
        "recordMsAvg" to recordMsAvg.get(),
        "depthIntervalMsAvg" to depthIntervalMsAvg.get(),
        "depthIntervalMsMax" to depthIntervalMsMax.get(),
        "featurePointsTracked" to featurePointsTracked.get(),
    )

    fun reset() {
        acquired.set(0); fresh.set(0); staleSkipped.set(0); submitted.set(0)
        droppedQueueFull.set(0); droppedNoBuffer.set(0); integrated.set(0); failedFrames.set(0)
        stalePairSkipped.set(0)
        queueLatencyAvgMs.set(0); queueLatencyMaxMs.set(0)
        acquireMsAvg.set(0); copyMsAvg.set(0); recordMsAvg.set(0)
        depthIntervalMsAvg.set(0); depthIntervalMsMax.set(0)
        featurePointsTracked.set(0)
    }
}

/**
 * Capture-session quality timings — ARCore-free, so it lives in the pure
 * engine and is JVM-tested.
 *
 * The GL renderer samples ONCE PER RENDERED FRAME via [onFrame], passing the
 * camera's tracking state, whether a genuinely fresh raw-depth frame has been
 * seen, and the sample time. Each call closes the interval since the previous
 * sample and classifies it by the state at its END:
 *
 *  - [durationMs] — time the AR session was ACTIVE (resumed → finish/cancel),
 *    EXCLUDING user-paused spans ([onPause] stops the accumulation, [onResume]
 *    restarts it and re-anchors so the pause is never billed);
 *  - [trackingMs] — of that, the time `trackingState == TRACKING`;
 *  - [trackingLostTransitions] — TRACKING → not-tracking transitions observed
 *    at an active interval's end;
 *  - [depthMs] — of [trackingMs], the time after the FIRST genuinely fresh
 *    raw-depth frame was seen (depth available from that point on, minus
 *    later non-tracking gaps);
 *  - [freshDepthFrames] — fresh raw-depth frames, counted beside the fusion
 *    counter this total mirrors ([onFreshDepthFrame]).
 *
 * Accumulation happens in nanoseconds; reported values are whole milliseconds,
 * truncated — truncation can never invert `depth ≤ tracking ≤ duration` — and
 * the getters clamp defensively on top, so a finish during a pause or a
 * tracking loss can never produce negative or inverted values. Every method
 * synchronizes on one lock: written from the GL thread, read by the fusion
 * worker (finish diagnostics) and the main thread (progress events).
 */
class SessionStats {
    private val lock = Any()
    private var armed = false          // false until the first sample anchors an active span
    private var paused = false         // user pause: nothing accumulates
    private var lastNanos = 0L         // previous sample time
    private var lastTracking = false   // tracking state at the previous sample
    private var depthEverSeen = false  // a genuinely fresh depth frame has been seen
    private var durationNs = 0L
    private var trackingNs = 0L
    private var depthNs = 0L
    private var lostTransitions = 0L
    private var freshFrames = 0L

    /**
     * Close and classify the interval since the previous sample by the state
     * at its END ([tracking]/[depthSeen] as of [nowNanos]). Before the first
     * sample, and while paused, the sample only re-anchors: paused spans are
     * excluded from every total, and a clock hiccup can never bill negative
     * time.
     */
    fun onFrame(tracking: Boolean, depthSeen: Boolean, nowNanos: Long) {
        synchronized(lock) {
            if (armed && !paused) {
                val delta = (nowNanos - lastNanos).coerceAtLeast(0L)
                durationNs += delta
                if (tracking) {
                    trackingNs += delta
                    if (depthEverSeen) depthNs += delta
                } else if (lastTracking) {
                    lostTransitions++
                }
            }
            armed = true
            lastNanos = nowNanos
            lastTracking = tracking
            if (depthSeen) depthEverSeen = true
        }
    }

    /** User pause: stop accumulating until [onResume]. */
    fun onPause() {
        synchronized(lock) { paused = true }
    }

    /** Resume from a user pause: re-anchor so the paused span is never billed. */
    fun onResume(nowNanos: Long) {
        synchronized(lock) {
            paused = false
            armed = true
            lastNanos = nowNanos
        }
    }

    /**
     * One genuinely fresh raw-depth frame was acquired — called on the GL
     * thread directly beside the fusion counter this total mirrors.
     */
    fun onFreshDepthFrame() {
        synchronized(lock) { freshFrames++ }
    }

    /** Zero every accumulator (equivalent to a fresh instance). */
    fun reset() {
        synchronized(lock) {
            armed = false; paused = false; lastNanos = 0L
            lastTracking = false; depthEverSeen = false
            durationNs = 0L; trackingNs = 0L; depthNs = 0L
            lostTransitions = 0L; freshFrames = 0L
        }
    }

    val durationMs: Long get() = snapshotMs()[0]
    val trackingMs: Long get() = snapshotMs()[1]
    val depthMs: Long get() = snapshotMs()[2]
    val trackingLostTransitions: Long get() = synchronized(lock) { lostTransitions }
    val freshDepthFrames: Long get() = synchronized(lock) { freshFrames }

    /** Clamped, truncated-millisecond view: 0 ≤ depthMs ≤ trackingMs ≤ durationMs. */
    private fun snapshotMs(): LongArray = synchronized(lock) {
        val duration = durationNs.coerceAtLeast(0L)
        val tracking = trackingNs.coerceIn(0L, duration)
        val depth = depthNs.coerceIn(0L, tracking)
        longArrayOf(duration / 1_000_000L, tracking / 1_000_000L, depth / 1_000_000L)
    }

    /**
     * The exact top-level `"sessionStats"` diagnostics object: the five
     * contract values as whole-millisecond JSON numbers, in contract order.
     */
    fun toJson(): String = synchronized(lock) {
        val duration = durationNs.coerceAtLeast(0L)
        val tracking = trackingNs.coerceIn(0L, duration)
        val depth = depthNs.coerceIn(0L, tracking)
        "{\"durationMs\":${duration / 1_000_000L}," +
            "\"trackingMs\":${tracking / 1_000_000L}," +
            "\"trackingLostTransitions\":$lostTransitions," +
            "\"depthMs\":${depth / 1_000_000L}," +
            "\"freshDepthFrames\":$freshFrames}"
    }
}

/** Per-integrated-frame depth/confidence statistics (worker thread only). */
class DepthStatsAccumulator {
    var frames = 0; var validPixels = 0L; var confGated = 0L
    var incidenceGated = 0L; var edgeDropped = 0L
    var framesNoConfidence = 0L   // gating wanted but the packet had no confidence image
    var depthSum = 0.0; var depthMax = 0f
    var confSum = 0L

    fun reset() {
        frames = 0; validPixels = 0; confGated = 0; incidenceGated = 0; edgeDropped = 0
        framesNoConfidence = 0
        depthSum = 0.0; depthMax = 0f; confSum = 0
    }

    fun toJson(): String {
        val mean = if (validPixels > 0) depthSum / validPixels else 0.0
        val meanStr = java.lang.String.format(java.util.Locale.US, "%.4f", mean)
        return "{\"frames\":$frames,\"validPixels\":$validPixels," +
            "\"confidenceGated\":$confGated,\"incidenceGated\":$incidenceGated," +
            "\"edgeDropped\":$edgeDropped,\"framesNoConfidence\":$framesNoConfidence," +
            "\"meanDepthMeters\":$meanStr,\"maxDepthMeters\":$depthMax}"
    }
}

/**
 * Voxel-level integration counters (worker thread only): what the integrator
 * actually did — observations, insertions, refinements, cap pressure, and
 * every rejection reason. Diagnostics and ablation evidence.
 */
class IntegrationStats {
    var observations = 0L        // voxel updates applied (new + refined)
    var voxelsNew = 0L           // voxels allocated
    var voxelsRefined = 0L       // existing voxels blended (incl. at cap)
    var capHits = 0L             // NEW voxels refused because the grid is full
    var rejectedRange = 0L       // pixel depth outside [min,max]
    var rejectedConfidence = 0L  // pixel confidence below threshold
    var rejectedOutside = 0L     // voxel centre projects outside the depth image
    var rejectedOverTruncation = 0L // |sdf| > trunc at the voxel centre
    var projectiveObservations = 0L // sdf samples evaluated at true voxel centres
    /** [ConfidenceMode.SOFT] pixels weighted below a confidence ratio of 0.5 —
     *  the diagnostics view of how many observations the soft weight actually
     *  discounted (they would have been REJECTED under HARD mode's cutoff). */
    var softWeighted = 0L
    /** Pixels whose weight the distance weight discounted (factor < 1) —
     *  the diagnostics view of how much far depth the distance weight
     *  actually touched (a large room shows a steady stream; a small one,
     *  almost none). */
    var distanceWeighted = 0L

    fun reset() {
        observations = 0; voxelsNew = 0; voxelsRefined = 0; capHits = 0
        rejectedRange = 0; rejectedConfidence = 0; rejectedOutside = 0
        rejectedOverTruncation = 0; projectiveObservations = 0
        softWeighted = 0
        distanceWeighted = 0
    }

    fun toJson(): String =
        "{\"observations\":$observations,\"voxelsNew\":$voxelsNew," +
            "\"voxelsRefined\":$voxelsRefined,\"capHits\":$capHits," +
            "\"rejectedRange\":$rejectedRange,\"rejectedConfidence\":$rejectedConfidence," +
            "\"rejectedOutside\":$rejectedOutside," +
            "\"rejectedOverTruncation\":$rejectedOverTruncation," +
            "\"projectiveObservations\":$projectiveObservations," +
            "\"softWeighted\":$softWeighted," +
            "\"distanceWeighted\":$distanceWeighted}"
}

// ── TSDF grid ────────────────────────────────────────────────────────────────

/**
 * TSDF voxel field. Lattice key (i,j,k) owns [i·vs,(i+1)·vs) on each axis;
 * the represented sample is always its centre ((i+0.5)·vs, …). In RAY_BAND,
 * **sdf = t − z**; in VOXEL_CENTER it is centreCameraZ − projected measured Z.
 * Both use negative toward the camera (free space), positive behind the
 * measured surface (inside the solid).
 * Weight-saturated voxels keep updating through a bounded-rate incremental
 * weighted average, and colour carries its own weight so colour-free frames
 * never dilute a coloured voxel.
 */
class TsdfGrid(val settings: CaptureSettings, val counters: FusionCounters = FusionCounters()) {

    class Voxel {
        var sdf = 0f
        var weight = 0f
        var colorW = 0f
        var hasColor = false
        var r = 0f; var g = 0f; var b = 0f
        /** Observations the integration made of this voxel: ONE OBSERVATION
         *  is one UPDATE of one voxel in the truncation band — not one
         *  depth sample. In the default RAY_BAND mode one depth sample can
         *  update the same voxel more than once (its ray marches in steps
         *  of half a voxel and integrates at every step); only VOXEL_CENTER
         *  counts one per voxel, pixel and frame. No factor between the two
         *  counts is stated: none is measured.
         *  Creation counts its first observation (the sample that opened the
         *  voxel), every [blendSdf] call counts one more, in both branches —
         *  below the weight cap and at it (a saturated voxel keeps
         *  observing). A voxel refused at the cap is never created, so it
         *  has no count; every stored voxel holds 1 or more. Consumed by the
         *  STC1 sample-count section (contract section 2) via
         *  [SurfaceExtractor], which writes the rounded mean of a Surface
         *  Nets cell's eight corners per vertex. Layout: 4 logical bytes;
         *  that the object's 8-byte field padding absorbs them on ART (and
         *  on HotSpot without compressed oops) is an argument from the
         *  DECLARED LAYOUT, NOT MEASURED on a device — on a 64-bit ART
         *  process the live fusion does not grow by this field under that
         *  argument; a 32-bit process gains 4 bytes per voxel, 6 MB at the
         *  production cap of 1.5 million voxels (the same arithmetic). */
        var samples = 0
    }

    val voxels = HashMap<Long, Voxel>()
    val depthStats = DepthStatsAccumulator()
    val integrationStats = IntegrationStats()

    private var minXI = Int.MAX_VALUE; private var maxXI = Int.MIN_VALUE
    private var minYI = Int.MAX_VALUE; private var maxYI = Int.MIN_VALUE
    private var minZI = Int.MAX_VALUE; private var maxZI = Int.MIN_VALUE

    var lastIntegrateMs = 0f; private set
    var capReached = false; private set

    val voxelCount: Int get() = voxels.size

    /** Voxel-grid bounds as (minX,minY,minZ,maxX,maxY,maxZ) lattice indices.
     *  Bounds are maintained during integration; when voxels were filled
     *  directly (tests/diagnostics), they are computed by one scan. */
    fun boundsIndices(): IntArray? {
        if (voxels.isEmpty()) return null
        if (minXI > maxXI) {
            for (key in voxels.keys) {
                val xi = signed21((key ushr 42).toInt())
                val yi = signed21(((key ushr 21) and 0x1FFFFF).toInt())
                val zi = signed21((key and 0x1FFFFF).toInt())
                if (xi < minXI) minXI = xi; if (xi > maxXI) maxXI = xi
                if (yi < minYI) minYI = yi; if (yi > maxYI) maxYI = yi
                if (zi < minZI) minZI = zi; if (zi > maxZI) maxZI = zi
            }
        }
        return intArrayOf(minXI, minYI, minZI, maxXI, maxYI, maxZI)
    }

    /**
     * Voxel-grid bounds in WORLD METRES as (minX, minY, minZ, maxX, maxY,
     * maxZ) — the lattice corners of [boundsIndices] scaled by the voxel
     * size; null while the grid holds no voxels. Read-only view for the scan
     * screen's mini-map; no fusion behaviour reads it.
     */
    fun extentMeters(): DoubleArray? {
        val b = boundsIndices() ?: return null
        val vs = settings.voxelSizeMeters.toDouble()
        return doubleArrayOf(
            b[0] * vs, b[1] * vs, b[2] * vs,
            (b[3] + 1) * vs, (b[4] + 1) * vs, (b[5] + 1) * vs)
    }

    fun reset() {
        voxels.clear()
        minXI = Int.MAX_VALUE; maxXI = Int.MIN_VALUE
        minYI = Int.MAX_VALUE; maxYI = Int.MIN_VALUE
        minZI = Int.MAX_VALUE; maxZI = Int.MIN_VALUE
        depthStats.reset()
        integrationStats.reset()
        capReached = false
        lastIntegrateMs = 0f
    }

    // ── key encoding: 21 bits per axis, sign-extended on decode ─────────────

    fun keyFromIndices(xi: Int, yi: Int, zi: Int): Long =
        ((xi and 0x1FFFFF).toLong() shl 42) or
            ((yi and 0x1FFFFF).toLong() shl 21) or
            (zi and 0x1FFFFF).toLong()

    fun signed21(raw: Int): Int = if (raw and 0x100000 != 0) raw - 0x200000 else raw

    fun voxelAt(xi: Int, yi: Int, zi: Int): Voxel? = voxels[keyFromIndices(xi, yi, zi)]

    // ── integration ──────────────────────────────────────────────────────────

    /**
     * Fuse one packet. Runs on the fusion worker thread ONLY.
     *
     * [settings] is the EFFECTIVE settings for this integration — live capture
     * passes the packet's own settings; replay passes the recording's settings
     * with ablation overrides applied. The packet's own settings field stays
     * untouched as immutable provenance.
     *
     * Two integration models:
     *  - [IntegrationMode.RAY_BAND] (baseline): march each pixel ray through
     *    the ±trunc band; sdf = t − z at each marching point.
     *  - [IntegrationMode.VOXEL_CENTER]: enumerate candidate voxels with a 3D
     *    DDA, evaluate sdf AT THE TRUE VOXEL CENTRE by projecting into the
     *    depth image, and sample depth/quality/colour coherently at that pixel.
     *    Invalid, out-of-image and over-truncated observations are REJECTED;
     *    there is no t−z fallback. Duplicate projected samples are grouped into
     *    one deterministic update per voxel and packet.
     *
     * Back-projection (both modes): depth pixel rows are TOP-ORIGIN image
     * coordinates; the ARCore camera frame is +Y up with −Z forward, so
     * image-row Y becomes camera +Y via **(cy − v)**:
     *
     *     dx = (u + 0.5 − cx) / fx
     *     dy = (cy − v − 0.5) / fy      // NOT (v − cy): that mirrors the world
     *     p_cam = (dx·z, dy·z, −z)
     *
     * with intrinsics = camera.textureIntrinsics scaled to the depth image.
     */
    fun integrate(packet: RawFramePacket, settings: CaptureSettings = packet.settings) {
        val t0 = System.nanoTime()
        try {
            if (settings.integrationMode == IntegrationMode.VOXEL_CENTER) {
                integrateProjective(packet, settings)
            } else {
                integrateRayBand(packet, settings)
            }
            counters.integrated.incrementAndGet()
        } finally {
            lastIntegrateMs = (System.nanoTime() - t0) / 1e6f
        }
    }

    /** Pixel-level gates shared by both modes: returns this pixel's ray
     *  direction, depth, quality and colour, or null with the reason counted.
     *  The supplied arrays accumulate the four per-frame gate counters. */
    private class PixelObservation(
        val dx: Float,
        val dy: Float,
        val z: Float,
        val wInc: Float,
        val r: Float,
        val g: Float,
        val b: Float,
        val haveColour: Boolean,
    )

    /** Exercises the same projective path with reversed source-ray traversal.
     *  Per-packet aggregation must make this ordering immaterial. */
    internal fun integrateProjectiveForTest(
        packet: RawFramePacket,
        settings: CaptureSettings = packet.settings,
        reverseRayOrder: Boolean,
    ) = integrateProjective(packet, settings, reverseRayOrder)

    private fun observePixel(
        f: RawFramePacket,
        s: CaptureSettings,
        u: Int, v: Int,
        fx: Float, fy: Float, cx: Float, cy: Float,
        frameGated: LongArray, frameIncGated: LongArray, frameEdgeDropped: LongArray,
        frameNoConf: LongArray,
    ): PixelObservation? {
        val w = f.depthWidth; val h = f.depthHeight
        val i = v * f.depthRowStride + u * 2
        val buf = f.depth.buffer
        val mm = (buf.get(i).toInt() and 0xFF) or
            ((buf.get(i + 1).toInt() and 0xFF) shl 8)
        if (mm < (s.minDepthMeters * 1000f).toInt() || mm > (s.maxDepthMeters * 1000f).toInt()) {
            integrationStats.rejectedRange++
            return null
        }
        val conf = f.confidence
        // A packet with NO confidence image cannot prove pixel quality: when
        // confidence handling is configured its observations carry
        // [CaptureSettings.missingConfidenceWeight] instead of full trust
        // (1.0). The gap stays counted per frame (framesNoConfidence).
        var confWeightScale = 1f
        if (s.confidenceMode == ConfidenceMode.SOFT) {
            // SOFT: the cutoff is REPLACED by weighting. No pixel is rejected
            // for confidence (minConfidence stays in the settings JSON as
            // provenance only) and the factor below multiplies the SAME wInc
            // the HARD path weights, so incidence/edge/range gating and the
            // blend are untouched.
            if (conf == null) {
                // The missing-confidence discount is kept in both modes: this
                // packet carries no confidence image, so the pixel cannot
                // prove quality and passes at missingConfidenceWeight. In
                // SOFT the mode itself is the configured confidence policy
                // (minConfidence is ignored here), so the discount does not
                // depend on it.
                frameNoConf[0]++
                confWeightScale = s.missingConfidenceWeight
            } else {
                val c = conf.buffer.get(v * f.confidenceRowStride + u).toInt() and 0xFF
                val soft = maxOf(
                    s.confidenceSoftFloor,
                    (c / 255f).pow(s.confidenceSoftExponent))
                if (soft < 0.5f) integrationStats.softWeighted++
                confWeightScale = soft
            }
        } else if (s.minConfidence > 0) {
            if (conf == null) {
                // Explicit, measurable: gating is configured but this packet
                // carries no confidence image — the pixel passes, but its
                // integration weight is discounted.
                frameNoConf[0]++
                confWeightScale = s.missingConfidenceWeight
            } else {
                val c = conf.buffer.get(v * f.confidenceRowStride + u).toInt() and 0xFF
                if (c < s.minConfidence) {
                    integrationStats.rejectedConfidence++
                    frameGated[0]++
                    return null
                }
            }
        }
        val z = mm / 1000f
        // Distance-scaled depth-edge threshold: a fixed 6 cm step is a
        // silhouette at 0.5 m and mere sensor noise at 8 m. The relative
        // default preserves the historical 6 cm at z = 3 m.
        val edgeThresh = s.edgeThresholdMeters(z)
        // Corrected back-projection: image row (top-origin) → +Y up.
        val dx = (u + 0.5f - cx) / fx
        val dy = (cy - v - 0.5f) / fy

        // Incidence weight from the local depth gradient. Prefer symmetric
        // central differences. At an image boundary (or beside invalid depth),
        // use the available one-sided neighbour and ITS actual coordinates.
        // Any missing/discontinuous neighbour makes the normal unreliable and
        // therefore uses edgeWeight (or DROP), never an implicit weight of 1.
        val zl = depthAt(f, s, u - 1, v)
        val zr = depthAt(f, s, u + 1, v)
        val zu = depthAt(f, s, u, v - 1)
        val zd = depthAt(f, s, u, v + 1)
        val centralX = zl != null && zr != null
        val centralY = zu != null && zd != null
        val haveX = centralX || zl != null || zr != null
        val haveY = centralY || zu != null || zd != null
        val edgeX = if (centralX) {
            abs(zl!! - z) > edgeThresh || abs(zr!! - z) > edgeThresh
        } else if (zr != null) abs(zr - z) > edgeThresh
        else if (zl != null) abs(zl - z) > edgeThresh else true
        val edgeY = if (centralY) {
            abs(zu!! - z) > edgeThresh || abs(zd!! - z) > edgeThresh
        } else if (zd != null) abs(zd - z) > edgeThresh
        else if (zu != null) abs(zu - z) > edgeThresh else true
        val wInc: Float
        if (!haveX || !haveY || edgeX || edgeY) {
            if (s.edgePolicy == DepthEdgePolicy.DROP) {
                integrationStats.rejectedConfidence++ // counted as a rejection
                frameEdgeDropped[0]++
                return null
            }
            wInc = s.edgeWeight
        } else {
            // Endpoint coordinates describe the samples actually differenced:
            // (u−1,u+1) centrally, or (u,u±1)/(u∓1,u) at a boundary.
            val u0 = if (centralX) u - 1 else if (zr != null) u else u - 1
            val u1 = if (centralX) u + 1 else if (zr != null) u + 1 else u
            val x0 = if (centralX) zl!! else if (zr != null) z else zl!!
            val x1 = if (centralX) zr!! else if (zr != null) zr else z
            val v0 = if (centralY) v - 1 else if (zd != null) v else v - 1
            val v1 = if (centralY) v + 1 else if (zd != null) v + 1 else v
            val y0 = if (centralY) zu!! else if (zd != null) z else zu!!
            val y1 = if (centralY) zd!! else if (zd != null) zd else z
            val e1x = (u1 + 0.5f - cx) / fx * x1 - (u0 + 0.5f - cx) / fx * x0
            val e1y = (cy - v - 0.5f) / fy * x1 - (cy - v - 0.5f) / fy * x0
            val e1z = x0 - x1
            val e2x = dx * y1 - dx * y0
            val e2y = (cy - v1 - 0.5f) / fy * y1 - (cy - v0 - 0.5f) / fy * y0
            val e2z = y0 - y1
            var nx = e1y * e2z - e1z * e2y
            var ny = e1z * e2x - e1x * e2z
            var nz = e1x * e2y - e1y * e2x
            val nl = sqrt(nx * nx + ny * ny + nz * nz)
            if (nl < 1e-9f) {
                // No local geometric direction can be inferred; treat it as a
                // low-quality observation rather than inventing full confidence.
                wInc = s.edgeWeight
            } else {
                nx /= nl; ny /= nl; nz /= nl
                val rl = sqrt(dx * dx + dy * dy + 1f)
                val cosv = abs((nx * dx + ny * dy - nz) / rl)
                if (s.incidenceEnabled && cosv < s.minIncidenceCos) {
                    integrationStats.rejectedConfidence++
                    frameIncGated[0]++
                    return null
                }
                wInc = if (s.incidenceEnabled) cosv else 1f
            }
        }

        // Colour sample at the surface point (once per pixel) via the
        // ARCore-provided depth→CPU-image mapping.
        var r = NEUTRAL_R; var g = NEUTRAL_G; var b = NEUTRAL_B
        var haveColour = false
        val uv = f.depthToCameraPixels
        val yuv = f.cameraYuv
        if (uv != null && yuv != null) {
            val ui = (v * w + u) * 2
            val uc = uv[ui].toInt()
            val vc = uv[ui + 1].toInt()
            if (uc in 0 until yuv.width && vc in 0 until yuv.height) {
                val yv = yuv.y.buffer.get(vc * yuv.yRowStride + uc * yuv.yPixelStride).toInt() and 0xFF
                val uu = (yuv.u.buffer.get((vc / 2) * yuv.uRowStride + (uc / 2) * yuv.uPixelStride).toInt() and 0xFF) - 128
                val vv = (yuv.v.buffer.get((vc / 2) * yuv.vRowStride + (uc / 2) * yuv.vPixelStride).toInt() and 0xFF) - 128
                r = (yv + 1.402f * vv).coerceIn(0f, 255f) / 255f
                g = (yv - 0.344136f * uu - 0.714136f * vv).coerceIn(0f, 255f) / 255f
                b = (yv + 1.772f * uu).coerceIn(0f, 255f) / 255f
                haveColour = true
            }
        }
        // The observation's final weight: incidence/edge quality discounted
        // by the confidence scale and by the distance weight — exactly 1.0
        // unless this packet had no confidence image while confidence
        // handling is configured (missingConfidenceWeight), the mode is SOFT
        // (the confidence ratio, floored), or the pixel is past the
        // distance-weight start (linear falloff to the floor). HARD mode
        // with the image present inside the start distance keeps scale 1.0.
        val distanceScale = s.distanceWeightScale(z)
        if (distanceScale < 1f) integrationStats.distanceWeighted++
        val wFinal = wInc * confWeightScale * distanceScale
        return PixelObservation(dx, dy, z, wFinal, r, g, b, haveColour)
    }

    /** RAY_BAND baseline: per-pixel ray march, sdf = t − z. Semantics fixes
     *  (no 0.5 floor, cap after existence, counters) apply; the traversal and
     *  sdf model are the shipped baseline, kept until real ablations say
     *  otherwise. */
    private fun integrateRayBand(packet: RawFramePacket, s: CaptureSettings) {
        val vs = s.voxelSizeMeters
        val trunc = vs * 2f
        val step = vs * 0.5f
        val intr = packet.depthIntrinsics
        val w = packet.depthWidth; val h = packet.depthHeight
        val vStep = s.depthStepPixels

        val p = FloatArray(3)
        val frameGated = longArrayOf(0)
        val frameIncGated = longArrayOf(0)
        val frameEdgeDropped = longArrayOf(0)
        val frameNoConf = longArrayOf(0)
        var frameValid = 0L
        var frameDepthSum = 0.0
        var frameDepthMax = 0f

        var v = 0
        while (v < h) {
            var u = 0
            while (u < w) {
                val obs = observePixel(
                    packet, s, u, v, intr.fx, intr.fy, intr.cx, intr.cy,
                    frameGated, frameIncGated, frameEdgeDropped, frameNoConf)
                if (obs != null) {
                    frameValid++
                    frameDepthSum += obs.z
                    if (obs.z > frameDepthMax) frameDepthMax = obs.z
                    var t = (obs.z - trunc).coerceAtLeast(0.15f)
                    while (t <= obs.z + trunc) {
                        p[0] = obs.dx * t; p[1] = obs.dy * t; p[2] = -t
                        packet.pose.transformPoint(p, 0, p, 0) // in-place → world
                        integrateVoxel(
                            p[0], p[1], p[2], vs, t - obs.z, obs.wInc,
                            obs.r, obs.g, obs.b, obs.haveColour)
                        t += step
                    }
                }
                u += vStep
            }
            v += vStep
        }
        depthStats.frames++
        depthStats.validPixels += frameValid
        depthStats.confGated += frameGated[0]
        depthStats.incidenceGated += frameIncGated[0]
        depthStats.edgeDropped += frameEdgeDropped[0]
        depthStats.framesNoConfidence += frameNoConf[0]
        depthStats.depthSum += frameDepthSum
        if (frameDepthMax > depthStats.depthMax) depthStats.depthMax = frameDepthMax
    }

    private class PendingSample(
        val pixelIndex: Int,
        val sdf: Float,
        val observation: PixelObservation,
    )

    private class PendingVoxel {
        val samples = ArrayList<PendingSample>()
    }

    /**
     * VOXEL_CENTER — genuine per-frame projective integration.
     *
     * For every valid source pixel the ray is walked through its source-depth
     * truncation region with a 3D DDA (Amanatides–Woo). The DDA only supplies
     * candidate coverage: the observation itself is resolved independently at
     * the ACTUAL voxel centre ((ix+0.5)·vs, …). That centre is transformed
     * world→camera and projected with u = cx + x/z·fx, v = cy − y/z·fy; the
     * containing pixel is floor(u), floor(v). Depth, confidence, incidence and
     * colour ALL come from that same projected pixel. There is NO t−z or
     * source-ray-quality/colour fallback. A lazy per-pixel cache evaluates each
     * needed image pixel once, including explicit missing-confidence accounting.
     *
     * All valid centre observations for a voxel form ONE packet group. Within
     * a group, samples are canonically ordered by projected pixel index, SDF is
     * their quality-weighted mean, and colour is the quality-weighted mean of
     * colour-valid samples only. The packet vote's weight is the MAXIMUM sample
     * quality, not the sum: repeated rays/pixels refine the estimate but cannot
     * overweight one view. Finally groups are applied in sorted voxel-key order,
     * making integration independent of source-ray traversal and hash order.
     */
    private fun integrateProjective(
        packet: RawFramePacket,
        s: CaptureSettings,
        reverseRayOrder: Boolean = false,
    ) {
        val vs = s.voxelSizeMeters
        val trunc = vs * 2f
        val intr = packet.depthIntrinsics
        val w = packet.depthWidth; val h = packet.depthHeight
        val vStep = s.depthStepPixels

        val frameGated = longArrayOf(0)
        val frameIncGated = longArrayOf(0)
        val frameEdgeDropped = longArrayOf(0)
        val frameNoConf = longArrayOf(0)
        var frameValid = 0L
        var frameDepthSum = 0.0
        var frameDepthMax = 0f

        // Coherent, lazily evaluated image observations. cacheSeen distinguishes
        // an evaluated rejection from a pixel not needed by this packet's rays.
        val cacheSeen = BooleanArray(w * h)
        val cache = arrayOfNulls<PixelObservation>(w * h)
        fun observeAt(u: Int, v: Int): PixelObservation? {
            val index = v * w + u
            if (!cacheSeen[index]) {
                val obs = observePixel(
                    packet, s, u, v, intr.fx, intr.fy, intr.cx, intr.cy,
                    frameGated, frameIncGated, frameEdgeDropped, frameNoConf)
                cacheSeen[index] = true
                cache[index] = obs
                if (obs != null) {
                    frameValid++
                    frameDepthSum += obs.z
                    if (obs.z > frameDepthMax) frameDepthMax = obs.z
                }
            }
            return cache[index]
        }

        val pending = HashMap<Long, PendingVoxel>()
        val cam = FloatArray(3)
        val world = FloatArray(3)
        val rayOrigin = floatArrayOf(packet.pose.tx, packet.pose.ty, packet.pose.tz)
        val lastV = ((h - 1) / vStep) * vStep
        val rows = if (reverseRayOrder) lastV downTo 0 step vStep else 0..lastV step vStep
        for (v in rows) {
            val lastU = ((w - 1) / vStep) * vStep
            val columns = if (reverseRayOrder) lastU downTo 0 step vStep else 0..lastU step vStep
            for (u in columns) {
                val obs = observeAt(u, v) ?: continue

                // World-space ray: origin = camera translation, direction =
                // R·(dx, dy, −1) (unnormalised: t is camera-space Z).
                val dirCam = floatArrayOf(obs.dx, obs.dy, -1f)
                val dirW = FloatArray(3)
                packet.pose.rotateVector(dirCam, 0, dirW, 0)
                val t0 = (obs.z - trunc).coerceAtLeast(0.15f)
                val t1 = obs.z + trunc

                VoxelDda.traverse(rayOrigin, dirW, t0, t1, vs) { ix, iy, iz ->
                    val cxw = (ix + 0.5f) * vs
                    val cyw = (iy + 0.5f) * vs
                    val czw = (iz + 0.5f) * vs
                    world[0] = cxw; world[1] = cyw; world[2] = czw
                    packet.pose.inverseTransformPoint(world, 0, cam, 0)
                    val zc = -cam[2]
                    if (zc > 1e-3f) {
                        val up = intr.cx + cam[0] / zc * intr.fx
                        val vp = intr.cy - cam[1] / zc * intr.fy
                        // Pixel centres are at integer+0.5 in this convention.
                        val ui = floor(up).toInt()
                        val vi = floor(vp).toInt()
                        if (ui in 0 until w && vi in 0 until h) {
                            val projected = observeAt(ui, vi)
                            if (projected != null) {
                                // Do not multiply measured depth by quality:
                                // sdf remains a metric centre-minus-depth value.
                                val sdf = zc - projected.z
                                if (abs(sdf) <= trunc) {
                                    val key = keyFromIndices(ix, iy, iz)
                                    val group = pending.getOrPut(key) { PendingVoxel() }
                                    val pixelIndex = vi * w + ui
                                    // A fixed centre/pose projects to one pixel;
                                    // repeated DDA visits therefore carry the
                                    // exact same depth/quality/colour. Keeping
                                    // one copy leaves both weighted mean and
                                    // maximum-quality packet weight unchanged.
                                    if (group.samples.none { it.pixelIndex == pixelIndex }) {
                                        group.samples.add(PendingSample(pixelIndex, sdf, projected))
                                    }
                                } else {
                                    integrationStats.rejectedOverTruncation++
                                }
                            }
                        } else {
                            integrationStats.rejectedOutside++
                        }
                    } else {
                        integrationStats.rejectedOutside++
                    }
                }
            }
        }

        // Canonical sample order also makes floating-point reduction exactly
        // repeatable when source rays are traversed in a different order.
        val keys = pending.keys.toLongArray()
        keys.sort()
        for (key in keys) {
            val samples = pending.getValue(key).samples
            samples.sortBy { it.pixelIndex }
            var weightSum = 0.0
            var sdfSum = 0.0
            var packetWeight = 0f
            var colourWeight = 0.0
            var rSum = 0.0; var gSum = 0.0; var bSum = 0.0
            for (sample in samples) {
                val obs = sample.observation
                val quality = obs.wInc
                weightSum += quality
                sdfSum += sample.sdf * quality
                if (quality > packetWeight) packetWeight = quality
                if (obs.haveColour) {
                    colourWeight += quality
                    rSum += obs.r * quality
                    gSum += obs.g * quality
                    bSum += obs.b * quality
                }
            }
            if (weightSum <= 0.0 || packetWeight <= 0f) continue
            val haveColour = colourWeight > 0.0
            val r = if (haveColour) (rSum / colourWeight).toFloat() else NEUTRAL_R
            val g = if (haveColour) (gSum / colourWeight).toFloat() else NEUTRAL_G
            val b = if (haveColour) (bSum / colourWeight).toFloat() else NEUTRAL_B
            val xi = signed21((key ushr 42).toInt())
            val yi = signed21(((key ushr 21) and 0x1FFFFF).toInt())
            val zi = signed21((key and 0x1FFFFF).toInt())
            integrateVoxel(
                (xi + 0.5f) * vs, (yi + 0.5f) * vs, (zi + 0.5f) * vs,
                vs, (sdfSum / weightSum).toFloat(), packetWeight, r, g, b, haveColour)
            integrationStats.projectiveObservations++
        }

        depthStats.frames++
        depthStats.validPixels += frameValid
        depthStats.confGated += frameGated[0]
        depthStats.incidenceGated += frameIncGated[0]
        depthStats.edgeDropped += frameEdgeDropped[0]
        depthStats.framesNoConfidence += frameNoConf[0]
        depthStats.depthSum += frameDepthSum
        if (frameDepthMax > depthStats.depthMax) depthStats.depthMax = frameDepthMax
    }

    private fun depthAtMm(f: RawFramePacket, u: Int, v: Int): Int? {
        if (u < 0 || v < 0 || u >= f.depthWidth || v >= f.depthHeight) return null
        val i = v * f.depthRowStride + u * 2
        val buf = f.depth.buffer
        return (buf.get(i).toInt() and 0xFF) or ((buf.get(i + 1).toInt() and 0xFF) shl 8)
    }

    private fun depthAt(f: RawFramePacket, s: CaptureSettings, u: Int, v: Int): Float? {
        if (u < 0 || v < 0 || u >= f.depthWidth || v >= f.depthHeight) return null
        val mm = depthAtMm(f, u, v) ?: return null
        return if (mm >= s.minDepthMeters * 1000 && mm <= s.maxDepthMeters * 1000) mm / 1000f else null
    }

    /**
     * The capped incremental weighted average.
     *
     * Below the cap: a true weighted mean — the added weight is clamped so the
     * total never exceeds the cap (the shipped code divided by the clamped
     * total but multiplied by the UNclamped weights, so a saturated voxel kept
     * chasing the newest sample; identical observations must converge, not
     * oscillate). At the cap: a bounded-rate EMA, α = wInc/cap — late
     * observations still correct the field, at a fixed, deterministic rate.
     */
    internal fun blendSdf(old: Voxel, sdf: Float, wInc: Float) {
        val cap = settings.maxWeight
        val wOld = old.weight
        // One observation per depth sample's update, below the cap and at it.
        old.samples++
        if (wOld < cap) {
            val wNew = (wOld + wInc).coerceAtMost(cap)
            val wAdd = wNew - wOld
            if (wNew > 0f) old.sdf = (old.sdf * wOld + sdf * wAdd) / wNew
            old.weight = wNew
        } else {
            old.sdf += (sdf - old.sdf) * (wInc / cap)
        }
    }

    /** Colour gets its OWN capped average — colour-free frames never dilute it. */
    internal fun blendColor(old: Voxel, r: Float, g: Float, b: Float, wInc: Float) {
        val cap = settings.maxWeight
        if (!old.hasColor) {
            old.hasColor = true
            old.r = r; old.g = g; old.b = b
            old.colorW = wInc.coerceAtLeast(1e-3f)
            return
        }
        val wOld = old.colorW
        if (wOld < cap) {
            val wNew = (wOld + wInc).coerceAtMost(cap)
            val wAdd = wNew - wOld
            if (wNew > 0f) {
                old.r = (old.r * wOld + r * wAdd) / wNew
                old.g = (old.g * wOld + g * wAdd) / wNew
                old.b = (old.b * wOld + b * wAdd) / wNew
            }
            old.colorW = wNew
        } else {
            val a = wInc / cap
            old.r += (r - old.r) * a
            old.g += (g - old.g) * a
            old.b += (b - old.b) * a
        }
    }

    /**
     * Insert or refine one voxel observation.
     *
     * Semantics (cleaned up):
     *  - the voxel cap gates only NEW allocations — an existing voxel must
     *    keep refining even when the grid is full (the shipped code refused
     *    all updates at the cap, freezing the surface);
     *  - no 0.5 weight floor: a new voxel carries its observation's actual
     *    weight (guarded against exact zero only, since weight-0 voxels are
     *    indistinguishable from unobserved in extraction).
     */
    private fun integrateVoxel(
        x: Float, y: Float, z: Float, vs: Float,
        sdf: Float, wInc: Float,
        r: Float, g: Float, b: Float, haveColour: Boolean,
    ) {
        val xi = floor(x / vs).toInt()
        val yi = floor(y / vs).toInt()
        val zi = floor(z / vs).toInt()
        val key = keyFromIndices(xi, yi, zi)
        val v = voxels[key]
        if (v != null) {
            blendSdf(v, sdf, wInc)
            if (haveColour) blendColor(v, r, g, b, wInc)
            integrationStats.observations++
            integrationStats.voxelsRefined++
            return
        }
        if (voxels.size >= settings.hardVoxelCap) {
            capReached = true
            integrationStats.capHits++
            return
        }
        val n = Voxel()
        n.sdf = sdf
        n.weight = wInc.coerceAtLeast(1e-3f)
        // The sample that opens the voxel is its first observation.
        n.samples = 1
        if (haveColour) blendColor(n, r, g, b, n.weight)
        voxels[key] = n
        if (xi < minXI) minXI = xi; if (xi > maxXI) maxXI = xi
        if (yi < minYI) minYI = yi; if (yi > maxYI) maxYI = yi
        if (zi < minZI) minZI = zi; if (zi > maxZI) maxZI = zi
        integrationStats.observations++
        integrationStats.voxelsNew++
    }

    companion object {
        const val NEUTRAL_R = 0.72f
        const val NEUTRAL_G = 0.74f
        const val NEUTRAL_B = 0.78f
    }
}

// ── LIVE VECTORIZE (Phase 2): pure pieces of the live-snapshot event ─────────

/**
 * Pure snapshot of ONE ARCore tracked plane, collected on the GL thread (the
 * only thread allowed to touch the session) and published as an immutable
 * list the fusion worker reads when it builds the live event. Carries exactly
 * what the channel contract needs — unit normal + a point on the plane (the
 * plane-centre pose translation), metres, scan world frame — plus the
 * collection-order sort key that gives the event a stable plane order
 * (ARCore's Java API exposes no plane id).
 */
data class LivePlane(
    val nx: Double,
    val ny: Double,
    val nz: Double,
    val cx: Double,
    val cy: Double,
    val cz: Double,
    /** GL-thread identity hash of the source trackable — stable within one
     *  published list; ties break on the plane's content below. */
    val sortKey: Int = 0,
)

/**
 * One immutable GL-thread snapshot of the LIVE session's scene: the currently
 * tracked planes AND the camera pose at the SAME instant, published wholesale
 * together so an aim-to-fit preview can never mix a plane set with a camera
 * from a different frame. The camera fields are null only before the first
 * tracked frame has been published.
 */
class LiveSceneSnapshot(
    val planes: List<LivePlane>,
    /** Camera world-space position, metres (x, y, z). */
    val cameraPosition: DoubleArray? = null,
    /** Camera forward direction — the −Z axis of the camera pose (x, y, z). */
    val cameraForward: DoubleArray? = null,
)

/**
 * FeaturePointCloud — the ARCore equivalent of ARKit's rawFeaturePoints
 * accumulator. Pure Kotlin (no Android, no ARCore): the caller feeds the
 * per-frame point-cloud ids and world-space XYZ positions, this class keeps
 * the per-id history and produces the robust export.
 *
 * Accumulation rule (mirrors the reference rawFeaturePoints approach):
 *  - per id, up to [maxSamplesPerPoint] XYZ samples are kept FIFO (the oldest
 *    sample is dropped when full);
 *  - a track with fewer than [minSamplesForExport] samples is NEVER exported;
 *  - the representative position is a ROBUST MEAN: pass 1 computes the plain
 *    mean and the population standard deviation σ of the per-sample Euclidean
 *    distances from that mean; samples farther than 2σ are discarded (σ == 0
 *    means every distance is identical — no sample is an outlier relative to
 *    the others — and a gate that would reject EVERY sample is ignored);
 *    pass 2 recomputes the mean ONCE over the kept samples;
 *  - the snapshot is float32 XYZ of every exported track, capped at
 *    [exportCap] points; when more qualify, the tracks with the MOST samples
 *    win (ties break on the id, ascending) — a deterministic total order, so
 *    an identical accumulation history yields a byte-identical snapshot.
 *
 * NOT thread-safe by design: the renderer's GL thread alone feeds it, reads
 * snapshots, and resets it with the session (ARCore point clouds may only be
 * touched on the acquiring thread anyway). Fully JVM-tested.
 */
class FeaturePointCloud(
    /** FIFO samples kept per feature id. */
    val maxSamplesPerPoint: Int = DEFAULT_MAX_SAMPLES_PER_POINT,
    /** Tracks with fewer accumulated samples are not exported. */
    val minSamplesForExport: Int = DEFAULT_MIN_SAMPLES_FOR_EXPORT,
    /** Snapshot cap in points; the most-sampled tracks win beyond it. */
    val exportCap: Int = DEFAULT_EXPORT_CAP,
) {
    init {
        require(maxSamplesPerPoint > 0) { "maxSamplesPerPoint must be positive" }
        require(minSamplesForExport > 0) { "minSamplesForExport must be positive" }
        require(exportCap > 0) { "exportCap must be positive" }
    }

    /** One id's sample history: flat XYZ triples, grown on demand (a track
     *  that lived for a few frames never pays the full-capacity cost). */
    private class Track(val id: Int) {
        var samples = FloatArray(INITIAL_SAMPLE_FLOATS)
        var count = 0

        fun add(x: Float, y: Float, z: Float, cap: Int) {
            if (count >= cap) {
                // FIFO: drop the OLDEST triple, then append at the end.
                System.arraycopy(samples, 3, samples, 0, (count - 1) * 3)
                count--
            }
            if ((count + 1) * 3 > samples.size) {
                samples = samples.copyOf(minOf(cap * 3, samples.size * 2))
            }
            samples[count * 3] = x
            samples[count * 3 + 1] = y
            samples[count * 3 + 2] = z
            count++
        }

        companion object {
            /** Growable start: 15 samples of headroom per new track. */
            const val INITIAL_SAMPLE_FLOATS = 45
        }
    }

    private val tracks = HashMap<Int, Track>()

    /** Distinct ids that have been tracked at least once (monotonic until reset). */
    var distinctIdsTracked: Long = 0
        private set

    /**
     * Feed one ARCore point-cloud frame: [ids][i] is the persistent per-point
     * identifier of the XYZ triple at [points][3i..3i+2] (confidence columns,
     * if present, belong AFTER each triple and are simply not read here —
     * pass exactly the XYZ or the full interleaved buffer's first triples).
     * [count] points are read from the head of both arrays, so the caller may
     * pass larger scratch buffers without copying. Non-finite samples are
     * skipped (a NaN would poison a track's mean forever). Returns how many
     * ids were NEWLY tracked — the caller feeds the same number into the
     * session's `featurePointsTracked` counter.
     */
    fun add(ids: IntArray, points: FloatArray, count: Int = ids.size): Int {
        require(count >= 0 && ids.size >= count) { "count exceeds the ids array" }
        require(points.size % 3 == 0 && points.size >= count * 3) {
            "feature points must be XYZ triples covering every id " +
                "(${points.size} floats vs $count ids)"
        }
        var newIds = 0
        for (i in 0 until count) {
            val x = points[i * 3]
            val y = points[i * 3 + 1]
            val z = points[i * 3 + 2]
            if (!x.isFinite() || !y.isFinite() || !z.isFinite()) continue
            val id = ids[i]
            val track = tracks[id]
            if (track == null) {
                tracks[id] = Track(id).apply { add(x, y, z, maxSamplesPerPoint) }
                newIds++
            } else {
                track.add(x, y, z, maxSamplesPerPoint)
            }
        }
        if (newIds > 0) distinctIdsTracked += newIds
        return newIds
    }

    /** Samples accumulated so far for one id (0 when unknown). */
    fun sampleCount(id: Int): Int = tracks[id]?.count ?: 0

    /** Distinct tracked ids held right now. */
    fun trackedIdCount(): Int = tracks.size

    /** Forget every track (new session). */
    fun reset() {
        tracks.clear()
        distinctIdsTracked = 0
    }

    /**
     * One immutable export snapshot: float32 XYZ of every robust feature
     * point (robust mean per track, ≥ [minSamplesForExport] samples), capped
     * at [exportCap] points with the most-sampled tracks winning. Empty array
     * when nothing qualifies.
     */
    fun snapshot(): FloatArray {
        if (tracks.isEmpty()) return FloatArray(0)
        val candidates = ArrayList<Exported>(tracks.size)
        for ((id, track) in tracks) {
            if (track.count < minSamplesForExport) continue
            val mean = robustMean(track) ?: continue
            candidates.add(Exported(id, track.count, mean[0], mean[1], mean[2]))
        }
        if (candidates.isEmpty()) return FloatArray(0)
        // Deterministic total order: most samples first, id ascending.
        candidates.sortWith(compareByDescending<Exported> { it.samples }.thenBy { it.id })
        val kept = if (candidates.size > exportCap) candidates.subList(0, exportCap) else candidates
        val xyz = FloatArray(kept.size * 3)
        for ((i, e) in kept.withIndex()) {
            xyz[i * 3] = e.x
            xyz[i * 3 + 1] = e.y
            xyz[i * 3 + 2] = e.z
        }
        return xyz
    }

    private class Exported(
        val id: Int,
        val samples: Int,
        val x: Float,
        val y: Float,
        val z: Float,
    )

    /**
     * The two-pass robust mean of one track (see the class contract): pass 1
     * computes the plain mean and σ of the sample distances; pass 2 discards
     * samples farther than 2σ and recomputes the mean ONCE over the rest.
     */
    private fun robustMean(track: Track): FloatArray? {
        val n = track.count
        if (n <= 0) return null
        var sx = 0f; var sy = 0f; var sz = 0f
        for (i in 0 until n) {
            sx += track.samples[i * 3]
            sy += track.samples[i * 3 + 1]
            sz += track.samples[i * 3 + 2]
        }
        val mx = sx / n; val my = sy / n; val mz = sz / n
        val dists = FloatArray(n)
        var sum = 0f; var sumSq = 0f
        for (i in 0 until n) {
            val dx = track.samples[i * 3] - mx
            val dy = track.samples[i * 3 + 1] - my
            val dz = track.samples[i * 3 + 2] - mz
            val d = kotlin.math.sqrt(dx * dx + dy * dy + dz * dz)
            dists[i] = d
            sum += d; sumSq += d * d
        }
        val meanD = sum / n
        val sigma = kotlin.math.sqrt((sumSq / n - meanD * meanD).coerceAtLeast(0f))
        var kx = 0f; var ky = 0f; var kz = 0f; var k = 0
        if (sigma > 0f) {
            val gate = 2f * sigma
            for (i in 0 until n) {
                if (dists[i] <= gate) {
                    kx += track.samples[i * 3]
                    ky += track.samples[i * 3 + 1]
                    kz += track.samples[i * 3 + 2]
                    k++
                }
            }
        }
        if (k == 0) {
            // σ == 0 (all distances identical — no relative outlier) or the
            // gate rejected every sample: keep all of them.
            kx = sx; ky = sy; kz = sz; k = n
        }
        return floatArrayOf(kx / k, ky / k, kz / k)
    }

    companion object {
        const val DEFAULT_MAX_SAMPLES_PER_POINT = 100
        const val DEFAULT_MIN_SAMPLES_FOR_EXPORT = 5
        const val DEFAULT_EXPORT_CAP = 8192

        /**
         * Wire encoding of an XYZ float array: float32 LITTLE-ENDIAN bytes —
         * the payload of the `liveFeaturePoints`/`featurePoints` keys.
         */
        fun xyzFloat32Bytes(points: FloatArray): ByteArray {
            val out = ByteArray(points.size * 4)
            ByteBuffer.wrap(out).order(ByteOrder.LITTLE_ENDIAN)
                .asFloatBuffer().put(points)
            return out
        }
    }
}


/**
 * The pure helpers behind the `liveVectorize` channel contract (Phase 2):
 * decimation of the EXISTING inset snapshot to the live point budget as
 * float32 little-endian XYZ bytes, deterministic ordering/capping of the
 * tracked planes, and the live event-map extras. No Android, no ARCore —
 * fully JVM-tested; thresholds are unvalidated until device-tested.
 */
object LiveVectorizeCodec {

    /**
     * Live update decimation budget (points): the snapshot is thinned to at
     * most this many XYZ triples per live event by taking every k-th point
     * (k = ceil(snapshotCount / budget)) — deterministic, ~20k × 12 B ≈
     * 240 KB worst case per second. Unvalidated until device-tested.
     */
    const val livePointBudget = 20_000

    /** At most this many tracked planes ride one live event. */
    const val maxLivePlanes = 16

    /**
     * Decimation stride: every k-th point with k = ceil(count / budget), so
     * at most [livePointBudget] points survive. Never below 1; degenerate
     * inputs (count ≤ 0 or budget ≤ 0) keep stride 1.
     */
    fun strideFor(pointCount: Int, budget: Int = livePointBudget): Int =
        if (pointCount <= 0 || budget <= 0) 1
        else ((pointCount + budget - 1) / budget).coerceAtLeast(1)

    /** How many points survive a [strideFor] stride: ceil(count / stride). */
    fun keptFor(pointCount: Int, budget: Int = livePointBudget): Int {
        val k = strideFor(pointCount, budget)
        return if (pointCount <= 0) 0 else (pointCount + k - 1) / k
    }

    /**
     * Decimate an interleaved xyzrgb snapshot ([SurfaceExtractor.snapshotSurface]
     * layout, 6 floats per point) to float32 LITTLE-ENDIAN XYZ triples — the
     * wire format of the `livePoints` key — taking every [strideFor]-th point
     * in snapshot order. Deterministic for a given snapshot.
     */
    fun decimateToXyzBytes(data: FloatArray, pointCount: Int, budget: Int = livePointBudget): ByteArray {
        require(pointCount >= 0) { "negative point count" }
        if (data.size < pointCount * 6) {
            throw IllegalArgumentException(
                "snapshot data holds ${data.size / 6} points, expected $pointCount")
        }
        val k = strideFor(pointCount, budget)
        val out = ByteArray(keptFor(pointCount, budget) * 12)
        val bb = ByteBuffer.wrap(out).order(ByteOrder.LITTLE_ENDIAN)
        var i = 0
        while (i < pointCount) {
            bb.putFloat(data[i * 6])
            bb.putFloat(data[i * 6 + 1])
            bb.putFloat(data[i * 6 + 2])
            i += k
        }
        return out
    }

    /**
     * Stable plane order (sorted by the GL-thread sort key, content as
     * tiebreak), capped at [max] planes. Deterministic for a given list.
     */
    fun sortAndCap(planes: List<LivePlane>, max: Int = maxLivePlanes): List<LivePlane> =
        planes.sortedWith(compareBy(
            { it.sortKey }, { it.nx }, { it.ny }, { it.nz },
            { it.cx }, { it.cy }, { it.cz }))
            .take(max.coerceAtLeast(0))

    /** One plane as the contract's map: nx, ny, nz, cx, cy, cz — all Double. */
    fun planeMap(p: LivePlane): Map<String, Double> = linkedMapOf(
        "nx" to p.nx, "ny" to p.ny, "nz" to p.nz,
        "cx" to p.cx, "cy" to p.cy, "cz" to p.cz,
    )

    fun planeMaps(planes: List<LivePlane>): List<Map<String, Double>> =
        planes.map { planeMap(it) }

    /**
     * The live keys added to the progress event map (flag ON only):
     * liveSeq Int, livePointCount Int, livePoints ByteArray (float32 LE XYZ,
     * pointCount × 12 bytes), livePlaneCount Int, livePlanes
     * List<Map<String, Double>>, liveFeatureCount Int, liveFeaturePoints
     * ByteArray (float32 LE XYZ, featureCount × 12 bytes) — plus, when a
     * camera pose was published at snapshot time, cameraPosition and
     * cameraForward (List<Double> x,y,z; the camera's world position and its
     * −Z forward direction, for an aim-to-fit preview).
     */
    fun liveExtras(
        liveSeq: Int,
        points: ByteArray,
        pointCount: Int,
        planes: List<Map<String, Double>>,
        featureCount: Int = 0,
        featureBytes: ByteArray = ByteArray(0),
        cameraPosition: List<Double>? = null,
        cameraForward: List<Double>? = null,
    ): Map<String, Any> {
        val map = linkedMapOf<String, Any>(
            "liveSeq" to liveSeq,
            "livePointCount" to pointCount,
            "livePoints" to points,
            "livePlaneCount" to planes.size,
            "livePlanes" to planes,
            "liveFeatureCount" to featureCount,
            "liveFeaturePoints" to featureBytes,
        )
        if (cameraPosition != null) map["cameraPosition"] = cameraPosition
        if (cameraForward != null) map["cameraForward"] = cameraForward
        return map
    }

    /** The seven live keys every flag-ON event carries, for tests and
     *  flag-OFF assertions. */
    val liveKeys: Set<String> = setOf(
        "liveSeq", "livePointCount", "livePoints", "livePlaneCount", "livePlanes",
        "liveFeatureCount", "liveFeaturePoints")

    /** The camera keys carried only when a pose was published with the snapshot. */
    val liveCameraKeys: Set<String> = setOf("cameraPosition", "cameraForward")
}

// ── LIVE VECTORIZE overlay (Phase 3): the provisional-object drawing pass ────

/**
 * One immutable live-overlay snapshot (Phase 3 GOAL A): the provisional plane
 * objects the Phase 2 worker fitted, handed to the native renderer as closed
 * world-space outlines to draw as translucent polygons anchored in the scan's
 * (== the ARCore session's) coordinate frame. Published WHOLESALE by the
 * platform thread via the `setLiveOverlay` channel method and read every
 * frame by the GL thread — the arrays are never mutated after construction.
 */
class LiveOverlayObjects(
    /** XYZ triples in metres, scan world frame, concatenated per object. */
    val points: FloatArray,
    /** Closed-outline vertex count per object (drawn in array order). */
    val counts: IntArray,
    /** Per-object class code — see [LiveOverlayCodec] CLASS_* constants. */
    val classCodes: IntArray,
    /** Per-object opacity 0..1 as sent by Dart — fit confidence (× 0.35
     *  when stale); the global dimmer is [LiveOverlayCodec.OVERLAY_ALPHA]. */
    val alphas: FloatArray,
) {
    val objectCount: Int get() = counts.size

    /** True when nothing would be drawn (no objects, or none with a drawable
     *  outline — degenerate outlines of fewer than 3 vertices are skipped). */
    val isBlank: Boolean
        get() {
            for (n in counts) if (n >= 3) return false
            return true
        }

    /** Float offset of object [index]'s first vertex inside [points]. */
    fun pointOffset(index: Int): Int {
        var floats = 0
        for (i in 0 until index) floats += counts[i]
        return floats * 3
    }

    /** Triangles the fan triangulation yields for object [index] (n−2, 0 for
     *  degenerate outlines). Winding: vertex 0, i, i+1 — see
     *  [LiveOverlayCodec.fanIndices]. */
    fun triangleCount(index: Int): Int = (counts[index] - 2).coerceAtLeast(0)
}

/**
 * The pure pieces of the Phase 3 `setLiveOverlay` channel contract: strict
 * payload validation (every rejection is typed, never a silent redraw), the
 * fan-triangulation index pattern the renderer uploads, and the per-class
 * colour table. No Android, no ARCore — fully JVM-tested.
 */
object LiveOverlayCodec {

    /** The MethodChannel error code for any rejected overlay payload. */
    const val ERROR_INVALID = "invalid-overlay"

    /** Class codes of the channel contract — the values lib/vectorize/
     *  live_overlay.dart (`_classCode`) sends. A ceiling is its own class (5),
     *  not an unclassified plane. */
    const val CLASS_GROUND = 0
    const val CLASS_ROAD = 1
    const val CLASS_WALL = 2
    const val CLASS_SHEET_PILE = 3
    const val CLASS_UNCLASSIFIED_PLANE = 4
    const val CLASS_CEILING = 5

    /**
     * The single GLOBAL overlay opacity multiplier — this is where it lives:
     * Dart sends each object's alpha as its raw fit confidence (× 0.35 when
     * the object is stale — see lib/vectorize/live_overlay.dart), and the GL
     * pass multiplies by this so the camera image stays readable underneath.
     * No second factor may dim the overlay on either side, or the two would
     * compound into near-invisibility. Unvalidated until device-tested.
     */
    const val OVERLAY_ALPHA = 0.45f

    // Per-class base colours as linear sRGB floats 0..1 (shared instances —
    // treat as read-only). The wall cyan is the brand colour 0x4CC2FF.
    val COLOR_GROUND = floatArrayOf(0.298f, 0.686f, 0.314f)          // green-ish
    val COLOR_ROAD = floatArrayOf(0.38f, 0.38f, 0.38f)               // dark grey
    val COLOR_WALL = floatArrayOf(
        0x4C / 255f, 0xC2 / 255f, 0xFF / 255f)                       // brand cyan 0x4CC2FF
    val COLOR_SHEET_PILE = floatArrayOf(1.000f, 0.757f, 0.043f)      // amber
    val COLOR_UNCLASSIFIED = floatArrayOf(1f, 1f, 1f)                // white
    // Ceiling: a light blue-violet — blue dominant with a red lift, so it
    // reads apart from the wall cyan (green-dominant blue) and from the
    // unclassified white it used to fall back to.
    val COLOR_CEILING = floatArrayOf(0.729f, 0.620f, 1.000f)         // blue-violet

    /** Colour of one class; ANY unknown code draws as unclassified white. */
    fun classColour(classCode: Int): FloatArray = when (classCode) {
        CLASS_GROUND -> COLOR_GROUND
        CLASS_ROAD -> COLOR_ROAD
        CLASS_WALL -> COLOR_WALL
        CLASS_SHEET_PILE -> COLOR_SHEET_PILE
        CLASS_CEILING -> COLOR_CEILING
        else -> COLOR_UNCLASSIFIED
    }

    /**
     * Validate one overlay payload EXACTLY as the channel contract demands:
     * every argument present and of the right type, per-object arrays of
     * equal length, points a multiple of three with sum(counts)·3 == size,
     * every count non-negative, every value finite. Any violation throws
     * [InvalidOverlay] → the plugin answers `invalid-overlay` and does NOT
     * touch what is currently drawn. An EMPTY payload (no points, or every
     * count zero) is VALID and simply draws nothing (a clear).
     */
    fun parse(
        points: FloatArray?,
        counts: IntArray?,
        classCodes: IntArray?,
        alphas: FloatArray?,
    ): LiveOverlayObjects {
        if (points == null || counts == null || classCodes == null || alphas == null) {
            throw InvalidOverlay("setLiveOverlay requires points, counts, classCodes and alphas")
        }
        if (counts.size != classCodes.size || counts.size != alphas.size) {
            throw InvalidOverlay(
                "overlay arrays disagree: ${counts.size} counts, " +
                    "${classCodes.size} classCodes, ${alphas.size} alphas")
        }
        if (points.size % 3 != 0) {
            throw InvalidOverlay("overlay points must be XYZ triples, got ${points.size} floats")
        }
        var vertexSum = 0L
        for (c in counts) {
            if (c < 0) throw InvalidOverlay("negative outline count")
            vertexSum += c
        }
        if (vertexSum * 3 != points.size.toLong()) {
            throw InvalidOverlay(
                "sum(counts)·3 must equal points.size: ${vertexSum}·3 vs ${points.size}")
        }
        for (f in points) {
            if (!f.isFinite()) throw InvalidOverlay("non-finite overlay point")
        }
        for (a in alphas) {
            if (!a.isFinite()) throw InvalidOverlay("non-finite overlay alpha")
        }
        return LiveOverlayObjects(points, counts, classCodes, alphas)
    }

    /** The typed rejection behind `result.error("invalid-overlay")`. */
    class InvalidOverlay(message: String) : IllegalArgumentException(message)

    /**
     * Fan-triangulation of a CLOSED outline of [n] vertices in order: the
     * triangles (0, i, i+1) for i in 1 until n−1 — exactly n−2 triangles, the
     * winding the renderer uploads (culling is off, so fill is winding-
     * independent; the pattern is pinned by tests and shared by the upload
     * loop in ArDepthRenderer). Returns 3·(n−2) vertex indices, fewer than 3
     * vertices → an empty array.
     */
    fun fanIndices(n: Int): IntArray {
        if (n < 3) return IntArray(0)
        val out = IntArray((n - 2) * 3)
        var o = 0
        for (i in 1 until n - 1) {
            out[o] = 0
            out[o + 1] = i
            out[o + 2] = i + 1
            o += 3
        }
        return out
    }
}
