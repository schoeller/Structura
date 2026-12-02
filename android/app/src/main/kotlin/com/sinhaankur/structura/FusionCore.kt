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
    /**
     * Weight of depth-DISCONTINUITY pixels (unreliable local gradient) when
     * kept under [DepthEdgePolicy.KEEP]. Discontinuities used to receive the
     * maximum weight (1.0) by default — the least trustworthy observations
     * were the most trusted. They now weigh half a normal observation.
     */
    val edgeWeight: Float = 0.5f,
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
        require(edgeWeight in 1e-3f..1f) { "edgeWeight must be in (0, 1]" }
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
        // Validate every copied length/stride BEFORE the packet can enter the
        // pipeline: a mis-measured copy would otherwise read out of bounds in
        // the worker (or silently fuse padding).
        val depthNeeded = depthRowStride * (depthHeight - 1) + 2 * depthWidth
        require(depthNeeded <= depth.capacityBytes) {
            "depth buffer too small: need $depthNeeded, have ${depth.capacityBytes}"
        }
        confidence?.let {
            val needed = confidenceRowStride * depthHeight
            require(confidenceRowStride >= depthWidth) {
                "confidence rowStride narrower than width"
            }
            require(needed <= it.capacityBytes) {
                "confidence buffer too small: need $needed, have ${it.capacityBytes}"
            }
        }
        cameraYuv?.let { yuv ->
            val h2 = yuv.height / 2
            val yNeeded = yuv.yRowStride * (yuv.height - 1) + yuv.yPixelStride * yuv.width
            val uNeeded = yuv.uRowStride * (h2 - 1) + yuv.uPixelStride * (yuv.width / 2)
            val vNeeded = yuv.vRowStride * (h2 - 1) + yuv.vPixelStride * (yuv.width / 2)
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
    }

    /** Bytes actually holding valid DEPTH16 data (last row may be unpadded). */
    val depthUsedBytes: Int
        get() = depthRowStride * (depthHeight - 1) + 2 * depthWidth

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
        return ok
    }

    /** Set once the packet's buffers go back to the pool — content may change after this. */
    @Volatile var released: Boolean = false
        private set
    private val releasedOnce = AtomicBoolean(false)

    /** Nanosecond submit timestamp, written by the GL thread before enqueue. */
    @Volatile var enqueuedAtNanos: Long = 0L

    /** Session generation this packet belongs to (set by [ScanFusion.submit]);
     *  stale-generation work can never affect a later scan. */
    @Volatile var generation: Int = 0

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

    fun reset() {
        observations = 0; voxelsNew = 0; voxelsRefined = 0; capHits = 0
        rejectedRange = 0; rejectedConfidence = 0; rejectedOutside = 0
        rejectedOverTruncation = 0; projectiveObservations = 0
    }

    fun toJson(): String =
        "{\"observations\":$observations,\"voxelsNew\":$voxelsNew," +
            "\"voxelsRefined\":$voxelsRefined,\"capHits\":$capHits," +
            "\"rejectedRange\":$rejectedRange,\"rejectedConfidence\":$rejectedConfidence," +
            "\"rejectedOutside\":$rejectedOutside," +
            "\"rejectedOverTruncation\":$rejectedOverTruncation," +
            "\"projectiveObservations\":$projectiveObservations}"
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
    val integrationStats = IntegrationStats()

    /** Per-packet dedupe set for VOXEL_CENTER mode: each voxel is integrated
     *  AT MOST ONCE per input packet, so one view can never overweight a voxel
     *  through multiple pixels or ray steps. Worker-confined, reused. */
    private val packetSeen = HashSet<Long>()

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
        integrationStats.reset()
        packetSeen.clear()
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
     *  - [IntegrationMode.VOXEL_CENTER]: enumerate the voxels the ray actually
     *    passes through (3D DDA — cannot skip voxels on off-axis rays), and
     *    evaluate sdf AT THE TRUE VOXEL CENTRE by transforming it world→camera
     *    and projecting into the depth image (projective TSDF). Invalid,
     *    out-of-image and over-truncated centre observations are REJECTED —
     *    there is no t−z fallback in this mode — and each voxel is updated at
     *    most once per packet.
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

    /** Pixel-level gates shared by both modes: returns the camera-space ray
     *  direction (dx, dy) and depth z for a valid pixel, or null with the
     *  reason counted. [frame] accumulators are updated in place. */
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
        if (s.minConfidence > 0) {
            if (conf == null) {
                // Explicit, measurable: gating is configured but this packet
                // carries no confidence image — pixels pass UNGATED and the
                // gap is counted.
                frameNoConf[0]++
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
        // Corrected back-projection: image row (top-origin) → +Y up.
        val dx = (u + 0.5f - cx) / fx
        val dy = (cy - v - 0.5f) / fy

        // Incidence weight from the local depth gradient. Grazing samples smear
        // into slabs — weight by |cos(ray·normal)|.
        val wInc: Float
        // Forward neighbour preferred; fall back to the backward one — and use
        // the ACTUAL coordinates of whichever neighbour provided the depth
        // (the shipped code always computed with the forward pixel's coords).
        var ur = u + 1
        var zr = depthAt(f, s, ur, v)
        if (zr == null) { ur = u - 1; zr = depthAt(f, s, ur, v) }
        var vr = v + 1
        var zd = depthAt(f, s, u, vr)
        if (zd == null) { vr = v - 1; zd = depthAt(f, s, u, vr) }
        if (zr == null || zd == null ||
            abs(zr - z) > 0.06f || abs(zd - z) > 0.06f) {
            // Depth edge — gradient unreliable.
            if (s.edgePolicy == DepthEdgePolicy.DROP) {
                integrationStats.rejectedConfidence++ // counted as a rejection
                frameEdgeDropped[0]++
                return null
            }
            wInc = s.edgeWeight // discontinuities no longer weigh the maximum
        } else {
            val ax = (ur + 0.5f - cx) / fx * zr
            val ay = (cy - v - 0.5f) / fy * zr
            val az = -zr
            val bx = (u + 0.5f - cx) / fx * zd
            val by = (cy - vr - 0.5f) / fy * zd
            val bz = -zd
            val px = dx * z; val py = dy * z; val pz = -z
            val e1x = ax - px; val e1y = ay - py; val e1z = az - pz
            val e2x = bx - px; val e2y = by - py; val e2z = bz - pz
            var nx = e1y * e2z - e1z * e2y
            var ny = e1z * e2x - e1x * e2z
            var nz = e1x * e2y - e1y * e2x
            val nl = sqrt(nx * nx + ny * ny + nz * nz)
            if (nl < 1e-9f) {
                // Degenerate local plane (perfectly flat constant-depth patch):
                // the best-case surface, head-on to the ray. The shipped code
                // SKIPPED these pixels, dropping the cleanest surfaces.
                wInc = 1f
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
        return PixelObservation(dx, dy, z, wInc, r, g, b, haveColour)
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
                        integrateVoxel(p[0], p[1], p[2], vs, t - obs.z, obs.wInc, obs)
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

    /**
     * VOXEL_CENTER — genuine per-frame projective integration.
     *
     * For every valid pixel the ray is walked through the truncation region
     * with a 3D DDA (Amanatides–Woo): it visits EVERY lattice voxel the ray
     * segment passes through, exactly once per ray — off-axis rays cannot skip
     * voxels the way fixed-t stepping could. For each visited voxel the ACTUAL
     * centre ((ix+0.5)·vs, …) is transformed world→camera, projected into the
     * depth image with the established convention (u = cx + x/z·fx,
     * v = cy − y/z·fy), and depth AND confidence are sampled at that pixel.
     * sdf = centreCameraZ − measuredCameraZ; invalid, out-of-image,
     * out-of-range and over-truncated centre observations are REJECTED —
     * there is NO t−z fallback in this mode. Each voxel is integrated at most
     * once per input packet.
     */
    private fun integrateProjective(packet: RawFramePacket, s: CaptureSettings) {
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

        packetSeen.clear()
        val cam = FloatArray(3)
        val world = FloatArray(3)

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

                    // World-space ray: origin = camera translation, direction =
                    // R·(dx, dy, −1) (unnormalised: t is camera-space Z).
                    val dirCam = floatArrayOf(obs.dx, obs.dy, -1f)
                    val dirW = FloatArray(3)
                    packet.pose.rotateVector(dirCam, 0, dirW, 0)
                    val t0 = (obs.z - trunc).coerceAtLeast(0.15f)
                    val t1 = obs.z + trunc

                    // ── 3D DDA (Amanatides–Woo) over the voxel lattice ──
                    world[0] = packet.pose.tx + t0 * dirW[0]
                    world[1] = packet.pose.ty + t0 * dirW[1]
                    world[2] = packet.pose.tz + t0 * dirW[2]
                    var ix = floor(world[0] / vs).toInt()
                    var iy = floor(world[1] / vs).toInt()
                    var iz = floor(world[2] / vs).toInt()
                    val stepX = if (dirW[0] > 0f) 1 else if (dirW[0] < 0f) -1 else 0
                    val stepY = if (dirW[1] > 0f) 1 else if (dirW[1] < 0f) -1 else 0
                    val stepZ = if (dirW[2] > 0f) 1 else if (dirW[2] < 0f) -1 else 0
                    val invX = if (abs(dirW[0]) > 1e-12f) 1f / abs(dirW[0]) else Float.MAX_VALUE
                    val invY = if (abs(dirW[1]) > 1e-12f) 1f / abs(dirW[1]) else Float.MAX_VALUE
                    val invZ = if (abs(dirW[2]) > 1e-12f) 1f / abs(dirW[2]) else Float.MAX_VALUE
                    // Distance along the ray to the first lattice boundary per axis.
                    var tMaxX = if (stepX == 0) Float.MAX_VALUE else
                        ((ix + (if (stepX > 0) 1 else 0)) * vs - world[0]) / dirW[0]
                    var tMaxY = if (stepY == 0) Float.MAX_VALUE else
                        ((iy + (if (stepY > 0) 1 else 0)) * vs - world[1]) / dirW[1]
                    var tMaxZ = if (stepZ == 0) Float.MAX_VALUE else
                        ((iz + (if (stepZ > 0) 1 else 0)) * vs - world[2]) / dirW[2]
                    val tDeltaX = vs * invX
                    val tDeltaY = vs * invY
                    val tDeltaZ = vs * invZ

                    var t = t0
                    // Guard the walk: a ray visits O(band/voxel) voxels; the DDA
                    // step count is bounded by the three axis crossings.
                    var guard = 0
                    while (t <= t1 && guard++ < 512) {
                        // Evaluate the TRUE voxel centre by projective sampling.
                        val cxw = (ix + 0.5f) * vs
                        val cyw = (iy + 0.5f) * vs
                        val czw = (iz + 0.5f) * vs
                        world[0] = cxw; world[1] = cyw; world[2] = czw
                        packet.pose.inverseTransformPoint(world, 0, cam, 0)
                        val zc = -cam[2]
                        if (zc > 1e-3f) {
                            val up = intr.cx + cam[0] / zc * intr.fx
                            val vp = intr.cy - cam[1] / zc * intr.fy
                            val ui = Math.round(up)
                            val vi = Math.round(vp)
                            if (ui in 0 until w && vi in 0 until h) {
                                val mm = depthAtMm(packet, ui, vi)
                                if (mm != null &&
                                    mm >= s.minDepthMeters * 1000f &&
                                    mm <= s.maxDepthMeters * 1000f
                                ) {
                                    val measured = mm / 1000f
                                    val sdf = zc - measured
                                    if (abs(sdf) <= trunc) {
                                        // Confidence is sampled at the PROJECTED
                                        // pixel, not the source pixel.
                                        val conf = packet.confidence
                                        var confOk = true
                                        if (s.minConfidence > 0 && conf != null) {
                                            val c = conf.buffer
                                                .get(vi * packet.confidenceRowStride + ui)
                                                .toInt() and 0xFF
                                            confOk = c >= s.minConfidence
                                        }
                                        if (confOk) {
                                            val key = keyFromIndices(ix, iy, iz)
                                            if (packetSeen.add(key)) {
                                                // at most ONE update per packet
                                                integrateVoxel(
                                                    cxw, cyw, czw, vs, sdf, obs.wInc, obs)
                                                integrationStats.projectiveObservations++
                                            }
                                        } else {
                                            integrationStats.rejectedConfidence++
                                        }
                                    } else {
                                        integrationStats.rejectedOverTruncation++
                                    }
                                } else {
                                    integrationStats.rejectedRange++
                                }
                            } else {
                                integrationStats.rejectedOutside++
                            }
                        } else {
                            integrationStats.rejectedOutside++
                        }

                        // DDA step to the next voxel along the ray.
                        t = minOf(tMaxX, tMaxY, tMaxZ)
                        if (t > t1) break
                        if (tMaxX <= tMaxY && tMaxX <= tMaxZ) {
                            ix += stepX; tMaxX += tDeltaX
                        } else if (tMaxY <= tMaxZ) {
                            iy += stepY; tMaxY += tDeltaY
                        } else {
                            iz += stepZ; tMaxZ += tDeltaZ
                        }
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
        sdf: Float, wInc: Float, obs: PixelObservation,
    ) {
        val xi = floor(x / vs).toInt()
        val yi = floor(y / vs).toInt()
        val zi = floor(z / vs).toInt()
        val key = keyFromIndices(xi, yi, zi)
        val v = voxels[key]
        if (v != null) {
            blendSdf(v, sdf, wInc)
            if (obs.haveColour) blendColor(v, obs.r, obs.g, obs.b, wInc)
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
        if (obs.haveColour) blendColor(n, obs.r, obs.g, obs.b, n.weight)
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
