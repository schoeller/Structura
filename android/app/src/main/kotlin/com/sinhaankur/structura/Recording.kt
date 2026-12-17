package com.sinhaankur.structura

import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.ByteArrayOutputStream
import java.io.Closeable
import java.io.EOFException
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.io.OutputStream
import java.io.PushbackInputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/**
 * STM1/STC1 blob encoders — shared by live capture, replay, and the JVM tests.
 */
object StmCodec {
    fun encodeStm1(
        positions: FloatArray,
        normals: FloatArray = FloatArray(0),
        indices: IntArray = IntArray(0),
        colors: ByteArray? = null,
    ): ByteArray {
        require(positions.size % 3 == 0)
        require(normals.isEmpty() || normals.size == positions.size)
        require(colors == null || colors.isEmpty() || colors.size == positions.size / 3 * 4)
        val hasNormals = normals.isNotEmpty()
        val hasColors = colors != null && colors.isNotEmpty()
        val flags = (if (hasNormals) 0x1 else 0x0) or (if (hasColors) 0x2 else 0x0)
        val size = 16 + positions.size * 4 + (if (hasNormals) normals.size * 4 else 0) +
            (if (hasColors) colors.size else 0) + indices.size * 4
        val buf = ByteBuffer.allocate(size).order(ByteOrder.LITTLE_ENDIAN)
        buf.putInt(0x53544D31)
        buf.putInt(positions.size / 3)
        buf.putInt(indices.size)
        buf.putInt(flags)
        for (f in positions) buf.putFloat(f)
        if (hasNormals) for (f in normals) buf.putFloat(f)
        if (hasColors) buf.put(colors)
        for (i in indices) buf.putInt(i)
        return buf.array()
    }

    /** STC1 cloud blob (contract section 2): `u32` magic, `u32` point count,
     *  `u32` flags, then the sections in the order positions, colours,
     *  confidence, sample count, classification — little-endian throughout.
     *  Android writes `0x1 | 0x4` (colours + sample count); a section is
     *  written only when its array is present and the cloud holds at least
     *  one point. */
    fun encodeStc1(
        positions: FloatArray,
        colors: ByteArray? = null,
        samples: IntArray? = null,
    ): ByteArray {
        require(positions.size % 3 == 0)
        require(colors == null || colors.isEmpty() || colors.size == positions.size / 3 * 4)
        require(samples == null || samples.isEmpty() || samples.size == positions.size / 3)
        val hasColors = colors != null && colors.isNotEmpty()
        val hasSamples = samples != null && samples.isNotEmpty()
        val flags = (if (hasColors) 0x1 else 0x0) or (if (hasSamples) 0x4 else 0x0)
        val size = 12 + positions.size * 4 + (if (hasColors) colors.size else 0) +
            (if (hasSamples) samples.size * 4 else 0)
        val buf = ByteBuffer.allocate(size).order(ByteOrder.LITTLE_ENDIAN)
        buf.putInt(0x53544331)
        buf.putInt(positions.size / 3)
        buf.putInt(flags)
        for (f in positions) buf.putFloat(f)
        if (hasColors) buf.put(colors)
        if (hasSamples) for (s in samples) buf.putInt(s)
        return buf.array()
    }
}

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

/** Version 1 is the legacy settings layout. Version 2 includes every setting.
 *  Version 3 appends the LIVE VECTORIZE snapshot cadence (`liveSnapshotFrames`);
 *  older recordings read as the default cadence, and the reader still accepts
 *  every older version. Version 4 appends the seven fusion gate settings a
 *  replay needs to reproduce the capture (`edgeThresholdRelative`,
 *  `edgeThresholdMinMeters`, `missingConfidenceWeight`,
 *  `rejectStalePoseDepthPairs`, `confidenceMode`, `confidenceSoftExponent`,
 *  `confidenceSoftFloor`); older recordings read them as today's defaults.
 *  Version 5 appends the four distance-weight settings (`distanceWeightEnabled`,
 *  `distanceWeightStartMeters`, `distanceWeightEndMeters`,
 *  `distanceWeightFloor`, +13 bytes); older recordings read the band as
 *  today's defaults with the weight OFF — those captures ran at full weight.
 *  A weight that reads OFF with a band that cannot pass `CaptureSettings`
 *  (start > 0, end >= start, floor in 0..1) reads the band as today's
 *  defaults too: an OFF weight never looks at its band, and contract
 *  section 4 leaves what "off" means to Android's reader (the iPhone writer
 *  of the contract round records OFF with a zero band).
 *  Android writes version 5 from this branch on; the iPhone writer stays at
 *  version 4.
 *  Version 6 (contract "points are the scan" 4a/4b) appends, per FRAME, three
 *  optional sections behind flag bytes after the depth-to-camera table —
 *  light (52 bytes), pose correction (52 bytes), second depth (32 bytes +
 *  data) — and, after the binary settings block, a UTF-8 JSON object of the
 *  effective capture settings (`i32` byte length + bytes). Older recordings
 *  read exactly as before: the three sections default to absent and the
 *  header JSON to null. The live writer emits `hasPoseFix = 0` until Android
 *  has a floor estimate per frame (contract section 7). */
object Recording {
    const val MAGIC = 0x53545231
    const val FOOTER = MAGIC xor 0x45
    const val VERSION = 6
    const val VERSION_2 = 2
    const val VERSION_3 = 3
    const val VERSION_4 = 4
    const val VERSION_5 = 5
    const val VERSION_6 = 6
    const val LEGACY_VERSION = 1
    const val FILE_EXTENSION = ".str1"
    const val PARTIAL_EXTENSION = ".partial"

    /**
     * Minimum interval (ms) between durable-media syncs while a recording is
     * OPEN — a real 60 s room scan recorded `fd.sync()` per frame at
     * ~1.5 s/frame (recordMsAvg 1494 ms), starving the fusion worker. Frames
     * now land in a buffered stream and reach durable storage at most once per
     * this interval, plus ALWAYS at [RecordingWriter.close] before the atomic
     * rename. Crash-safety trade-off (honest contract): if the process is
     * killed mid-recording, up to the last interval of frames may be lost —
     * the `.partial` salvage path still recovers every byte that reached the
     * filesystem, and a CLOSED recording is always fully durable.
     */
    const val recordingSyncIntervalMs = 5000L
}

