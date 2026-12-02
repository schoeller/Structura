package com.sinhaankur.structura

import java.io.BufferedInputStream
import java.io.Closeable
import java.io.EOFException
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.io.PushbackInputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/**
 * STM1/STC1 blob encoders — moved out of the Flutter plugin so the fusion
 * engine, the self-test, and the JVM tests can exercise the exact production
 * wire format without loading Android/Flutter classes. Layout is UNCHANGED
 * (see docs/ARCHITECTURE.md) — the Dart [MeshCodec] still decodes these blobs.
 */
object StmCodec {

    /** STM1 mesh blob: magic, vCount, iCount, flags, positions, [normals],
     *  [colors], indices. */
    fun encodeStm1(
        positions: FloatArray,
        normals: FloatArray = FloatArray(0),
        indices: IntArray = IntArray(0),
        colors: ByteArray? = null,
    ): ByteArray {
        val hasNormals = normals.isNotEmpty()
        val hasColors = colors != null && colors.isNotEmpty()
        val flags = (if (hasNormals) 0x1 else 0x0) or (if (hasColors) 0x2 else 0x0)
        val size = 16 + positions.size * 4 + (if (hasNormals) normals.size * 4 else 0) +
            (if (hasColors) colors.size else 0) + indices.size * 4
        val buf = ByteBuffer.allocate(size).order(ByteOrder.LITTLE_ENDIAN)
        buf.putInt(0x53544D31) // 'STM1'
        buf.putInt(positions.size / 3)
        buf.putInt(indices.size)
        buf.putInt(flags)
        for (f in positions) buf.putFloat(f)
        if (hasNormals) for (f in normals) buf.putFloat(f)
        if (hasColors) buf.put(colors)
        for (i in indices) buf.putInt(i)
        return buf.array()
    }

