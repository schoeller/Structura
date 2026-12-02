package com.sinhaankur.structura

import java.io.Closeable
import java.io.EOFException
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.nio.ByteBuffer
import java.nio.ByteOrder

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

// ── STR1 frame recording (opt-in, deterministic replay) ─────────────────────

/**
 * STR1 — Structura Telemetry Recording, version 1.
 *
 * An opt-in, exact recording of every ACCEPTED [RawFramePacket] (the same
 * packets the fusion worker integrates, captured at the same decision point),
 * so a session can be replayed through the production ScanFusion bit-for-bit.
 *
 * Layout (little-endian):
 *   magic u32 'STR1' | version u32 = 1
 *   settings block: length u32, bytes (fixed binary fields + JSON for humans)
 *   frames… each: blockLen u32, block bytes, crc32 u64 over the block bytes
 *   footer magic u32 'STR1E'
 *
 * Per-frame block:
 *   packetId u64 | frameTs i64 | depthTs i64 | cameraTs i64 | tracking i32
 *   pose 7 f32 | depthIntrinsics 6 f32
 *   hasCpuIntrinsics u8 [6 f32]
 *   depthW i32 depthH i32 depthRowStride i32 depthLen u32 depthBytes
 *   hasConfidence u8 [confRowStride i32 confLen u32 confBytes]
 *   hasYuv u8 [w i32 h i32 yRow uRow vRow yPix uPix vPix i32 ×7,
 *              yLen uLen vLen u32 ×3, bytes ×3]
 *   hasUvGrid u8 [len u32, f32 × len]
 *
 * ARCore MP4 recording/playback is a different tool (acquisition debugging);
 * it is intentionally NOT this format — STR1 is the deterministic geometry
 * input, the MP4 is not.
 */
object Recording {
    const val MAGIC = 0x53545231       // 'STR1'
    const val FOOTER = MAGIC xor 0x45  // 'STR1' ^ 'E'
    const val VERSION = 1
    const val FILE_EXTENSION = ".str1"
}

class RecordingWriter(path: String) : Closeable {
    private val out = FileOutputStream(File(path))
    private var frames = 0
    private var closed = false

    init {
        val head = ByteBuffer.allocate(8).order(ByteOrder.LITTLE_ENDIAN)
        head.putInt(Recording.MAGIC)
        head.putInt(Recording.VERSION)
        out.write(head.array())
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
        // Slice to the USED prefix — writing the whole backing array would pad
        // the file with zeros (and shift every later offset).
        val arr = b.array().copyOf(b.position())
        val len = ByteBuffer.allocate(4).order(ByteOrder.LITTLE_ENDIAN).putInt(arr.size).array()
        out.write(len)
        out.write(arr)
    }

    /** Append one accepted packet. Returns the frame CRC (diagnostics). */
    fun append(p: RawFramePacket): Long {
        check(!closed) { "RecordingWriter already closed" }
        val block = serialize(p)
        val crc = crc32(block)
        val head = ByteBuffer.allocate(8).order(ByteOrder.LITTLE_ENDIAN)
        head.putInt(block.size)
        head.putInt(0) // reserved, keeps 8-byte alignment in the file header math
        out.write(head.array())
        out.write(block)
        val crcBuf = ByteBuffer.allocate(8).order(ByteOrder.LITTLE_ENDIAN).putLong(crc).array()
        out.write(crcBuf)
        frames++
        out.flush()
        return crc
    }

    fun frameCount(): Int = frames

