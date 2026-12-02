package com.sinhaankur.structura

import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.abs
import kotlin.math.floor
import kotlin.math.sqrt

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
    val minConfidence: Int = 128,             // 0 disables confidence gating
    val incidenceEnabled: Boolean = true,
    val minIncidenceCos: Float = 0.15f,
    val edgePolicy: DepthEdgePolicy = DepthEdgePolicy.KEEP,
    val integrationMode: IntegrationMode = IntegrationMode.RAY_BAND,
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
        b.append(",\"integrationMode\":\"$integrationMode\"")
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

/** CRC-32 (IEEE) stepped per byte — identical on JVM/ART, no provider variance. */
fun crc32Byte(crc: Long, byte: Int): Long =
    (crc ushr 8) xor CRC32_TABLE[((crc xor byte.toLong()) and 0xFF).toInt()]

private val CRC32_TABLE: LongArray = run {
    val t = LongArray(256)
    for (n in 0 until 256) {
        var c = n.toLong()
        for (k in 0 until 8) c = if (c and 1L != 0L) 0xEDB88320L xor (c ushr 1) else c ushr 1
        t[n] = c
    }
    t
}

fun crc32(bytes: ByteArray, from: Int = 0, to: Int = bytes.size): Long {
    var crc = 0L
    for (i in from until to) crc = crc32Byte(crc, bytes[i].toInt() and 0xFF)
    return crc
}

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
class FrameBufferPool(private val maxBuffers: Int) {
    private val lock = Any()
    private val free = ArrayList<PooledBuffer>()
    private var allocated = 0

    init {
        require(maxBuffers >= 1) { "maxBuffers must be >= 1" }
    }

    /** Buffers currently checked out (diagnostics). */
    val inFlight: Int
        get() = synchronized(lock) { allocated - free.size }

    val totalAllocated: Int
        get() = synchronized(lock) { allocated }

    /**
     * Take a buffer with at least [capacityBytes]; null when every allocated
     * buffer is in flight and the cap is reached — the caller drops the frame
     * BEFORE copying anything.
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
                if (allocated >= maxBuffers) return null
                allocated++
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
)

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
) {
    init {
        require(depthRowStride >= depthWidth * 2) { "depth rowStride narrower than width" }
        require(depthToCameraPixels == null || depthToCameraPixels.size == depthWidth * depthHeight * 2) {
            "depthToCameraPixels must hold w·h·2 floats"
        }
    }

    /** Bytes actually holding valid DEPTH16 data (last row may be unpadded). */
    val depthUsedBytes: Int
        get() = depthRowStride * (depthHeight - 1) + 2 * depthWidth

    /** @return true when ALL owned pooled buffers were returned (false = double release). */
    fun releaseInto(pool: FrameBufferPool): Boolean {
        released = true
        var ok = pool.release(depth)
        if (confidence != null) ok = pool.release(confidence) && ok
        cameraYuv?.let {
            ok = pool.release(it.y) && ok
            ok = pool.release(it.u) && ok
            ok = pool.release(it.v) && ok
        }
        return ok
    }

    /** Set once the packet's buffers go back to the pool — content may change after this. */
    @Volatile var released: Boolean = false
        private set

    /** Nanosecond submit timestamp, written by the GL thread before enqueue. */
    @Volatile var enqueuedAtNanos: Long = 0L