    /** STC1 point-cloud blob: magic, pCount, flags (bit0 = has RGBA colours),
     *  positions, then colours (4 bytes/point, matching MeshCodec.decodeCloud). */
    fun encodeStc1(positions: FloatArray, colors: ByteArray? = null): ByteArray {
        val hasColors = colors != null && colors.isNotEmpty()
        val size = 12 + positions.size * 4 + (if (hasColors) colors.size else 0)
        val buf = ByteBuffer.allocate(size).order(ByteOrder.LITTLE_ENDIAN)
        buf.putInt(0x53544331) // 'STC1'
        buf.putInt(positions.size / 3)
        buf.putInt(if (hasColors) 0x1 else 0x0)
        for (f in positions) buf.putFloat(f)
        if (hasColors) buf.put(colors)
        return buf.array()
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

// ── STR1 frame recording (opt-in, deterministic replay) ─────────────────────

/**
 * STR1 — Structura Telemetry Recording, version 1.
 *
 * An opt-in, exact recording of every ACCEPTED [RawFramePacket] (the same
 * packets the fusion worker integrates, captured at the same decision point),
 * so a session can be replayed through the production ScanFusion bit-for-bit.
 *
 * PRIVACY: an STR1 recording persistently stores FULL-COLOR camera frames
 * (YUV), depth, confidence, device poses, and session metadata. It is opt-in,
 * lives in the app's private storage, is listed/deletable from Diagnostics,
 * and is deleted with its linked scan.
 *
 * Layout (little-endian):
 *   magic u32 'STR1' | version u32 = 1
 *   settings block: length u32, bytes (fixed binary fields)
 *   frames… each: blockLen u32, reserved u32, block bytes, crc32 u64 over the block bytes
 *   footer magic u32 'STR1E'
 *
 * HEALTH: the writer streams to `<final>.partial` and atomically renames to
 * the final `.str1` only after all frames, the footer, flush and close
 * succeed — a bare `.str1` file is therefore always a COMPLETE recording, and
 * a `.partial` file is explicitly salvage-incomplete (readable only through
 * [RecordingReader.ReadMode.RECOVER_INCOMPLETE], never presented as an exact
 * replay oracle).
 */
object Recording {
    const val MAGIC = 0x53545231       // 'STR1'
    const val FOOTER = MAGIC xor 0x45  // 'STR1' ^ 'E'
    const val VERSION = 1
    const val FILE_EXTENSION = ".str1"
    const val PARTIAL_EXTENSION = ".str1.partial"
}

class RecordingStats(
    val framesWritten: AtomicLong = AtomicLong(),
    val bytesWritten: AtomicLong = AtomicLong(),
    val appendFailures: AtomicLong = AtomicLong(),
    val closeFailures: AtomicLong = AtomicLong(),
) {
    val complete: Boolean get() = appendFailures.get() == 0L && closeFailures.get() == 0L

    fun toJson(): String =
        "{\"framesWritten\":${framesWritten.get()},\"bytesWritten\":${bytesWritten.get()}," +
            "\"appendFailures\":${appendFailures.get()},\"closeFailures\":${closeFailures.get()}," +
            "\"complete\":$complete}"
}

class RecordingException(message: String, cause: Throwable? = null) : IOException(message, cause)

class RecordingWriter(
    finalPath: String,
    /** Extra provenance (session/scan linkage, applied recipe) for the sidecar. */
    private val linkJson: String? = null,
) : Closeable {
    private val finalFile = File(finalPath)
    private val partialFile = File(finalPath + Recording.PARTIAL_EXTENSION)
    private val out: FileOutputStream
    private var frames = 0
    private var bytes = 8L // header
    private var closed = false
    val stats = RecordingStats()

    init {
        // Clean stale partial BEFORE opening the stream (a leftover .partial
        // from a dead session is salvage evidence, but THIS writer owns the
        // path now) — and note: property initializers run before init, so the
        // delete MUST precede FileOutputStream, not follow it.
        if (partialFile.exists()) partialFile.delete()
        out = FileOutputStream(partialFile)
        val head = ByteBuffer.allocate(8).order(ByteOrder.LITTLE_ENDIAN)
        head.putInt(Recording.MAGIC)
        head.putInt(Recording.VERSION)
        out.write(head.array())
        out.flush()
    }

    fun writeSettings(settings: CaptureSettings) {
        val b = ByteBuffer.allocate(64 + settings.modeLabel.length * 4)
            .order(ByteOrder.LITTLE_ENDIAN)
        val modeUtf8 = settings.modeLabel.toByteArray(Charsets.UTF_8)
        b.putInt(modeUtf8.size); b.put(modeUtf8)
        b.putFloat(settings.voxelSizeMeters)
        b.putFloat(settings.minDepthMeters)
        b.putFloat(settings.maxDepthMeters)
        b.putFloat(settings.maxWeight)
        b.putInt(settings.hardVoxelCap)
        b.putInt(settings.depthStepPixels)
        b.putInt(settings.minConfidence)
        b.put(if (settings.incidenceEnabled) 1 else 0)
        b.putFloat(settings.minIncidenceCos)
        b.put((if (settings.edgePolicy == DepthEdgePolicy.DROP) 1 else 0).toByte())
        b.put((if (settings.integrationMode == IntegrationMode.VOXEL_CENTER) 1 else 0).toByte())
        val arr = b.array().copyOf(b.position())
        val len = ByteBuffer.allocate(4).order(ByteOrder.LITTLE_ENDIAN).putInt(arr.size).array()
        out.write(len)
        out.write(arr)
        bytes += 4 + arr.size
        out.flush()
    }

    /** Append one accepted packet. Returns the frame CRC (diagnostics). */
    fun append(p: RawFramePacket): Long {
        check(!closed) { "RecordingWriter already closed" }
        try {
            val block = serialize(p)
            val crc = crc32(block)
            val head = ByteBuffer.allocate(8).order(ByteOrder.LITTLE_ENDIAN)
            head.putInt(block.size)
            head.putInt(0) // reserved
            out.write(head.array())
            out.write(block)
            val crcBuf = ByteBuffer.allocate(8).order(ByteOrder.LITTLE_ENDIAN).putLong(crc).array()
            out.write(crcBuf)
            frames++
            bytes += 8 + block.size + 8
            stats.framesWritten.set(frames.toLong())
            stats.bytesWritten.set(bytes)
            return crc
        } catch (t: Throwable) {
            stats.appendFailures.incrementAndGet()
            throw t
        }
    }

    fun frameCount(): Int = frames

    /**
     * Explicit ABORT (cancel/teardown): close the stream WITHOUT renaming —
     * the `.partial` stays on disk as flagged salvage evidence and the sidecar
     * records `complete: false`. Never claim an aborted recording as whole.
     */
    fun abort() {
        if (closed) return
        closed = true
        try { out.close() } catch (_: Throwable) {}
        try { writeMeta(complete = false) } catch (_: Throwable) {}
        FusionLog.i("Recording", "recording aborted at $frames frames (salvage: ${partialFile.name})")
    }

    override fun close() {
        if (closed) return
        closed = true
        try {
            val foot = ByteBuffer.allocate(4).order(ByteOrder.LITTLE_ENDIAN)
            foot.putInt(Recording.FOOTER)
            out.write(foot.array())
            bytes += 4
            out.flush()
            out.fd.sync()
            out.close()
            // The rename IS the health boundary: the final path exists only
            // when every frame, the footer, flush and close succeeded. The
            // target may already exist (re-generated test files, re-used
            // session names) — replace it atomically.
            try {
                java.nio.file.Files.move(
                    partialFile.toPath(),
                    finalFile.toPath(),
                    java.nio.file.StandardCopyOption.REPLACE_EXISTING,
                    java.nio.file.StandardCopyOption.ATOMIC_MOVE)
            } catch (e: java.nio.file.AtomicMoveNotSupportedException) {
                java.nio.file.Files.move(
                    partialFile.toPath(),
                    finalFile.toPath(),
                    java.nio.file.StandardCopyOption.REPLACE_EXISTING)
            }
            writeMeta(complete = true)
        } catch (t: Throwable) {
            stats.closeFailures.incrementAndGet()
            try { out.close() } catch (_: Throwable) {}
            // the .partial stays on disk as explicitly-salvageable evidence
            throw t
        }
    }

    /** Sidecar: health + provenance + linkage for management and disclosure. */
    private fun writeMeta(complete: Boolean) {
        try {
            val meta = StringBuilder("{")
            meta.append("\"complete\":$complete")
            meta.append(",\"frames\":$frames")
            meta.append(",\"bytes\":$bytes")
            meta.append(",\"file\":\"${if (complete) finalFile.name else partialFile.name}\"")
            linkJson?.let { meta.append(",$it") }
            meta.append("}")
            File(finalFile.parent, finalFile.name + ".meta.json")
                .writeText(meta.toString())
        } catch (t: Throwable) {
            FusionLog.e("Recording", "meta write failed: ${t.message}")
        }
    }

    private fun serialize(p: RawFramePacket): ByteArray {
        val est = 160 + p.depthUsedBytes + 64 +
            (p.cameraYuv?.let { it.yRowStride * it.height + it.uRowStride * it.height } ?: 0) +
            (p.depthToCameraPixels?.size ?: 0) * 4
        val b = ByteBuffer.allocate(est + 64).order(ByteOrder.LITTLE_ENDIAN)
        b.putLong(p.packetId)
        b.putLong(p.frameTimestampNanos)
        b.putLong(p.depthTimestampNanos)
        b.putLong(p.cameraTimestampNanos)
        b.putInt(p.trackingState)
        b.putFloat(p.pose.tx); b.putFloat(p.pose.ty); b.putFloat(p.pose.tz)
        b.putFloat(p.pose.qx); b.putFloat(p.pose.qy); b.putFloat(p.pose.qz); b.putFloat(p.pose.qw)
        b.putFloat(p.depthIntrinsics.fx); b.putFloat(p.depthIntrinsics.fy)
        b.putFloat(p.depthIntrinsics.cx); b.putFloat(p.depthIntrinsics.cy)
        b.putInt(p.depthIntrinsics.width); b.putInt(p.depthIntrinsics.height)
        if (p.cpuIntrinsics != null) {
            b.put(1)
            b.putFloat(p.cpuIntrinsics.fx); b.putFloat(p.cpuIntrinsics.fy)
            b.putFloat(p.cpuIntrinsics.cx); b.putFloat(p.cpuIntrinsics.cy)
            b.putInt(p.cpuIntrinsics.width); b.putInt(p.cpuIntrinsics.height)
        } else b.put(0)

        val depthView = p.depth.buffer.duplicate().order(ByteOrder.LITTLE_ENDIAN)
        depthView.position(0); depthView.limit(p.depthUsedBytes)
        b.putInt(p.depthWidth); b.putInt(p.depthHeight); b.putInt(p.depthRowStride)
        b.putInt(p.depthUsedBytes)
        for (i in 0 until p.depthUsedBytes) b.put(depthView.get())

        val conf = p.confidence
        if (conf != null) {
            val confBytes = p.confidenceRowStride * p.depthHeight
            b.put(1); b.putInt(p.confidenceRowStride); b.putInt(confBytes)
            val cv = conf.buffer.duplicate()
            cv.position(0); cv.limit(confBytes)
            for (i in 0 until confBytes) b.put(cv.get())
        } else b.put(0)

        val yuv = p.cameraYuv
        if (yuv != null) {
            val h2 = yuv.height / 2
            val yBytes = yuv.yRowStride * (yuv.height - 1) + yuv.yPixelStride * yuv.width
            val uBytes = yuv.uRowStride * (h2 - 1) + yuv.uPixelStride * (yuv.width / 2)
            val vBytes = yuv.vRowStride * (h2 - 1) + yuv.vPixelStride * (yuv.width / 2)
            b.put(1)
            b.putInt(yuv.width); b.putInt(yuv.height)
            b.putInt(yuv.yRowStride); b.putInt(yuv.uRowStride); b.putInt(yuv.vRowStride)
            b.putInt(yuv.yPixelStride); b.putInt(yuv.uPixelStride); b.putInt(yuv.vPixelStride)
            b.putInt(yBytes); b.putInt(uBytes); b.putInt(vBytes)
            copyInto(b, yuv.y.buffer, yBytes)
            copyInto(b, yuv.u.buffer, uBytes)
            copyInto(b, yuv.v.buffer, vBytes)
        } else b.put(0)

        val uv = p.depthToCameraPixels
        if (uv != null) {
            b.put(1); b.putInt(uv.size)
            for (f in uv) b.putFloat(f)
        } else b.put(0)

        val size = b.position()
        return b.array().copyOf(size)
    }

    private fun copyInto(dst: ByteBuffer, src: ByteBuffer, count: Int) {
        val v = src.duplicate()
        v.position(0); v.limit(count)
        for (i in 0 until count) dst.put(v.get())
    }
}

/** A replay session's fully-materialized contents (tests + self-test). */
class RecordingData(
    val settings: CaptureSettings,
    val packets: List<RawFramePacket>,
    val truncated: Boolean = false,
)

/** Streaming packet source — one packet alive at a time. */
interface RecordingSource : Closeable {
    /** Immutable provenance: the settings recorded in the file. */
    val settings: CaptureSettings
    val framesRead: Int

    /** True when the stream ended without a clean footer (salvaged). */
    val truncated: Boolean

    /** Next packet, or null at end of stream. */
    fun next(): RawFramePacket?

    override fun close()
}

object RecordingReader {

    enum class ReadMode {
        /** Requires a complete recording: clean footer; any truncation is a
         *  typed error. This is the mode an exact replay oracle must use. */
        STRICT,

        /** Explicit salvage of an interrupted recording: returns every
         *  complete frame and flags [RecordingSource.truncated]. Never claim
         *  byte-exactness for a salvaged read. */
        RECOVER_INCOMPLETE,
    }

    /** Sanity bound on one frame block: depth + confidence + full 1080p YUV
     *  stays far below this; anything larger is corruption, and allocating
     *  for it would OOM before we can raise the typed exception. */
    private const val MAX_BLOCK_BYTES = 64_000_000
    private const val MAX_NAME_BYTES = 256

    /** Open a streaming session: integrate and release one packet before the
     *  next is read — replay memory is bounded by grid + current frame. The
     *  header (and provenance settings) is read EAGERLY so callers can
     *  inspect [RecordingSource.settings] before iterating. */
    fun open(path: String, mode: ReadMode = ReadMode.STRICT): RecordingSource =
        RecordingSession(path, mode)

    /** Fully materialize a STRICT recording (tests, self-test). */
    fun read(path: String): RecordingData = collect(open(path, ReadMode.STRICT))

    /** Explicitly salvage an interrupted recording (incomplete frames OK). */
    fun readRecovering(path: String): RecordingData =
        collect(open(path, ReadMode.RECOVER_INCOMPLETE))

    private fun collect(source: RecordingSource): RecordingData {
        source.use { s ->
            val packets = ArrayList<RawFramePacket>()
            while (true) {
                val p = s.next() ?: break
                packets.add(p)
            }
            return RecordingData(s.settings, packets, s.truncated)
        }
    }

    /** Little-endian reader over a (pushback) stream — the format is LE, and
     *  java's DataInputStream is BE. Reads are bounded: the whole file is
     *  NEVER materialized. */
    private class LeReader(val input: PushbackInputStream) {
        private val buf4 = ByteArray(4)
        private val buf8 = ByteArray(8)

        /** DataInputStream-style readFully (plain InputStream has none). */
        private fun readFully(dest: ByteArray) {
            var off = 0
            while (off < dest.size) {
                val n = input.read(dest, off, dest.size - off)
                if (n < 0) throw EOFException("stream ended after $off of ${dest.size} bytes")
                off += n
            }
        }

        fun i32(): Int {
            readFully(buf4)
            return (buf4[0].toInt() and 0xFF) or
                ((buf4[1].toInt() and 0xFF) shl 8) or
                ((buf4[2].toInt() and 0xFF) shl 16) or
                (buf4[3].toInt() shl 24)
        }

        fun i64(): Long {
            readFully(buf8)
            var v = 0L
            for (i in 7 downTo 0) v = (v shl 8) or (buf8[i].toLong() and 0xFF)
            return v
        }

        fun f32(): Float = Float.fromBits(i32())

        fun bytes(n: Int): ByteArray {
            val a = ByteArray(n)
            readFully(a)
            return a
        }

        fun tryBytes(n: Int): ByteArray? = try {
            bytes(n)
        } catch (e: EOFException) {
            null
        }
    }

    private class RecordingSession(
        path: String,
        private val mode: ReadMode,
    ) : RecordingSource {
        private val file = File(path)
        private val input: PushbackInputStream
        private val r: LeReader
        override var settings: CaptureSettings = CaptureSettings()
            private set
        override var framesRead: Int = 0
            private set
        override var truncated: Boolean = false
            private set
        private var cleanFooter = false
        private val closed = AtomicBoolean(false)

        init {
            val stream = try {
                FileInputStream(file)
            } catch (e: java.io.FileNotFoundException) {
                throw RecordingException("recording not found: $path", e)
            }
            input = PushbackInputStream(BufferedInputStream(stream, 1 shl 16), 8)
            r = LeReader(input)
            readHeader() // eager: provenance settings are valid before iterating
        }

        private fun readHeader() {
            val magic = r.i32()
            if (magic != Recording.MAGIC) throw RecordingException("bad magic: 0x${magic.toString(16)}")
            val version = r.i32()
            if (version != Recording.VERSION) throw RecordingException("unsupported version: $version")
            val sLen = r.i32()
            if (sLen <= 0 || sLen > MAX_BLOCK_BYTES) throw RecordingException("corrupt settings block length $sLen")
            val s = LeReader(PushbackInputStream(java.io.ByteArrayInputStream(r.bytes(sLen)), 8))
            val modeLen = s.i32()
            if (modeLen <= 0 || modeLen > MAX_NAME_BYTES) throw RecordingException("corrupt mode name length $modeLen")
            val mode = String(s.bytes(modeLen), Charsets.UTF_8)
            val voxel = s.f32(); val minD = s.f32(); val maxD = s.f32(); val maxW = s.f32()
            val cap = s.i32(); val step = s.i32(); val minConf = s.i32()
            val incidence = s.bytes(1)[0] == 1.toByte(); val minCos = s.f32()
            val edgeDrop = s.bytes(1)[0] == 1.toByte(); val voxelCenter = s.bytes(1)[0] == 1.toByte()
            settings = CaptureSettings(
                modeLabel = mode,
                voxelSizeMeters = voxel,
                minDepthMeters = minD,
                maxDepthMeters = maxD,
                maxWeight = maxW,
                hardVoxelCap = cap,
                depthStepPixels = step,
                minConfidence = minConf,
                incidenceEnabled = incidence,
                minIncidenceCos = minCos,
                edgePolicy = if (edgeDrop) DepthEdgePolicy.DROP else DepthEdgePolicy.KEEP,
                integrationMode = if (voxelCenter) IntegrationMode.VOXEL_CENTER else IntegrationMode.RAY_BAND,
            )
        }

        override fun next(): RawFramePacket? {
            if (closed.get()) throw RecordingException("recording session closed")
            if (cleanFooter || truncated) return null

            val blockLen = try {
                r.i32()
            } catch (e: EOFException) {
                return endOfStream()
            }
            r.i32() // reserved
            if (blockLen <= 0 || blockLen > MAX_BLOCK_BYTES) {
                throw RecordingException("corrupt frame block length $blockLen")
            }
            val block = try {
                r.bytes(blockLen)
            } catch (e: EOFException) {
                return endOfStreamMidFrame(blockLen)
            }
            val storedCrc = try {
                r.i64()
            } catch (e: EOFException) {
                return endOfStreamMidFrame(blockLen)
            }
            if (storedCrc != crc32(block)) {
                throw RecordingException("frame $framesRead CRC mismatch")
            }
            val packet = deserialize(block, framesRead + 1L, settings)
            framesRead++

            // Footer? Exactly 4 bytes may follow the final frame. When the
            // peek hits EOF the CURRENT frame is still complete (block + valid
            // CRC) — return it flagged; never discard the last frame.
            val foot = r.tryBytes(4)
            if (foot == null) {
                truncated = true
                if (mode == ReadMode.STRICT) {
                    throw RecordingException(
                        "recording ends without a clean footer after $framesRead frames — truncated?")
                }
                return packet
            }
            val footVal = (foot[0].toInt() and 0xFF) or
                ((foot[1].toInt() and 0xFF) shl 8) or
                ((foot[2].toInt() and 0xFF) shl 16) or
                (foot[3].toInt() shl 24)
            if (footVal == Recording.FOOTER) {
                cleanFooter = true
            } else {
                input.unread(foot) // part of the next frame header — push back
            }
            return packet
        }

        private fun endOfStream(): RawFramePacket? {
            truncated = !cleanFooter
            if (truncated && mode == ReadMode.STRICT) {
                throw RecordingException(
                    "recording ends without a clean footer after $framesRead frames — truncated?")
            }
            return null
        }

        private fun endOfStreamMidFrame(expected: Int): RawFramePacket? {
            truncated = true
            if (mode == ReadMode.STRICT) {
                throw RecordingException(
                    "truncated mid-frame after $framesRead complete frames (expected $expected bytes)")
            }
            return null
        }

        override fun close() {
            if (!closed.compareAndSet(false, true)) return
            try {
                input.close()
            } catch (_: Throwable) {
            }
        }
    }

    private fun deserialize(block: ByteArray, fallbackId: Long, settings: CaptureSettings): RawFramePacket {
        val b = LeReader(PushbackInputStream(java.io.ByteArrayInputStream(block), 8))
        val packetId = b.i64()
        val frameTs = b.i64()
        val depthTs = b.i64()
        val camTs = b.i64()
        val tracking = b.i32()
        val pose = FramePose(b.f32(), b.f32(), b.f32(), b.f32(), b.f32(), b.f32(), b.f32())
        val fx = b.f32(); val fy = b.f32(); val cx = b.f32(); val cy = b.f32()
        val iw = b.i32(); val ih = b.i32()
        val depthIntr = Intrinsics(fx, fy, cx, cy, iw, ih)
        val cpu = if (b.bytes(1)[0] == 1.toByte()) {
            Intrinsics(b.f32(), b.f32(), b.f32(), b.f32(), b.i32(), b.i32())
        } else null
        val w = b.i32(); val h = b.i32(); val stride = b.i32(); val depthLen = b.i32()
        if (depthLen <= 0 || depthLen > MAX_BLOCK_BYTES) throw RecordingException("corrupt depth length $depthLen")
        val depth = PooledBuffer.allocate(depthLen)
        depth.buffer.put(b.bytes(depthLen)); depth.buffer.flip()
        val conf = if (b.bytes(1)[0] == 1.toByte()) {
            val confRow = b.i32(); val confLen = b.i32()
            if (confLen <= 0 || confLen > MAX_BLOCK_BYTES) throw RecordingException("corrupt confidence length $confLen")
            val pb = PooledBuffer.allocate(confLen)
            pb.buffer.put(b.bytes(confLen)); pb.buffer.flip()
            Pair(pb, confRow)
        } else null
        val yuv = if (b.bytes(1)[0] == 1.toByte()) {
            val yw = b.i32(); val yh = b.i32()
            val yRow = b.i32(); val uRow = b.i32(); val vRow = b.i32()
            val yPix = b.i32(); val uPix = b.i32(); val vPix = b.i32()
            val yLen = b.i32(); val uLen = b.i32(); val vLen = b.i32()
            fun plane(len: Int): PooledBuffer {
                if (len <= 0 || len > MAX_BLOCK_BYTES) throw RecordingException("corrupt plane length $len")
                val pb = PooledBuffer.allocate(len)
                pb.buffer.put(b.bytes(len)); pb.buffer.flip()
                return pb
            }
            val y = plane(yLen); val u = plane(uLen); val v = plane(vLen)
            CameraYuvPlanes(y, u, v, yw, yh, yRow, uRow, vRow, yPix, uPix, vPix)
        } else null
        val uv = if (b.bytes(1)[0] == 1.toByte()) {
            val len = b.i32()
            if (len < 0 || len > MAX_BLOCK_BYTES / 4) throw RecordingException("corrupt uv length $len")
            FloatArray(len) { b.f32() }
        } else null
        return RawFramePacket(
            packetId = if (packetId != 0L) packetId else fallbackId,
            frameTimestampNanos = frameTs,
            depthTimestampNanos = depthTs,
            cameraTimestampNanos = camTs,
            trackingState = tracking,
            pose = pose,
            depthIntrinsics = depthIntr,
            cpuIntrinsics = cpu,
            depth = depth,
            depthWidth = w,
            depthHeight = h,
            depthRowStride = stride,
            confidence = conf?.first,
            confidenceRowStride = conf?.second ?: 0,
            cameraYuv = yuv,
            depthToCameraPixels = uv,
            settings = settings,
        )
    }
}