    override fun close() {
        if (closed) return
        closed = true
        val foot = ByteBuffer.allocate(4).order(ByteOrder.LITTLE_ENDIAN)
        foot.putInt(Recording.FOOTER)
        out.write(foot.array())
        out.close()
        FusionLog.i(TAG, "recording closed: $frames frames")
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

    companion object {
        private const val TAG = "Recording"
    }
}

class RecordingException(message: String, cause: Throwable? = null) : IOException(message, cause)

/** A replay session's decoded contents: settings + packets with OWNED buffers. */
class RecordingData(
    val settings: CaptureSettings,
    val packets: List<RawFramePacket>,
) {
    fun release() {
        // Replay packets own fresh buffers (not pooled) — nothing to return.
    }
}

object RecordingReader {
    /** Read + verify a recording. Throws [RecordingException] on any mismatch. */
    fun read(path: String): RecordingData {
        val f = File(path)
        if (!f.exists()) throw RecordingException("recording not found: $path")
        val input = FileInputStream(f).use { it.readBytes() }
        val b = ByteBuffer.wrap(input).order(ByteOrder.LITTLE_ENDIAN)
        try {
            val magic = b.int
            if (magic != Recording.MAGIC) throw RecordingException("bad magic: 0x${magic.toString(16)}")
            val version = b.int
            if (version != Recording.VERSION) throw RecordingException("unsupported version: $version")

            // settings block
            val sLen = b.int
            val sArr = ByteArray(sLen); b.get(sArr)
            val s = ByteBuffer.wrap(sArr).order(ByteOrder.LITTLE_ENDIAN)
            val modeLen = s.int
            val modeArr = ByteArray(modeLen); s.get(modeArr)
            val mode = String(modeArr, Charsets.UTF_8)
            val voxel = s.float; val minD = s.float; val maxD = s.float; val maxW = s.float
            val cap = s.int; val step = s.int; val minConf = s.int
            val incidence = s.get() == 1.toByte(); val minCos = s.float
            val edgeDrop = s.get() == 1.toByte(); val voxelCenter = s.get() == 1.toByte()
            val settings = CaptureSettings(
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

            val packets = ArrayList<RawFramePacket>()
            var nextId = 1L
            while (true) {
                if (b.remaining() < 4) break
                val blockLen = b.int
                if (b.remaining() < 4) break
                b.int // reserved
                if (blockLen <= 0 || blockLen > b.remaining() - 8) {
                    throw RecordingException("corrupt frame block length $blockLen")
                }
                val block = ByteArray(blockLen); b.get(block)
                if (b.remaining() < 8) throw RecordingException("truncated frame CRC")
                val storedCrc = b.long
                val actual = crc32(block)
                if (storedCrc != actual) {
                    throw RecordingException("frame ${packets.size} CRC mismatch (stored $storedCrc, actual $actual)")
                }
                packets.add(deserialize(block, nextId++, settings))
            }
            if (packets.isEmpty()) throw RecordingException("recording contains no frames")
            return RecordingData(settings, packets)
        } catch (e: RecordingException) {
            throw e
        } catch (e: Exception) {
            throw RecordingException("malformed recording: ${e.javaClass.simpleName}: ${e.message}", e)
        } finally {
            if (b.remaining() >= 4) {
                val foot = ByteBuffer.wrap(input, input.size - 4, 4).order(ByteOrder.LITTLE_ENDIAN).int
                if (foot != Recording.FOOTER) {
                    FusionLog.w(TAG, "recording missing clean footer (truncated?): $path")
                }
            }
        }
    }

    private const val TAG = "Recording"

    private fun deserialize(block: ByteArray, fallbackId: Long, settings: CaptureSettings): RawFramePacket {
        val b = ByteBuffer.wrap(block).order(ByteOrder.LITTLE_ENDIAN)
        val packetId = b.long
        val frameTs = b.long
        val depthTs = b.long
        val camTs = b.long
        val tracking = b.int
        val pose = FramePose(b.float, b.float, b.float, b.float, b.float, b.float, b.float)
        val fx = b.float; val fy = b.float; val cx = b.float; val cy = b.float
        val iw = b.int; val ih = b.int
        val depthIntr = Intrinsics(fx, fy, cx, cy, iw, ih)
        val cpu = if (b.get() == 1.toByte()) {
            val c = Intrinsics(b.float, b.float, b.float, b.float, b.int, b.int)
            c
        } else null
        val w = b.int; val h = b.int; val stride = b.int; val depthLen = b.int
        val depthArr = ByteArray(depthLen); b.get(depthArr)
        val depth = PooledBuffer.allocate(depthLen)
        depth.buffer.put(depthArr); depth.buffer.flip()
        val conf = if (b.get() == 1.toByte()) {
            val confRow = b.int; val confLen = b.int
            val arr = ByteArray(confLen); b.get(arr)
            val pb = PooledBuffer.allocate(confLen)
            pb.buffer.put(arr); pb.buffer.flip()
            Pair(pb, confRow)
        } else null
        val yuv = if (b.get() == 1.toByte()) {
            val yw = b.int; val yh = b.int
            val yRow = b.int; val uRow = b.int; val vRow = b.int
            val yPix = b.int; val uPix = b.int; val vPix = b.int
            val yLen = b.int; val uLen = b.int; val vLen = b.int
            val y = PooledBuffer.allocate(yLen); copyFrom(b, y.buffer, yLen)
            val u = PooledBuffer.allocate(uLen); copyFrom(b, u.buffer, uLen)
            val v = PooledBuffer.allocate(vLen); copyFrom(b, v.buffer, vLen)
            CameraYuvPlanes(y, u, v, yw, yh, yRow, uRow, vRow, yPix, uPix, vPix)
        } else null
        val uv = if (b.get() == 1.toByte()) {
            val len = b.int
            val arr = FloatArray(len)
            for (i in 0 until len) arr[i] = b.float
            arr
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

    private fun copyFrom(src: ByteBuffer, dst: ByteBuffer, count: Int) {
        val arr = ByteArray(count)
        src.get(arr)
        dst.put(arr); dst.flip()
    }
}