    /** CRC32 over every copied payload — the immutability contract of a packet. */
    fun contentHash(): Long {
        var crc = depth.contentHash(depthUsedBytes)
        confidence?.let { crc = crc32Byte(crc, 0x5A) }
        confidence?.let { crc = crc.mix(it.contentHash(confidenceRowStride * depthHeight)) }
        cameraYuv?.let {
            crc = crc32Byte(crc, 0xC3)
            crc = crc.mix(it.y.contentHash(it.yRowStride * (it.height - 1) + it.yPixelStride * it.width))
            crc = crc.mix(it.u.contentHash(it.uRowStride * (it.height / 2 - 1) + it.uPixelStride * (it.width / 2)))
            crc = crc.mix(it.v.contentHash(it.vRowStride * (it.height / 2 - 1) + it.vPixelStride * (it.width / 2)))
        }
        depthToCameraPixels?.let {
            crc = crc32Byte(crc, 0x77)
            var i = 0
            while (i < it.size) {
                crc = crc.mix(java.lang.Float.floatToIntBits(it[i]).toLong())
                i += 512 // stride the hash: full float hashing is test-only cost we don't need
            }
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

    val queueLatencyAvgMs = AtomicLong(0) // submit → process start, EMA ×100
    val queueLatencyMaxMs = AtomicLong(0)

    fun snapshot(): Map<String, Long> = linkedMapOf(
        "acquired" to acquired.get(),
        "fresh" to fresh.get(),
        "staleSkipped" to staleSkipped.get(),
        "submitted" to submitted.get(),
        "droppedQueueFull" to droppedQueueFull.get(),
        "droppedNoBuffer" to droppedNoBuffer.get(),
        "integrated" to integrated.get(),
        "failedFrames" to failedFrames.get(),
        "queueLatencyAvgMs" to queueLatencyAvgMs.get(),
        "queueLatencyMaxMs" to queueLatencyMaxMs.get(),
    )

    fun reset() {
        acquired.set(0); fresh.set(0); staleSkipped.set(0); submitted.set(0)
        droppedQueueFull.set(0); droppedNoBuffer.set(0); integrated.set(0); failedFrames.set(0)
        queueLatencyAvgMs.set(0); queueLatencyMaxMs.set(0)
    }
}

/** Per-integrated-frame depth/confidence statistics (worker thread only). */
class DepthStatsAccumulator {
    var frames = 0; var validPixels = 0L; var confGated = 0L
    var incidenceGated = 0L; var edgeDropped = 0L
    var depthSum = 0.0; var depthMax = 0f
    var confSum = 0L

    fun reset() {
        frames = 0; validPixels = 0; confGated = 0; incidenceGated = 0; edgeDropped = 0
        depthSum = 0.0; depthMax = 0f; confSum = 0
    }

    fun toJson(): String {
        val mean = if (validPixels > 0) depthSum / validPixels else 0.0
        val meanStr = java.lang.String.format(java.util.Locale.US, "%.4f", mean)
        return "{\"frames\":$frames,\"validPixels\":$validPixels," +
            "\"confidenceGated\":$confGated,\"incidenceGated\":$incidenceGated," +
            "\"edgeDropped\":$edgeDropped," +
            "\"meanDepthMeters\":$meanStr,\"maxDepthMeters\":$depthMax}"
    }
}

// ── TSDF grid ────────────────────────────────────────────────────────────────

/**
 * TSDF voxel field. Convention: **sdf = t − z** — negative toward the camera
 * (free space), positive behind the measured surface (inside the solid).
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
    }

    val voxels = HashMap<Long, Voxel>()
    val depthStats = DepthStatsAccumulator()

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

    fun reset() {
        voxels.clear()
        minXI = Int.MAX_VALUE; maxXI = Int.MIN_VALUE
        minYI = Int.MAX_VALUE; maxYI = Int.MIN_VALUE
        minZI = Int.MAX_VALUE; maxZI = Int.MIN_VALUE
        depthStats.reset()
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
     * Back-projection (the corrected contract): depth pixel rows are
     * TOP-ORIGIN image coordinates; the ARCore camera frame is +Y up with
     * −Z forward, so image-row Y becomes camera +Y via **(cy − v)**:
     *
     *     dx = (u + 0.5 − cx) / fx
     *     dy = (cy − v − 0.5) / fy      // NOT (v − cy): that mirrors the world
     *     p_cam = (dx·z, dy·z, −z)
     *
     * with intrinsics = camera.textureIntrinsics scaled to the depth image.
     */
    fun integrate(packet: RawFramePacket) {
        val t0 = System.nanoTime()
        val f = packet
        val vs = f.settings.voxelSizeMeters
        val trunc = vs * 2f
        val step = vs * 0.5f
        val s = f.settings

        val intr = f.depthIntrinsics
        val fx = intr.fx; val fy = intr.fy; val cx = intr.cx; val cy = intr.cy

        val w = f.depthWidth; val h = f.depthHeight
        val minMm = (s.minDepthMeters * 1000f).toInt()
        val maxMm = (s.maxDepthMeters * 1000f).toInt()
        val confGate = s.minConfidence > 0 && f.confidence != null
        val confRow = f.confidenceRowStride
        val confBuf = f.confidence?.buffer
        val depthBuf = f.depth.buffer
        val stride = f.depthRowStride

        // Colour mapping table (depth pixel → CPU image pixel), built on the GL
        // thread through Frame.transformCoordinates2d — null → neutral colour.
        val uv = f.depthToCameraPixels
        val yuv = f.cameraYuv

        val p = FloatArray(3)
        var frameValid = 0L
        var frameGated = 0L
        var frameIncGated = 0L
        var frameEdgeDropped = 0L
        var frameDepthSum = 0.0
        var frameDepthMax = 0f
        val vStep = s.depthStepPixels

        try {
            var v = 0
            while (v < h) {
                var u = 0
                while (u < w) {
                    val i = v * stride + u * 2
                    val mm = (depthBuf.get(i).toInt() and 0xFF) or
                        ((depthBuf.get(i + 1).toInt() and 0xFF) shl 8)
                    if (mm < minMm || mm > maxMm) { u += vStep; continue }
                    if (confGate) {
                        val c = confBuf!!.get(v * confRow + u).toInt() and 0xFF
                        if (c < s.minConfidence) { frameGated++; u += vStep; continue }
                    }
                    val z = mm / 1000f
                    // Corrected back-projection: image row (top-origin) → +Y up.
                    val dx = (u + 0.5f - cx) / fx
                    val dy = (cy - v - 0.5f) / fy

                    // Incidence weight from the local depth gradient. Grazing
                    // samples smear into slabs — weight by |cos(ray·normal)|.
                    val wInc: Float
                    val zr = depthAt(f, u + 1, v) ?: depthAt(f, u - 1, v)
                    val zd = depthAt(f, u, v + 1) ?: depthAt(f, u, v - 1)
                    if (zr == null || zd == null ||
                        abs(zr - z) > 0.06f || abs(zd - z) > 0.06f) {
                        // Depth edge — gradient unreliable.
                        if (s.edgePolicy == DepthEdgePolicy.DROP) { frameEdgeDropped++; u += vStep; continue }
                        wInc = 1f
                    } else {
                        val ax = (u + 1.5f - cx) / fx * zr
                        val ay = (cy - v - 0.5f) / fy * zr
                        val az = -zr
                        val bx = (u + 0.5f - cx) / fx * zd
                        val by = (cy - v - 1.5f) / fy * zd
                        val bz = -zd
                        val px = dx * z; val py = dy * z; val pz = -z
                        val e1x = ax - px; val e1y = ay - py; val e1z = az - pz
                        val e2x = bx - px; val e2y = by - py; val e2z = bz - pz
                        var nx = e1y * e2z - e1z * e2y
                        var ny = e1z * e2x - e1x * e2z
                        var nz = e1x * e2y - e1y * e2x
                        val nl = sqrt(nx * nx + ny * ny + nz * nz)
                        if (nl < 1e-9f) {
                            // Degenerate local plane (perfectly flat constant-depth
                            // patch): the best-case surface, head-on to the ray.
                            // The shipped code SKIPPED these pixels, dropping
                            // exactly the cleanest surfaces. Keep, unweighted.
                            wInc = 1f
                        } else {
                            nx /= nl; ny /= nl; nz /= nl
                            val rl = sqrt(dx * dx + dy * dy + 1f)
                            val cosv = abs((nx * dx + ny * dy - nz) / rl)
                            if (s.incidenceEnabled && cosv < s.minIncidenceCos) {
                                frameIncGated++; u += vStep; continue
                            }
                            wInc = if (s.incidenceEnabled) cosv else 1f
                        }
                    }

                    // Colour sample at the surface point (once per pixel) via the
                    // ARCore-provided depth→CPU-image mapping.
                    var r = NEUTRAL_R; var g = NEUTRAL_G; var b = NEUTRAL_B
                    var haveColour = false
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

                    frameValid++
                    frameDepthSum += z
                    if (z > frameDepthMax) frameDepthMax = z

                    // TSDF band along the pixel ray around the measured surface.
                    var t = (z - trunc).coerceAtLeast(0.15f)
                    while (t <= z + trunc) {
                        p[0] = dx * t; p[1] = dy * t; p[2] = -t
                        f.pose.transformPoint(p, 0, p, 0) // in-place → world
                        val sdf: Float
                        if (s.integrationMode == IntegrationMode.VOXEL_CENTER) {
                            sdf = voxelCenterSdf(p, f, fx, fy, cx, cy) ?: (t - z)
                        } else {
                            sdf = t - z
                        }
                        integrateVoxel(p[0], p[1], p[2], vs, sdf, wInc, r, g, b, haveColour)
                        t += step
                    }
                    u += vStep
                }
                v += vStep
            }
            depthStats.frames++
            depthStats.validPixels += frameValid
            depthStats.confGated += frameGated
            depthStats.incidenceGated += frameIncGated
            depthStats.edgeDropped += frameEdgeDropped
            depthStats.depthSum += frameDepthSum
            if (frameDepthMax > depthStats.depthMax) depthStats.depthMax = frameDepthMax
            counters.integrated.incrementAndGet()
        } finally {
            lastIntegrateMs = (System.nanoTime() - t0) / 1e6f
        }
    }

    /**
     * Projective TSDF at a band voxel's CENTRE (ablation mode): transform the
     * centre back into the camera, project with the same (cy − v) convention,
     * and measure depth − centreDepth. Null when the centre projects outside
     * the depth image or the sample is invalid.
     */
    private fun voxelCenterSdf(
        worldPoint: FloatArray,
        packet: RawFramePacket,
        fx: Float, fy: Float, cx: Float, cy: Float,
    ): Float? {
        val cam = FloatArray(3)
        packet.pose.inverseTransformPoint(worldPoint, 0, cam, 0)
        val zc = -cam[2]
        if (zc < 1e-3f) return null
        val up = cx + cam[0] / zc * fx
        val vp = cy - cam[1] / zc * fy // image row (top-origin) from +Y: v = cy − fy·y/z
        val u = up.toInt(); val v = vp.toInt()
        if (u < 0 || v < 0 || u >= packet.depthWidth || v >= packet.depthHeight) return null
        val mm = depthAtMm(packet, u, v) ?: return null
        val z = mm / 1000f
        val sdf = zc - z
        val trunc = packet.settings.voxelSizeMeters * 2f
        return if (abs(sdf) > trunc) null else sdf
    }

    private fun depthAtMm(f: RawFramePacket, u: Int, v: Int): Int? {
        if (u < 0 || v < 0 || u >= f.depthWidth || v >= f.depthHeight) return null
        val i = v * f.depthRowStride + u * 2
        val buf = f.depth.buffer
        return (buf.get(i).toInt() and 0xFF) or ((buf.get(i + 1).toInt() and 0xFF) shl 8)
    }

    private fun depthAt(f: RawFramePacket, u: Int, v: Int): Float? {
        if (u < 0 || v < 0 || u >= f.depthWidth || v >= f.depthHeight) return null
        val mm = depthAtMm(f, u, v) ?: return null
        return if (mm >= f.settings.minDepthMeters * 1000 && mm <= f.settings.maxDepthMeters * 1000) mm / 1000f else null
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

    private fun integrateVoxel(
        x: Float, y: Float, z: Float, vs: Float,
        sdf: Float, wInc: Float, r: Float, g: Float, b: Float, haveColour: Boolean,
    ) {
        if (voxels.size >= settings.hardVoxelCap) {
            capReached = true
            return
        }
        val xi = floor(x / vs).toInt()
        val yi = floor(y / vs).toInt()
        val zi = floor(z / vs).toInt()
        val key = keyFromIndices(xi, yi, zi)
        val v = voxels[key]
        if (v == null) {
            val n = Voxel()
            n.sdf = sdf
            n.weight = wInc.coerceAtLeast(0.5f)
            if (haveColour) blendColor(n, r, g, b, n.weight)
            voxels[key] = n
            if (xi < minXI) minXI = xi; if (xi > maxXI) maxXI = xi
            if (yi < minYI) minYI = yi; if (yi > maxYI) maxYI = yi
            if (zi < minZI) minZI = zi; if (zi > maxZI) maxZI = zi
        } else {
            blendSdf(v, sdf, wInc)
            if (haveColour) blendColor(v, r, g, b, wInc)
        }
    }

    companion object {
        const val NEUTRAL_R = 0.72f
        const val NEUTRAL_G = 0.74f
        const val NEUTRAL_B = 0.78f
    }
}