/**
 * The STR1 v6 header JSON (contract 4b), reduced to the keys Android reads
 * back into a replay: `voxelCap` (int), `confidenceMode` ("HARD" or "SOFT"),
 * `poseCorrection` (bool). A reader ignores KEYS (and unparsable values) it
 * does not know, so a null field means "absent or unparsable" and the replay
 * keeps the file's binary settings for it — with one exception, review
 * finding F-2: a `voxelCap` of 0 or less and an unknown `confidenceMode` are
 * kept (raw) so the replay can REFUSE them with the same typed error the
 * argument path uses, before any frame integrates (see
 * [RecordingHeader.replayRefusal]). The JSON is one FLAT object of numbers,
 * booleans and quoted strings — the only shape any writer produces
 * ([CaptureSettings.toJson] on Android, the contract's fixed key set on iOS)
 * — parsed here without a JSON library so the JVM reader stays dependency-free.
 */
class RecordingHeader(
    val voxelCap: Int?,
    val confidenceMode: ConfidenceMode?,
    /** The raw string of an unknown `confidenceMode`; null when the value is
     *  absent or a known HARD/SOFT (the replay refuses the unknown ones). */
    val confidenceModeRaw: String?,
    val poseCorrection: Boolean?,
    /** The exact bytes the file carried, for provenance and diagnostics. */
    val rawJson: String,
) {
    /**
     * The replay's typed refusal for this header (review F-2), or null when
     * the replay may apply it. One value, two entry paths (replay argument
     * and header default), one behaviour: the message is exactly the error
     * the argument path refuses with (plugin `replayRecording`: `voxelCap`
     * above 0, `confidenceMode` HARD/SOFT).
     */
    val replayRefusal: String?
        get() {
            val cap = voxelCap
            if (cap != null && cap <= 0) return "voxelCap must be an integer above 0: $cap"
            val raw = confidenceModeRaw
            if (raw != null) return "unknown confidenceMode: $raw (use HARD or SOFT)"
            return null
        }

    companion object {
        /** Index of the first UNESCAPED '"' at/after [from], or -1. A '\'
         *  skips itself and the next character (the escape pair), so a quote
         *  inside a JSON string — `\"` — can no longer end the scan early
         *  (review finding F-5: the old `indexOf('"')` cut a value like
         *  `say \"hi\"` in half and misparsed everything behind the cut). */
        private fun closingQuote(json: String, from: Int): Int {
            var i = from
            while (i < json.length) {
                when (json[i]) {
                    '\\' -> i += 2
                    '"' -> return i
                    else -> i++
                }
            }
            return -1
        }

        fun parse(json: String): RecordingHeader {
            var voxelCap: Int? = null
            var confidenceMode: ConfidenceMode? = null
            var confidenceModeRaw: String? = null
            var poseCorrection: Boolean? = null
            var i = 0
            while (i < json.length) {
                val c = json[i]
                if (c != '"') { i++; continue }
                val keyEnd = closingQuote(json, i + 1)
                if (keyEnd < 0) break
                val key = json.substring(i + 1, keyEnd)
                val colon = json.indexOf(':', keyEnd + 1)
                if (colon < 0) break
                var j = colon + 1
                while (j < json.length && (json[j] == ' ' || json[j] == '\t')) j++
                if (j >= json.length) break
                if (json[j] == '"') {
                    // String value: read to the closing (unescaped) quote.
                    val vEnd = closingQuote(json, j + 1)
                    if (vEnd < 0) break
                    val value = json.substring(j + 1, vEnd)
                    if (key == "confidenceMode") {
                        confidenceMode = try {
                            ConfidenceMode.valueOf(value)
                        } catch (_: IllegalArgumentException) {
                            confidenceModeRaw = value // F-2: kept for the replay's refusal
                            FusionLog.w("Recording", "header confidenceMode '$value' unknown — refused at replay")
                            null
                        }
                    }
                    i = vEnd + 1
                } else {
                    // Bare value: ends at the next comma or closing brace.
                    var end = j
                    while (end < json.length && json[end] != ',' && json[end] != '}') end++
                    val value = json.substring(j, end).trim()
                    when (key) {
                        "voxelCap" -> {
                            voxelCap = value.toIntOrNull()
                            if (voxelCap == null) {
                                FusionLog.w("Recording", "header voxelCap '$value' unparsable — ignored")
                            }
                        }
                        // F-5: ONLY the two JSON literals parse — the old
                        // `value == "true"` turned any other bare value
                        // ("1", "TRUE") silently into FALSE, the opposite
                        // of what the file said.
                        "poseCorrection" -> when (value) {
                            "true" -> poseCorrection = true
                            "false" -> poseCorrection = false
                            else -> {
                                poseCorrection = null
                                FusionLog.w(
                                    "Recording",
                                    "header poseCorrection '$value' unparsable — ignored")
                            }
                        }
                    }
                    i = end
                }
            }
            return RecordingHeader(voxelCap, confidenceMode, confidenceModeRaw, poseCorrection, json)
        }
    }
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

/** Private seam for exercising real stream failure handling without a flaky OS fault. */
fun interface RecordingStreamFactory {
    fun open(file: File): OutputStream
}

private val defaultRecordingStreamFactory = RecordingStreamFactory { FileOutputStream(it) }

/** Buffered-writer size for recording appends (bytes): a real frame block is
 *  ~0.1–0.5 MB (depth + confidence + YUV), so 1 MiB holds at least one frame
 *  and turns a whole frame append into memory copies between syscalls. */
private const val RECORDING_BUFFER_BYTES = 1 shl 20

/**
 * Durable-media flush seam: forces everything already WRITTEN to the
 * recording's stream toward physical storage. Production uses the backing
 * FileOutputStream's `fd.sync()`; JVM tests inject a counting hook so the
 * sync POLICY is testable without a real filesystem.
 */
fun interface RecordingSync {
    fun sync()
}

/**
 * A complete STR2 is an exact record of all packets accepted for fusion. Any
 * append or finalization failure leaves only a `.partial` salvage artifact.
 *
 * DURABILITY CONTRACT (deliberately weakened for speed, honestly labelled):
 * frames are written into a buffered stream and reach durable storage at most
 * once every [Recording.recordingSyncIntervalMs] — plus ALWAYS at [close],
 * before the atomic rename, so a successfully CLOSED recording is complete
 * and durable. If the process is KILLED mid-recording, up to the last sync
 * interval of frames may be lost from the `.partial` file; the existing
 * salvage reader recovers whatever reached the filesystem.
 */
class RecordingWriter(
    finalPath: String,
    private val linkJson: String? = null,
    private val streamFactory: RecordingStreamFactory = defaultRecordingStreamFactory,
    /** Injectable durable-flush hook; default is the FileOutputStream fd. */
    private val syncHook: RecordingSync? = null,
    /** Minimum interval between mid-recording syncs (see the Recording constant). */
    private val syncIntervalMs: Long = Recording.recordingSyncIntervalMs,
    /** Millisecond clock for the sync cadence (injectable for tests). */
    private val clockMs: () -> Long = { System.nanoTime() / 1_000_000L },
) : Closeable {
    private val finalFile = File(finalPath)
    private val partialFile = File(finalPath + Recording.PARTIAL_EXTENSION)
    private val rawOut: OutputStream
    /** Frames land in a buffer: the per-append cost is a memory copy, not a syscall storm. */
    private val out: OutputStream
    private var frames = 0
    private var bytes = 8L
    private var settingsWritten = false
    private var closed = false
    /** A write failed mid-recording (a torn block). Every later [append]
     *  refuses without writing: frames appended behind a tear would be
     *  unreadable to the salvage reader, which stops at the tear. */
    private var failed = false
    /** Clock reading of the last durable sync — initialized at open, so the
     *  first periodic sync happens ~one interval after recording starts. */
    private var lastSyncMs = 0L
    val stats = RecordingStats()

    init {
        // A stale target must never survive as evidence for this new session.
        if (finalFile.exists() && !finalFile.delete()) {
            throw IOException("cannot replace existing recording: $finalPath")
        }
        if (partialFile.exists()) partialFile.delete()
        rawOut = streamFactory.open(partialFile)
        out = BufferedOutputStream(rawOut, RECORDING_BUFFER_BYTES)
        lastSyncMs = clockMs()
        try {
            val head = ByteBuffer.allocate(8).order(ByteOrder.LITTLE_ENDIAN)
            head.putInt(Recording.MAGIC)
            head.putInt(Recording.VERSION)
            out.write(head.array())
            out.flush()
            stats.bytesWritten.set(bytes)
        } catch (t: Throwable) {
            stats.appendFailures.incrementAndGet()
            try { out.close() } catch (_: Throwable) {}
            throw t
        }
    }

    /** Flush buffered bytes to the OS and force them toward durable storage. */
    private fun durableSync() {
        out.flush()
        try {
            (syncHook ?: defaultSync)?.sync()
        } finally {
            lastSyncMs = clockMs()
        }
    }

    /** Lazily resolved: the backing FileOutputStream's fd.sync(), when there is one. */
    private val defaultSync: RecordingSync? get() =
        (rawOut as? FileOutputStream)?.fd?.let { fd -> RecordingSync { fd.sync() } }

    /** Mid-recording sync policy: at most one durable flush per interval. */
    private fun maybeSync() {
        if (syncIntervalMs <= 0L) return
        if (clockMs() - lastSyncMs >= syncIntervalMs) durableSync()
    }

    fun writeSettings(settings: CaptureSettings) {
        if (closed) throw IOException("RecordingWriter already closed")
        if (settingsWritten || frames != 0) throw IOException("recording settings already written")
        try {
            val modeUtf8 = settings.modeLabel.toByteArray(Charsets.UTF_8)
            val fields = ByteBuffer.allocate(modeUtf8.size + 82).order(ByteOrder.LITTLE_ENDIAN)
            fields.putInt(modeUtf8.size)
            fields.put(modeUtf8)
            fields.putFloat(settings.voxelSizeMeters)
            fields.putFloat(settings.minDepthMeters)
            fields.putFloat(settings.maxDepthMeters)
            fields.putFloat(settings.maxWeight)
            fields.putInt(settings.hardVoxelCap)
            fields.putInt(settings.depthStepPixels)
            fields.putInt(settings.minConfidence)
            fields.put(if (settings.incidenceEnabled) 1 else 0)
            fields.putFloat(settings.minIncidenceCos)
            fields.put((if (settings.edgePolicy == DepthEdgePolicy.DROP) 1 else 0).toByte())
            fields.putFloat(settings.edgeWeight)
            fields.put((if (settings.integrationMode == IntegrationMode.VOXEL_CENTER) 1 else 0).toByte())
            // VERSION 3: the LIVE VECTORIZE snapshot cadence, so a replay can
            // emit the same live-snapshot sequence the capture produced.
            fields.putInt(settings.liveSnapshotFrames)
            // VERSION 4: the fusion gate settings, so a replay integrates
            // with the values the CAPTURE used instead of today's defaults.
            fields.putFloat(settings.edgeThresholdRelative)
            fields.putFloat(settings.edgeThresholdMinMeters)
            fields.putFloat(settings.missingConfidenceWeight)
            fields.put((if (settings.rejectStalePoseDepthPairs) 1 else 0).toByte())
            fields.put((if (settings.confidenceMode == ConfidenceMode.SOFT) 1 else 0).toByte())
            fields.putFloat(settings.confidenceSoftExponent)
            fields.putFloat(settings.confidenceSoftFloor)
            // VERSION 5: the distance weight, so a replay discounts far depth
            // exactly as the capture did instead of today's defaults.
            fields.put((if (settings.distanceWeightEnabled) 1 else 0).toByte())
            fields.putFloat(settings.distanceWeightStartMeters)
            fields.putFloat(settings.distanceWeightEndMeters)
            fields.putFloat(settings.distanceWeightFloor)
            val arr = fields.array()
            // Settings have only a length word; unlike frame blocks, no reserved word.
            out.write(ByteBuffer.allocate(4).order(ByteOrder.LITTLE_ENDIAN).putInt(arr.size).array())
            out.write(arr)
            bytes += 4 + arr.size
            // VERSION 6 (contract 4b): after the binary settings block, an
            // `i32` byte length and that many bytes of UTF-8 JSON — the
            // effective capture settings, the same keys as the diagnostics
            // `settings` object ([CaptureSettings.toJson]). A replay reads
            // `voxelCap`, `confidenceMode` and `poseCorrection` back out of
            // it unless a replay argument overrides them.
            if (Recording.VERSION >= Recording.VERSION_6) {
                val json = settings.toJson().toByteArray(Charsets.UTF_8)
                out.write(ByteBuffer.allocate(4).order(ByteOrder.LITTLE_ENDIAN).putInt(json.size).array())
                out.write(json)
                bytes += 4 + json.size
            }
            out.flush()
            settingsWritten = true
            stats.bytesWritten.set(bytes)
        } catch (t: Throwable) {
            stats.appendFailures.incrementAndGet()
            throw t
        }
    }

    fun append(p: RawFramePacket): Long {
        if (closed) throw IOException("RecordingWriter already closed")
        // Nothing is written behind a tear — the refusal is counted like any
        // other failed append, so the stats never claim a complete recording.
        if (failed) {
            stats.appendFailures.incrementAndGet()
            throw RecordingException(
                "recording failed earlier; frame ${frames + 1} is not written (salvage: ${partialFile.name})")
        }
        try {
            if (!settingsWritten) throw IOException("recording settings have not been written")
            val block = serialize(p)
            val crc = crc32(block)
            writeBlockHeader(block.size)
            out.write(block)
            out.write(ByteBuffer.allocate(8).order(ByteOrder.LITTLE_ENDIAN).putLong(crc).array())
            // Speed contract: buffered by default; durable at most once per
            // recordingSyncIntervalMs (always again at close).
            maybeSync()
            frames++
            bytes += 8 + block.size + 8
            // Counted only once the block AND its periodic sync went through:
            // a failure above discards the buffered block (nothing is written
            // behind a tear), so it must not be reported as written.
            stats.framesWritten.set(frames.toLong())
            stats.bytesWritten.set(bytes)
            return crc
        } catch (t: Throwable) {
            stats.appendFailures.incrementAndGet()
            // The header of this block may already be out — that is
            // accepted. From here on the writer refuses everything.
            failed = true
            throw t
        }
    }

    /**
     * Close after a write failure WITHOUT flushing: whatever of the torn
     * block still sits in the stream buffer is discarded. A plain close()
     * would flush it behind the tear and leave the salvage reader with a
     * block header followed by misaligned bytes.
     */
    private fun closeDiscardingBuffer() {
        try { rawOut.close() } catch (_: Throwable) {}
    }

    private fun writeBlockHeader(size: Int) {
        val head = ByteBuffer.allocate(8).order(ByteOrder.LITTLE_ENDIAN)
        head.putInt(size)
        head.putInt(0)
        out.write(head.array())
    }

    fun frameCount(): Int = frames

    fun abort() {
        if (closed) return
        closed = true
        if (failed) {
            // A torn block's buffered remainder must not reach the file.
            closeDiscardingBuffer()
        } else {
            try { out.close() } catch (_: Throwable) {}
        }
        try { writeMeta(complete = false) } catch (_: Throwable) {}
        FusionLog.i("Recording", "recording aborted at $frames frames (salvage: ${partialFile.name})")
    }

    override fun close() {
        if (closed) return
        closed = true
        if (!stats.complete || !settingsWritten) {
            stats.closeFailures.incrementAndGet()
            if (failed) {
                // A torn block's buffered remainder must not reach the file.
                closeDiscardingBuffer()
            } else {
                try { out.close() } catch (_: Throwable) {}
            }
            writeMeta(complete = false)
            throw RecordingException("recording is incomplete; retaining salvage only")
        }
        try {
            val foot = ByteBuffer.allocate(4).order(ByteOrder.LITTLE_ENDIAN)
            foot.putInt(Recording.FOOTER)
            out.write(foot.array())
            bytes += 4
            stats.bytesWritten.set(bytes)
            // ALWAYS durable before the atomic rename: a closed recording must
            // survive a power loss as a complete file (see the class contract).
            durableSync()
            out.close()
            try {
                java.nio.file.Files.move(
                    partialFile.toPath(), finalFile.toPath(),
                    java.nio.file.StandardCopyOption.REPLACE_EXISTING,
                    java.nio.file.StandardCopyOption.ATOMIC_MOVE)
            } catch (_: java.nio.file.AtomicMoveNotSupportedException) {
                java.nio.file.Files.move(
                    partialFile.toPath(), finalFile.toPath(),
                    java.nio.file.StandardCopyOption.REPLACE_EXISTING)
            }
            writeMeta(complete = true)
        } catch (t: Throwable) {
            stats.closeFailures.incrementAndGet()
            try { out.close() } catch (_: Throwable) {}
            writeMeta(complete = false)
            throw RecordingException("recording finalization failed: ${t.message}", t)
        }
    }

    private fun writeMeta(complete: Boolean) {
        try {
            val meta = StringBuilder("{")
            meta.append("\"complete\":$complete")
            meta.append(",\"frames\":$frames")
            meta.append(",\"bytes\":$bytes")
            meta.append(",\"file\":\"${if (complete) finalFile.name else partialFile.name}\"")
            meta.append(",\"appendFailures\":${stats.appendFailures.get()}")
            meta.append(",\"closeFailures\":${stats.closeFailures.get()}")
            linkJson?.let { meta.append(",$it") }
            meta.append("}")
            File(finalFile.parent, finalFile.name + ".meta.json").writeText(meta.toString())
        } catch (t: Throwable) {
            FusionLog.e("Recording", "meta write failed: ${t.message}")
        }
    }

    /** Exact-size output: confidence, YUV, and UV are all included in the size. */
    private fun serialize(p: RawFramePacket): ByteArray {
        val out = ByteArrayOutputStream(p.depthUsedBytes + 256)
        fun i32(v: Int) = out.write(ByteBuffer.allocate(4).order(ByteOrder.LITTLE_ENDIAN).putInt(v).array())
        fun i64(v: Long) = out.write(ByteBuffer.allocate(8).order(ByteOrder.LITTLE_ENDIAN).putLong(v).array())
        fun f32(v: Float) = i32(v.toRawBits())
        i64(p.packetId)
        i64(p.frameTimestampNanos)
        i64(p.depthTimestampNanos)
        i64(p.cameraTimestampNanos)
        i32(p.trackingState)
        for (v in floatArrayOf(p.pose.tx, p.pose.ty, p.pose.tz,
            p.pose.qx, p.pose.qy, p.pose.qz, p.pose.qw)) f32(v)
        for (v in floatArrayOf(p.depthIntrinsics.fx, p.depthIntrinsics.fy,
            p.depthIntrinsics.cx, p.depthIntrinsics.cy)) f32(v)
        i32(p.depthIntrinsics.width)
        i32(p.depthIntrinsics.height)
        if (p.cpuIntrinsics != null) {
            out.write(1)
            for (v in floatArrayOf(p.cpuIntrinsics.fx, p.cpuIntrinsics.fy,
                p.cpuIntrinsics.cx, p.cpuIntrinsics.cy)) f32(v)
            i32(p.cpuIntrinsics.width)
            i32(p.cpuIntrinsics.height)
        } else out.write(0)
        i32(p.depthWidth)
        i32(p.depthHeight)
        i32(p.depthRowStride)
        i32(p.depthUsedBytes)
        copyInto(out, p.depth.buffer, p.depthUsedBytes)
        val conf = p.confidence
        if (conf != null) {
            val confBytes = p.confidenceUsedBytes
            out.write(1)
            i32(p.confidenceRowStride)
            i32(confBytes)
            copyInto(out, conf.buffer, confBytes)
        } else out.write(0)
        val yuv = p.cameraYuv
        if (yuv != null) {
            val h2 = yuv.height / 2
            // Image.Plane is guaranteed only through the final sample of the
            // final row; trailing row padding is not part of the payload.
            val yBytes = yuv.yUsedBytes
            val uBytes = yuv.uUsedBytes
            val vBytes = yuv.vUsedBytes
            out.write(1)
            for (v in intArrayOf(yuv.width, yuv.height, yuv.yRowStride, yuv.uRowStride,
                yuv.vRowStride, yuv.yPixelStride, yuv.uPixelStride, yuv.vPixelStride,
                yBytes, uBytes, vBytes)) i32(v)
            copyInto(out, yuv.y.buffer, yBytes)
            copyInto(out, yuv.u.buffer, uBytes)
            copyInto(out, yuv.v.buffer, vBytes)
        } else out.write(0)
        val uv = p.depthToCameraPixels
        if (uv != null) {
            out.write(1)
            i32(uv.size)
            for (f in uv) f32(f)
        } else out.write(0)
        // VERSION 6 (contract 4a): three trailing sections, each behind a
        // flag byte. Light rides on every frame that carries an estimate;
        // the pose-correction section is NEVER written by the live writer
        // this round (hasPoseFix = 0 — Android has no floor estimate per
        // frame yet, contract section 7) but every section is writable here
        // so the JVM tests can cover all of them; the second depth section
        // carries the full depth image only for captures that recorded it
        // (start argument recordFullDepth).
        val light = p.light
        if (light != null) {
            out.write(1)
            i32(light.lightMode)
            f32(light.ambientIntensity)
            f32(light.colorTemperature)
            for (v in light.rgbCorrection) f32(v)
            i64(light.exposureNanos)
            f32(light.exposureOffset)
            i32(light.sensitivityIso)
            i32(light.awbMode)
            for (v in light.neutralColorPoint) f32(v)
        } else out.write(0)
        val fix = p.poseFix
        if (fix != null) {
            out.write(1)
            for (v in floatArrayOf(fix.correctedPose.tx, fix.correctedPose.ty, fix.correctedPose.tz,
                fix.correctedPose.qx, fix.correctedPose.qy, fix.correctedPose.qz,
                fix.correctedPose.qw)) f32(v)
            for (v in fix.floorNormal) f32(v)
            f32(fix.floorOffset)
            i32(fix.source)
            i32(fix.inliers)
        } else out.write(0)
        val fd = p.fullDepth
        if (fd != null) {
            out.write(1)
            i32(p.fullDepthWidth)
            i32(p.fullDepthHeight)
            i32(p.fullDepthRowStride)
            i32(p.fullDepthUsedBytes)
            val fi = p.fullDepthIntrinsics
            for (v in floatArrayOf(fi?.fx ?: 0f, fi?.fy ?: 0f, fi?.cx ?: 0f, fi?.cy ?: 0f)) f32(v)
            copyInto(out, fd.buffer, p.fullDepthUsedBytes)
        } else out.write(0)
        return out.toByteArray()
    }

    private fun copyInto(dst: OutputStream, src: ByteBuffer, count: Int) {
        require(count >= 0 && count <= src.capacity()) { "plane copy exceeds source capacity" }
        val view = src.duplicate()
        view.position(0)
        view.limit(count)
        val bytes = ByteArray(count)
        view.get(bytes)
        dst.write(bytes)
    }
}

class RecordingData(
    val settings: CaptureSettings,
    val packets: List<RawFramePacket>,
    val truncated: Boolean = false,
    /** The recording's header JSON (version 6+); null for older files. */
    val header: RecordingHeader? = null,
)

interface RecordingSource : Closeable {
    val settings: CaptureSettings
    val framesRead: Int
    val truncated: Boolean
    /** The recording's header JSON (version 6+); null for older files.
     *  Default null so out-of-tree [RecordingSource] implementations of
     *  before version 6 keep compiling. */
    val header: RecordingHeader? get() = null
    fun next(): RawFramePacket?
    override fun close()
}

object RecordingReader {
    enum class ReadMode { STRICT, RECOVER_INCOMPLETE }

    private const val MAX_BLOCK_BYTES = 64_000_000
    private const val MAX_NAME_BYTES = 256

    fun open(path: String, mode: ReadMode = ReadMode.STRICT): RecordingSource =
        RecordingSession(path, mode)

    fun read(path: String): RecordingData = collect(open(path, ReadMode.STRICT))
    fun readRecovering(path: String): RecordingData = collect(open(path, ReadMode.RECOVER_INCOMPLETE))

    private fun collect(source: RecordingSource): RecordingData {
        source.use { s ->
            val packets = ArrayList<RawFramePacket>()
            while (true) packets.add(s.next() ?: break)
            return RecordingData(s.settings, packets, s.truncated, s.header)
        }
    }

    private class LeReader(val input: PushbackInputStream) {
        private val buf4 = ByteArray(4)
        private val buf8 = ByteArray(8)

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
            return (buf4[0].toInt() and 0xFF) or ((buf4[1].toInt() and 0xFF) shl 8) or
                ((buf4[2].toInt() and 0xFF) shl 16) or (buf4[3].toInt() shl 24)
        }

        fun i64(): Long {
            readFully(buf8)
            var v = 0L
            for (i in 7 downTo 0) v = (v shl 8) or (buf8[i].toLong() and 0xFF)
            return v
        }

        fun f32(): Float = Float.fromBits(i32())
        fun bytes(n: Int): ByteArray = ByteArray(n).also { readFully(it) }
        fun tryBytes(n: Int): ByteArray? = try { bytes(n) } catch (_: EOFException) { null }
    }

    private class RecordingSession(path: String, private val mode: ReadMode) : RecordingSource {
        private val file = File(path)
        private val input: PushbackInputStream
        private val r: LeReader
        override var settings: CaptureSettings = CaptureSettings()
            private set
        override var header: RecordingHeader? = null
            private set
        override var framesRead: Int = 0
            private set
        override var truncated: Boolean = false
            private set
        private var cleanFooter = false
        /** Version the file header declares (drives the frame-block layout). */
        private var fileVersion = 0
        private val closed = AtomicBoolean(false)

        init {
            val stream = try {
                FileInputStream(file)
            } catch (e: java.io.FileNotFoundException) {
                throw RecordingException("recording not found: $path", e)
            }
            input = PushbackInputStream(BufferedInputStream(stream, 1 shl 16), 8)
            r = LeReader(input)
            try { readHeader() } catch (t: Throwable) {
                input.close()
                if (t is RecordingException) throw t
                throw RecordingException("malformed recording header: ${t.message}", t)
            }
        }

        private fun readHeader() {
            val magic = r.i32()
            if (magic != Recording.MAGIC) throw RecordingException("bad magic")
            val version = r.i32()
            if (version != Recording.VERSION && version != Recording.VERSION_5 &&
                version != Recording.VERSION_4 && version != Recording.VERSION_3 &&
                version != Recording.VERSION_2 && version != Recording.LEGACY_VERSION
            ) {
                throw RecordingException("unsupported version: $version")
            }
            fileVersion = version
            val sLen = r.i32()
            if (sLen <= 0 || sLen > MAX_BLOCK_BYTES) throw RecordingException("corrupt settings length")
            val s = LeReader(PushbackInputStream(java.io.ByteArrayInputStream(r.bytes(sLen)), 8))
            val modeLen = s.i32()
            if (modeLen <= 0 || modeLen > MAX_NAME_BYTES) throw RecordingException("corrupt mode length")
            val mode = String(s.bytes(modeLen), Charsets.UTF_8)
            val voxel = s.f32()
            val minD = s.f32()
            val maxD = s.f32()
            val maxW = s.f32()
            val cap = s.i32()
            val step = s.i32()
            val minConf = s.i32()
            val incidence = s.bytes(1)[0] == 1.toByte()
            val minCos = s.f32()
            val edgeDrop = s.bytes(1)[0] == 1.toByte()
            val edgeWeight = if (version >= 2) s.f32() else 0.5f
            val voxelCenter = s.bytes(1)[0] == 1.toByte()
            // VERSION 3 appends the live-snapshot cadence; older recordings
            // (and the committed v2 fixtures) read as the shared default.
            // Explicit VERSION_3, not "anything above v2": a version below 3
            // must not be misread as carrying this field (version 4 EXTENDS
            // the version 3 layout, so it reads the cadence too).
            val liveFrames = if (version >= Recording.VERSION_3) s.i32()
                else CaptureSettings.DEFAULT_LIVE_SNAPSHOT_FRAMES
            // VERSION 4 appends the fusion gate settings; every older
            // recording reads them as today's defaults.
            val defaults = CaptureSettings()
            val v4 = version >= Recording.VERSION_4
            val edgeThresholdRelative = if (v4) s.f32() else defaults.edgeThresholdRelative
            val edgeThresholdMinMeters = if (v4) s.f32() else defaults.edgeThresholdMinMeters
            val missingConfidenceWeight = if (v4) s.f32() else defaults.missingConfidenceWeight
            val rejectStalePairs = if (v4) s.bytes(1)[0] == 1.toByte()
                else defaults.rejectStalePoseDepthPairs
            val confidenceMode = if (v4 && s.bytes(1)[0] == 1.toByte()) ConfidenceMode.SOFT
                else defaults.confidenceMode
            val confidenceSoftExponent = if (v4) s.f32() else defaults.confidenceSoftExponent
            val confidenceSoftFloor = if (v4) s.f32() else defaults.confidenceSoftFloor
            // VERSION 5 appends the distance weight. Older recordings read
            // the flag OFF with the numeric band as today's defaults: they
            // were captured at FULL weight on every pixel (the weight did
            // not exist yet), so replaying them with the weight on would
            // not reproduce the capture — full weight is the recipe they
            // actually applied (the explicit ablation lives in
            // ReplayOverrides).
            val v5 = version >= Recording.VERSION_5
            val distanceWeightEnabled = if (v5) s.bytes(1)[0] == 1.toByte()
                else false
            // The band is always read when the version wrote it, to keep the
            // stream position. A distance weight that is OFF never looks at
            // its band (`distanceWeightScale` returns 1 everywhere when the
            // switch is off), and contract section 4 says Android's reader
            // decides what "off" means. The iPhone writer of the contract
            // round records the switch OFF with a zero band, which
            // CaptureSettings cannot hold (it demands start > 0, end >=
            // start, floor in 0..1 unconditionally), so an OFF weight whose
            // band is invalid reads the band as today's defaults — exactly
            // what recordings older than version 5 do. A band that is valid
            // stays as recorded even when the weight is OFF (today's
            // recordings are unchanged); with the weight ON an invalid band
            // is still a malformed header.
            var distanceWeightStartMeters = if (v5) s.f32()
                else defaults.distanceWeightStartMeters
            var distanceWeightEndMeters = if (v5) s.f32()
                else defaults.distanceWeightEndMeters
            var distanceWeightFloor = if (v5) s.f32()
                else defaults.distanceWeightFloor
            if (v5 && !distanceWeightEnabled &&
                (distanceWeightStartMeters <= 0f ||
                    distanceWeightEndMeters < distanceWeightStartMeters ||
                    distanceWeightFloor !in 0f..1f)
            ) {
                distanceWeightStartMeters = defaults.distanceWeightStartMeters
                distanceWeightEndMeters = defaults.distanceWeightEndMeters
                distanceWeightFloor = defaults.distanceWeightFloor
            }
            // VERSION 6 (contract 4b): the header JSON sits AFTER the binary
            // settings block, on the main stream. Older files have none.
            if (version >= Recording.VERSION_6) {
                val jsonLen = r.i32()
                if (jsonLen <= 0 || jsonLen > MAX_BLOCK_BYTES) {
                    throw RecordingException("corrupt header json length")
                }
                header = RecordingHeader.parse(String(r.bytes(jsonLen), Charsets.UTF_8))
            }
            settings = CaptureSettings(
                modeLabel = mode, voxelSizeMeters = voxel, minDepthMeters = minD,
                maxDepthMeters = maxD, maxWeight = maxW, hardVoxelCap = cap,
                depthStepPixels = step, minConfidence = minConf,
                incidenceEnabled = incidence, minIncidenceCos = minCos,
                edgePolicy = if (edgeDrop) DepthEdgePolicy.DROP else DepthEdgePolicy.KEEP,
                edgeWeight = edgeWeight,
                integrationMode = if (voxelCenter) IntegrationMode.VOXEL_CENTER else IntegrationMode.RAY_BAND,
                liveSnapshotFrames = liveFrames,
                edgeThresholdRelative = edgeThresholdRelative,
                edgeThresholdMinMeters = edgeThresholdMinMeters,
                missingConfidenceWeight = missingConfidenceWeight,
                rejectStalePoseDepthPairs = rejectStalePairs,
                confidenceMode = confidenceMode,
                confidenceSoftExponent = confidenceSoftExponent,
                confidenceSoftFloor = confidenceSoftFloor,
                distanceWeightEnabled = distanceWeightEnabled,
                distanceWeightStartMeters = distanceWeightStartMeters,
                distanceWeightEndMeters = distanceWeightEndMeters,
                distanceWeightFloor = distanceWeightFloor,
            )
        }

        override fun next(): RawFramePacket? {
            if (closed.get()) throw RecordingException("recording session closed")
            if (cleanFooter || truncated) return null
            val blockLen = try { r.i32() } catch (_: EOFException) { return endOfStream() }
            if (blockLen == Recording.FOOTER) {
                cleanFooter = true
                if (input.read() != -1) throw RecordingException("trailing bytes after recording footer")
                return null
            }
            try { r.i32() } catch (_: EOFException) { return endOfStreamMidFrame(blockLen) }
            if (blockLen <= 0 || blockLen > MAX_BLOCK_BYTES) {
                throw RecordingException("corrupt frame block length $blockLen")
            }
            val block = try { r.bytes(blockLen) } catch (_: EOFException) {
                return endOfStreamMidFrame(blockLen)
            }
            val storedCrc = try { r.i64() } catch (_: EOFException) {
                return endOfStreamMidFrame(blockLen)
            }
            if (storedCrc != crc32(block)) throw RecordingException("frame $framesRead CRC mismatch")
            val packet = try {
                deserialize(block, framesRead + 1L, settings, fileVersion)
            } catch (t: Throwable) {
                if (t is RecordingException) throw t
                throw RecordingException("malformed frame $framesRead: ${t.message}", t)
            }
            framesRead++
            val foot = r.tryBytes(4)
            if (foot == null) {
                truncated = true
                if (mode == ReadMode.STRICT) {
                    throw RecordingException("recording lacks a clean footer after $framesRead frames")
                }
                return packet
            }
            val footVal = (foot[0].toInt() and 0xFF) or ((foot[1].toInt() and 0xFF) shl 8) or
                ((foot[2].toInt() and 0xFF) shl 16) or (foot[3].toInt() shl 24)
            if (footVal == Recording.FOOTER) {
                cleanFooter = true
                if (input.read() != -1) throw RecordingException("trailing bytes after recording footer")
            } else input.unread(foot)
            return packet
        }

        private fun endOfStream(): RawFramePacket? {
            truncated = !cleanFooter
            if (truncated && mode == ReadMode.STRICT) {
                throw RecordingException("recording lacks a clean footer after $framesRead frames")
            }
            return null
        }

        private fun endOfStreamMidFrame(expected: Int): RawFramePacket? {
            truncated = true
            if (mode == ReadMode.STRICT) {
                throw RecordingException("truncated frame after $framesRead complete frames (expected $expected bytes)")
            }
            return null
        }

        override fun close() {
            if (!closed.compareAndSet(false, true)) return
            try { input.close() } catch (_: Throwable) {}
        }
    }

    private fun deserialize(
        block: ByteArray,
        fallbackId: Long,
        settings: CaptureSettings,
        version: Int,
    ): RawFramePacket {
        val b = LeReader(PushbackInputStream(java.io.ByteArrayInputStream(block), 8))
        val packetId = b.i64()
        val frameTs = b.i64()
        val depthTs = b.i64()
        val camTs = b.i64()
        val tracking = b.i32()
        val pose = FramePose(b.f32(), b.f32(), b.f32(), b.f32(), b.f32(), b.f32(), b.f32())
        val fx = b.f32()
        val fy = b.f32()
        val cx = b.f32()
        val cy = b.f32()
        val iw = b.i32()
        val ih = b.i32()
        val depthIntr = Intrinsics(fx, fy, cx, cy, iw, ih)
        val cpu = if (b.bytes(1)[0] == 1.toByte()) {
            Intrinsics(b.f32(), b.f32(), b.f32(), b.f32(), b.i32(), b.i32())
        } else null
        val w = b.i32()
        val h = b.i32()
        val stride = b.i32()
        val depthLen = b.i32()
        if (depthLen <= 0 || depthLen > MAX_BLOCK_BYTES) throw RecordingException("corrupt depth length")
        val depth = PooledBuffer.allocate(depthLen)
        depth.buffer.put(b.bytes(depthLen))
        depth.buffer.flip()
        val conf = if (b.bytes(1)[0] == 1.toByte()) {
            val confRow = b.i32()
            val confLen = b.i32()
            if (confLen <= 0 || confLen > MAX_BLOCK_BYTES) throw RecordingException("corrupt confidence length")
            val pb = PooledBuffer.allocate(confLen)
            pb.buffer.put(b.bytes(confLen))
            pb.buffer.flip()
            Pair(pb, confRow)
        } else null
        val yuv = if (b.bytes(1)[0] == 1.toByte()) {
            val yw = b.i32()
            val yh = b.i32()
            val yRow = b.i32()
            val uRow = b.i32()
            val vRow = b.i32()
            val yPix = b.i32()
            val uPix = b.i32()
            val vPix = b.i32()
            val yLen = b.i32()
            val uLen = b.i32()
            val vLen = b.i32()
            fun plane(len: Int): PooledBuffer {
                if (len <= 0 || len > MAX_BLOCK_BYTES) throw RecordingException("corrupt plane length")
                val pb = PooledBuffer.allocate(len)
                pb.buffer.put(b.bytes(len))
                pb.buffer.flip()
                return pb
            }
            CameraYuvPlanes(plane(yLen), plane(uLen), plane(vLen), yw, yh, yRow, uRow, vRow, yPix, uPix, vPix)
        } else null
        val uv = if (b.bytes(1)[0] == 1.toByte()) {
            val len = b.i32()
            if (len < 0 || len > MAX_BLOCK_BYTES / 4) throw RecordingException("corrupt uv length")
            FloatArray(len) { b.f32() }
        } else null
        // VERSION 6 (contract 4a): the three optional trailing sections, each
        // behind a flag byte. A reader skips every section it does not know
        // how to use — and all three flags 0 must still walk correctly.
        var light: FrameLightSample? = null
        var poseFix: PoseFixSample? = null
        var fullDepth: PooledBuffer? = null
        var fullDepthW = 0
        var fullDepthH = 0
        var fullDepthStride = 0
        var fullDepthUsed = 0
        var fullDepthIntr: Intrinsics? = null
        if (version >= Recording.VERSION_6) {
            // F-4: a section flag is 0 (absent) or 1 (present); anything
            // else is a corrupt block and is REFUSED — silently skipping the
            // section would read a frame without data the writer meant to
            // write. (Versions 1-5 never read flag bytes.)
            fun flag(name: String): Boolean {
                val f = b.bytes(1)[0]
                if (f == 1.toByte()) return true
                if (f == 0.toByte()) return false
                throw RecordingException("corrupt $name-section flag $f")
            }
            if (flag("light")) {
                val lightMode = b.i32()
                val ambient = b.f32()
                val colourTemp = b.f32()
                val rgb = FloatArray(3) { b.f32() }
                val exposureNanos = b.i64()
                val exposureOffset = b.f32()
                val iso = b.i32()
                val awb = b.i32()
                val neutral = FloatArray(2) { b.f32() }
                light = FrameLightSample(
                    lightMode, ambient, colourTemp, rgb,
                    exposureNanos, exposureOffset, iso, awb, neutral)
            }
            if (flag("pose-fix")) {
                val pose = FramePose(b.f32(), b.f32(), b.f32(), b.f32(), b.f32(), b.f32(), b.f32())
                val floorNormal = FloatArray(3) { b.f32() }
                val floorOffset = b.f32()
                val source = b.i32()
                val inliers = b.i32()
                poseFix = PoseFixSample(pose, floorNormal, floorOffset, source, inliers)
            }
            if (flag("second-depth")) {
                fullDepthW = b.i32()
                fullDepthH = b.i32()
                fullDepthStride = b.i32()
                fullDepthUsed = b.i32()
                if (fullDepthUsed <= 0 || fullDepthUsed > MAX_BLOCK_BYTES) {
                    throw RecordingException("corrupt second depth length")
                }
                val fx = b.f32(); val fy = b.f32(); val cx = b.f32(); val cy = b.f32()
                fullDepthIntr = Intrinsics(fx, fy, cx, cy, fullDepthW, fullDepthH)
                val pb = PooledBuffer.allocate(fullDepthUsed)
                pb.buffer.put(b.bytes(fullDepthUsed))
                pb.buffer.flip()
                fullDepth = pb
            }
        }
        return RawFramePacket(
            packetId = if (packetId != 0L) packetId else fallbackId,
            frameTimestampNanos = frameTs, depthTimestampNanos = depthTs,
            cameraTimestampNanos = camTs, trackingState = tracking, pose = pose,
            depthIntrinsics = depthIntr, cpuIntrinsics = cpu, depth = depth,
            depthWidth = w, depthHeight = h, depthRowStride = stride,
            confidence = conf?.first, confidenceRowStride = conf?.second ?: 0,
            cameraYuv = yuv, depthToCameraPixels = uv, settings = settings,
            light = light, poseFix = poseFix,
            fullDepth = fullDepth, fullDepthWidth = fullDepthW,
            fullDepthHeight = fullDepthH, fullDepthRowStride = fullDepthStride,
            fullDepthUsedBytes = fullDepthUsed, fullDepthIntrinsics = fullDepthIntr,
        )
    }
}
