package com.sinhaankur.structura

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * STR1 version 6 (contract "points are the scan" 4a/4b):
 *  - the three trailing frame sections (light, pose correction, second depth)
 *    round-trip through the writer and the reader, present and absent;
 *  - a block with all three flags 0 walks correctly;
 *  - a version 5 file still reads;
 *  - the header JSON parses into the replay-facing [RecordingHeader].
 */
class RecordingV6Test {

    private fun plane(bytes: ByteArray): PooledBuffer = PooledBuffer.allocate(bytes.size).apply {
        buffer.put(bytes)
        buffer.flip()
    }

    /** A minimal valid DEPTH16 packet (all samples 2 m, 16x12, no padding). */
    private fun basePacket(
        settings: CaptureSettings,
        packetId: Long,
        pose: FramePose = FramePose(0.1f, -0.2f, 0.3f, 0.1f, -0.2f, 0.3f, 0.9f),
    ): RawFramePacket {
        val w = 16
        val h = 12
        val depth = ByteArray(w * h * 2)
        for (i in 0 until w * h) {
            depth[i * 2] = 0xD0.toByte()
            depth[i * 2 + 1] = 0x07 // 2000 mm
        }
        return RawFramePacket(
            packetId = packetId, frameTimestampNanos = 100 + packetId,
            depthTimestampNanos = 200 + packetId, cameraTimestampNanos = 0,
            trackingState = TrackingStates.TRACKING, pose = pose,
            depthIntrinsics = Intrinsics(151f, 149f, 7.25f, 6.5f, w, h),
            cpuIntrinsics = null,
            depth = plane(depth), depthWidth = w, depthHeight = h,
            depthRowStride = w * 2, confidence = null, confidenceRowStride = 0,
            cameraYuv = null, depthToCameraPixels = null, settings = settings,
        )
    }

    private val settings = CaptureSettings(
        modeLabel = "v6-test", voxelSizeMeters = 0.02f,
        minDepthMeters = 0.3f, maxDepthMeters = 6f, hardVoxelCap = 4321,
    )

    @Test
    fun lightPoseFixAndSecondDepthRoundTripPerFrame() {
        val full = basePacket(settings, 1).let { p ->
            RawFramePacket(
                packetId = p.packetId, frameTimestampNanos = p.frameTimestampNanos,
                depthTimestampNanos = p.depthTimestampNanos,
                cameraTimestampNanos = p.cameraTimestampNanos,
                trackingState = p.trackingState, pose = p.pose,
                depthIntrinsics = p.depthIntrinsics, cpuIntrinsics = null,
                depth = p.depth, depthWidth = p.depthWidth, depthHeight = p.depthHeight,
                depthRowStride = p.depthRowStride, confidence = null,
                confidenceRowStride = 0, cameraYuv = null,
                depthToCameraPixels = null, settings = p.settings,
                // ARCore AMBIENT_INTENSITY: mode 2, no colour temperature.
                light = FrameLightSample(
                    lightMode = 2, ambientIntensity = 0.63f, colorTemperature = 0f,
                    rgbCorrection = floatArrayOf(0.9f, 1.0f, 1.1f),
                    exposureNanos = 14_000L, exposureOffset = 0f,
                    sensitivityIso = 100, awbMode = 1,
                    neutralColorPoint = floatArrayOf(0.3127f, 0.3290f)),
                // A carried-over floor fit (source 0), as an iOS writer records it.
                poseFix = PoseFixSample(
                    correctedPose = FramePose(0.11f, -0.19f, 0.31f, 0f, 0f, 0f, 1f),
                    floorNormal = floatArrayOf(0f, 1f, 0f),
                    floorOffset = -1.25f, source = 0, inliers = 0),
                fullDepth = plane(ByteArray(16 * 12 * 2) { (it * 5 + 1).toByte() }),
                fullDepthWidth = 16, fullDepthHeight = 12,
                fullDepthRowStride = 32, fullDepthUsedBytes = 16 * 12 * 2,
                fullDepthIntrinsics = Intrinsics(150f, 150f, 8f, 6f, 16, 12),
            )
        }
        val bare = basePacket(settings, 2) // no light, no pose fix, no second depth
        val file = File.createTempFile("structura-v6-sections", ".str1")
        try {
            RecordingWriter(file.absolutePath).use { writer ->
                writer.writeSettings(settings)
                writer.append(full)
                writer.append(bare)
            }
            val data = RecordingReader.read(file.absolutePath)
            assertEquals(2, data.packets.size)
            val first = data.packets[0]
            val second = data.packets[1]
            // Frame 1: every field of every section equal.
            val light = first.light!!
            assertEquals(2, light.lightMode)
            assertEquals(0.63f, light.ambientIntensity, 0f)
            assertEquals(0f, light.colorTemperature, 0f)
            assertArrayEquals(floatArrayOf(0.9f, 1.0f, 1.1f), light.rgbCorrection, 0f)
            assertEquals(14_000L, light.exposureNanos)
            assertEquals(0f, light.exposureOffset, 0f)
            assertEquals(100, light.sensitivityIso)
            assertEquals(1, light.awbMode)
            assertArrayEquals(floatArrayOf(0.3127f, 0.3290f), light.neutralColorPoint, 0f)
            val fix = first.poseFix!!
            assertEquals(0.11f, fix.correctedPose.tx, 0f)
            assertEquals(-0.19f, fix.correctedPose.ty, 0f)
            assertEquals(0.31f, fix.correctedPose.tz, 0f)
            assertEquals(1f, fix.correctedPose.qw, 0f)
            assertArrayEquals(floatArrayOf(0f, 1f, 0f), fix.floorNormal, 0f)
            assertEquals(-1.25f, fix.floorOffset, 0f)
            assertEquals(0, fix.source)
            assertEquals(0, fix.inliers)
            assertEquals(16, first.fullDepthWidth)
            assertEquals(12, first.fullDepthHeight)
            assertEquals(32, first.fullDepthRowStride)
            assertEquals(16 * 12 * 2, first.fullDepthUsedBytes)
            assertEquals(150f, first.fullDepthIntrinsics!!.fx, 0f)
            assertEquals(6f, first.fullDepthIntrinsics!!.cy, 0f)
            val fb = first.fullDepth!!.buffer.duplicate()
            fb.position(0)
            val got = ByteArray(first.fullDepthUsedBytes).also { fb.get(it) }
            // Written as (it * 5 + 1).toByte(): byte 9 is 46.
            assertEquals(46f, (got[9].toInt() and 0xFF).toFloat(), 0f)
            // Frame 2: all three sections absent.
            assertNull(second.light)
            assertNull(second.poseFix)
            assertNull(second.fullDepth)
            // The block's own pose stays the pose the platform gave.
            assertEquals(0.1f, second.pose.tx, 0f)
        } finally {
            file.delete()
        }
    }

    @Test
    fun blockWithAllThreeFlagsZeroWalksCorrectly() {
        val file = File.createTempFile("structura-v6-empty-sections", ".str1")
        try {
            RecordingWriter(file.absolutePath).use { writer ->
                writer.writeSettings(settings)
                writer.append(basePacket(settings, 1))
                writer.append(basePacket(settings, 2, FramePose(1f, 2f, 3f, 0f, 0f, 0f, 1f)))
                writer.append(basePacket(settings, 3))
            }
            val data = RecordingReader.read(file.absolutePath)
            assertEquals(3, data.packets.size)
            // The custom pose rode on frame 2; frames 1 and 3 carry the
            // default — three blocks, all three v6 flags 0, walked in order.
            assertEquals(1f, data.packets[1].pose.tx, 0f)
            assertEquals(3f, data.packets[1].pose.tz, 0f)
            assertEquals(0.1f, data.packets[2].pose.tx, 0f)
            assertTrue(data.header != null)
        } finally {
            file.delete()
        }
    }

    /** Writes a VERSION 5 file byte-by-byte (the pre-v6 layout) and returns its path. */
    private fun writeV5File(): File {
        val file = File.createTempFile("structura-v5-legacy", ".str1")
        val le = ByteOrder.LITTLE_ENDIAN
        fun buf(n: Int) = ByteBuffer.allocate(n).order(le)
        val out = ByteArrayOutputStream()

        // 8-byte header.
        out.write(buf(4).putInt(Recording.MAGIC).array())
        out.write(buf(4).putInt(Recording.VERSION_5).array())

        // Binary settings block, version 5 layout (13 distance-weight bytes).
        // Exact size: 4+4 mode word + 4×f32 + 3×i32 + u8 + f32 + u8 + f32 +
        // u8 + i32 + 3×f32 + u8 + u8 + 2×f32 + u8 + 3×f32 = 86; allocate a
        // comfortable fixed buffer and use position() as the real length.
        val s = buf(128)
        val mode = "room".toByteArray(Charsets.UTF_8)
        s.putInt(mode.size); s.put(mode)
        s.putFloat(0.03f); s.putFloat(0.2f); s.putFloat(12f); s.putFloat(25f)
        s.putInt(1_500_000); s.putInt(2); s.putInt(64)
        s.put(1); s.putFloat(0.15f)
        s.put(0); s.putFloat(0.5f); s.put(1)
        s.putInt(30)
        s.putFloat(0.02f); s.putFloat(0.006f); s.putFloat(0.5f); s.put(0)
        s.put(0); s.putFloat(1f); s.putFloat(0.05f)
        s.put(1); s.putFloat(4f); s.putFloat(6f); s.putFloat(0.25f)
        out.write(buf(4).putInt(s.position()).array())
        out.write(s.array(), 0, s.position())

        // One frame block, version 5 layout (ends at the depth-to-camera table).
        val w = 4; val h = 4; val stride = w * 2
        val b = buf(8 * 4 + 4 + 7 * 4 + 4 * 4 + 4 * 2 + 1 + 4 * 4 + 4 * 2 + w * h * 2)
        b.putLong(7)              // packetId
        b.putLong(1000); b.putLong(2000); b.putLong(0) // frame/depth/camera timestamps
        b.putInt(TrackingStates.TRACKING)
        for (v in floatArrayOf(0.5f, 0f, 1f, 0f, 0f, 0f, 1f)) b.putFloat(v)
        for (v in floatArrayOf(100f, 100f, 2f, 2f)) b.putFloat(v)
        b.putInt(w); b.putInt(h)
        b.put(0)                  // no cpu intrinsics
        b.putInt(w); b.putInt(h); b.putInt(stride); b.putInt(w * h * 2)
        for (i in 0 until w * h) { b.put(0xD0.toByte()); b.put(0x07) } // 2000 mm
        b.put(0)                  // no confidence
        b.put(0)                  // no yuv
        b.put(0)                  // no uv table
        val block = b.array()
        out.write(buf(4).putInt(block.size).array())
        out.write(buf(4).putInt(0).array())
        out.write(block)
        out.write(buf(8).putLong(crc32(block, 0, block.size)).array())

        // Clean footer.
        out.write(buf(4).putInt(Recording.FOOTER).array())
        file.writeBytes(out.toByteArray())
        return file
    }

    @Test
    fun versionFiveFileStillReads() {
        val file = writeV5File()
        try {
            val data = RecordingReader.read(file.absolutePath)
            assertEquals(1, data.packets.size)
            val p = data.packets.single()
            assertEquals(7L, p.packetId)
            assertEquals(0.5f, p.pose.tx, 0f)
            // Depth 2000 mm = 0x07D0, little-endian across two bytes.
            val d0 = p.depth.buffer.get(0).toInt() and 0xFF
            val d1 = p.depth.buffer.get(1).toInt() and 0xFF
            assertEquals(2000, d0 or (d1 shl 8))
            assertEquals(64, data.settings.minConfidence)
            assertTrue(data.settings.distanceWeightEnabled)
            assertNull(data.header) // version 5 carries no header JSON
            assertNull(p.light)
            assertNull(p.poseFix)
            assertNull(p.fullDepth)
        } finally {
            file.delete()
        }
    }

    @Test
    fun headerJsonParsesIntoTheReplayFacingFields() {
        val file = File.createTempFile("structura-v6-header", ".str1")
        try {
            RecordingWriter(file.absolutePath).use { writer ->
                writer.writeSettings(settings)
                writer.append(basePacket(settings, 1))
            }
            val header = RecordingReader.read(file.absolutePath).header!!
            // The writer puts the effective capture settings (CaptureSettings
            // toJson) into the header: the file's own cap and HARD mode read
            // back; poseCorrection is absent (Android has no floor estimate).
            assertEquals(settings.hardVoxelCap, header.voxelCap)
            assertEquals(ConfidenceMode.HARD, header.confidenceMode)
            assertNull(header.poseCorrection)
            assertTrue(header.rawJson.contains("\"voxelCap\":4321"))
        } finally {
            file.delete()
        }
    }

    @Test
    fun headerKeysUnknownOrUnparsableAreIgnored() {
        val header = RecordingHeader.parse(
            """{"voxelCap":2500000,"confidenceMode":"SOFT","poseCorrection":true,"future":"x"}""")
        assertEquals(2_500_000, header.voxelCap)
        assertEquals(ConfidenceMode.SOFT, header.confidenceMode)
        assertTrue(header.poseCorrection == true)
        val broken = RecordingHeader.parse(
            """{"voxelCap":"not-a-number","confidenceMode":"SIDEWAYS","poseCorrection":false}""")
        assertNull(broken.voxelCap)
        assertNull(broken.confidenceMode)
        // F-2: the unknown mode is kept raw for the replay's refusal.
        assertEquals("SIDEWAYS", broken.confidenceModeRaw)
        assertFalse(broken.poseCorrection == true)
    }

    @Test
    fun headerVoxelCapBelowOneOrUnknownModeIsRefusedAtTheReplayBoundary() {
        // Review F-2: one value, two entry paths, one behaviour. The argument
        // path refuses a voxelCap <= 0 and an unknown confidenceMode with a
        // typed error (plugin replayRecording); the header-default path must
        // refuse them with the SAME error, before any frame integrates.
        val zero = RecordingHeader.parse("""{"voxelCap":0,"confidenceMode":"HARD"}""")
        assertEquals("voxelCap must be an integer above 0: 0", zero.replayRefusal)
        val negative = RecordingHeader.parse("""{"voxelCap":-5}""")
        assertEquals("voxelCap must be an integer above 0: -5", negative.replayRefusal)
        val unknown = RecordingHeader.parse("""{"confidenceMode":"SIDEWAYS"}""")
        assertNull(unknown.confidenceMode)
        assertEquals("unknown confidenceMode: SIDEWAYS (use HARD or SOFT)", unknown.replayRefusal)
        // Valid values refuse nothing.
        assertNull(RecordingHeader.parse("""{"voxelCap":42,"confidenceMode":"SOFT"}""").replayRefusal)
        // The replay throws the typed error before integrating any frame:
        // withHeaderDefaults is the merge point both entry paths share.
        val packets = listOf(basePacket(settings, 1), basePacket(settings, 2))
        val ex = assertThrows(ReplayHeaderRefused::class.java) {
            FusionReplay.replaySequential(
                packets.asSequence(), settings, ReplayOverrides().withHeaderDefaults(zero))
        }
        assertEquals("voxelCap must be an integer above 0: 0", ex.message)
    }

    // ── F-5: escape-aware scanning and poseCorrection literals ──────────

    /** An escaped quote inside an EARLIER string value must not cut the
     *  scan: the old `indexOf('"')` ended `say \"hi\"` at the escape, the
     *  remainder misparsed as bogus keys, and voxelCap — behind the cut —
     *  was silently LOST (review F-5). */
    @Test
    fun escapedQuoteInAStringValueNoLongerCutsTheScan() {
        val header = RecordingHeader.parse(
            """{"note":"say \"hi\" loud","voxelCap":42,"confidenceMode":"HARD","poseCorrection":true}""")
        assertEquals(42, header.voxelCap)
        assertEquals(ConfidenceMode.HARD, header.confidenceMode)
        assertEquals(true, header.poseCorrection)
        // The same cut hit string VALUES too: an escaped quote inside the
        // mode itself keeps the whole raw slice (backslash included — the
        // field keeps what the file said) and refuses it wholesale.
        val mode = RecordingHeader.parse(
            """{"confidenceMode":"SO\"FT","voxelCap":7}""")
        assertNull(mode.confidenceMode)
        assertEquals("SO\\\"FT", mode.confidenceModeRaw)
        assertEquals(7, mode.voxelCap)
    }

    /** poseCorrection parses ONLY the two JSON literals; any other bare
     *  value is null + a log line — the old `== "true"` answer turned "1"
     *  or "TRUE" silently into FALSE (review F-5). */
    @Test
    fun poseCorrectionParsesOnlyTrueFalseLiterals() {
        assertEquals(true, RecordingHeader.parse("""{"poseCorrection":true}""").poseCorrection)
        assertEquals(false, RecordingHeader.parse("""{"poseCorrection":false}""").poseCorrection)
        assertNull(RecordingHeader.parse("""{"poseCorrection":1}""").poseCorrection)
        assertNull(RecordingHeader.parse("""{"poseCorrection":TRUE}""").poseCorrection)
        assertNull(RecordingHeader.parse("""{"poseCorrection":null}""").poseCorrection)
        // A quoted "true" is a STRING, not a JSON boolean: not a literal.
        assertNull(RecordingHeader.parse("""{"poseCorrection":"true"}""").poseCorrection)
    }

    // ── F-4: hostile input in the three v6 sections ─────────────────────

    /** The pre-v6 frame layout (everything before the v6 section flags) for
     *  a 4x4 all-2000 mm packet with [packetId], byte-exact as deserialize
     *  reads it: the depth plane, then the confidence/yuv/uv flag bytes all
     *  0 (writeV5File builds the same block). */
    private fun v5FramePrefix(packetId: Long): ByteBuffer {
        val w = 4; val h = 4; val stride = w * 2
        val b = ByteBuffer.allocate(
            8 * 4 + 4 + 7 * 4 + 4 * 4 + 8 + 1 + 4 * 4 + w * h * 2 + 3)
            .order(ByteOrder.LITTLE_ENDIAN)
        b.putLong(packetId)
        b.putLong(1000); b.putLong(2000); b.putLong(0)
        b.putInt(TrackingStates.TRACKING)
        for (v in floatArrayOf(0.5f, 0f, 1f, 0f, 0f, 0f, 1f)) b.putFloat(v)
        for (v in floatArrayOf(100f, 100f, 2f, 2f)) b.putFloat(v)
        b.putInt(w); b.putInt(h)
        b.put(0)                  // no cpu intrinsics
        b.putInt(w); b.putInt(h); b.putInt(stride); b.putInt(w * h * 2)
        for (i in 0 until w * h) { b.put(0xD0.toByte()); b.put(0x07) } // 2000 mm
        b.put(0)                  // no confidence
        b.put(0)                  // no yuv
        b.put(0)                  // no uv table
        return b
    }

    /** The frame block [v5FramePrefix] + the given trailing bytes (the v6
     *  section flags and sections under test). */
    private fun v6BlockBytes(vararg tail: Byte): ByteArray {
        val out = ByteArrayOutputStream()
        val p = v5FramePrefix(7)
        out.write(p.array(), 0, p.position())
        out.write(tail)
        return out.toByteArray()
    }

    /** A hand-built VERSION 6 file: magic/version, the binary settings block
     *  (the same bytes writeV5File writes), the header JSON behind its i32
     *  length, then one frame block behind its length + reserved, the CRC32
     *  and a clean footer. [jsonLenOverride] != null makes the file LIE about
     *  the JSON length (the declared i32, and NO JSON bytes after it);
     *  [blockBytesToWrite] < block.size tears the block mid-stream. */
    private fun writeV6File(
        block: ByteArray,
        jsonLenOverride: Int? = null,
        blockBytesToWrite: Int = block.size,
    ): File {
        val file = File.createTempFile("structura-v6-hostile", ".str1")
        val out = ByteArrayOutputStream()
        fun i32(v: Int) =
            out.write(ByteBuffer.allocate(4).order(ByteOrder.LITTLE_ENDIAN).putInt(v).array())
        fun i64(v: Long) =
            out.write(ByteBuffer.allocate(8).order(ByteOrder.LITTLE_ENDIAN).putLong(v).array())
        val s = ByteBuffer.allocate(128).order(ByteOrder.LITTLE_ENDIAN)
        val mode = "room".toByteArray(Charsets.UTF_8)
        s.putInt(mode.size); s.put(mode)
        s.putFloat(0.03f); s.putFloat(0.2f); s.putFloat(12f); s.putFloat(25f)
        s.putInt(1_500_000); s.putInt(2); s.putInt(64)
        s.put(1); s.putFloat(0.15f)
        s.put(0); s.putFloat(0.5f); s.put(1)
        s.putInt(30)
        s.putFloat(0.02f); s.putFloat(0.006f); s.putFloat(0.5f); s.put(0)
        s.put(0); s.putFloat(1f); s.putFloat(0.05f)
        s.put(1); s.putFloat(4f); s.putFloat(6f); s.putFloat(0.25f)
        i32(Recording.MAGIC); i32(Recording.VERSION)
        i32(s.position()); out.write(s.array(), 0, s.position())
        val json = """{"voxelCap":4096,"confidenceMode":"HARD"}""".toByteArray(Charsets.UTF_8)
        if (jsonLenOverride == null) {
            i32(json.size); out.write(json)
        } else {
            i32(jsonLenOverride)
        }
        i32(block.size); i32(0)
        out.write(block, 0, minOf(blockBytesToWrite, block.size))
        i64(crc32(block, 0, block.size))
        i32(Recording.FOOTER)
        file.writeBytes(out.toByteArray())
        return file
    }

    /** The light section, byte-exact as serialize writes it (52 bytes). */
    private fun lightSectionBytes(): ByteArray {
        val b = ByteBuffer.allocate(52).order(ByteOrder.LITTLE_ENDIAN)
        b.putInt(2)               // lightMode (AMBIENT_INTENSITY)
        b.putFloat(0.63f)         // ambient intensity
        b.putFloat(0f)            // colour temperature
        for (v in floatArrayOf(0.9f, 1f, 1.1f)) b.putFloat(v) // rgb (linear)
        b.putLong(14_000L)        // exposure ns
        b.putFloat(0f)            // exposure offset
        b.putInt(100)             // ISO
        b.putInt(1)               // AWB mode
        for (v in floatArrayOf(0.3127f, 0.329f)) b.putFloat(v) // neutral
        return b.array()
    }

    /** The pose-fix section, byte-exact as serialize writes it (52 bytes). */
    private fun poseFixSectionBytes(): ByteArray {
        val b = ByteBuffer.allocate(52).order(ByteOrder.LITTLE_ENDIAN)
        for (v in floatArrayOf(0.1f, 0f, 0f, 0f, 0f, 0f, 1f)) b.putFloat(v)
        for (v in floatArrayOf(0f, 1f, 0f)) b.putFloat(v)
        b.putFloat(-1f)
        b.putInt(0)               // source
        b.putInt(0)               // inliers
        return b.array()
    }

    /** The second-depth section: 32-byte header ([usedBytes] can lie about
     *  the data length) + [dataLen] data bytes. */
    private fun secondDepthSectionBytes(dataLen: Int, usedBytes: Int = dataLen): ByteArray {
        val b = ByteBuffer.allocate(32 + dataLen).order(ByteOrder.LITTLE_ENDIAN)
        b.putInt(4); b.putInt(4)  // width, height
        b.putInt(8)               // rowStride
        b.putInt(usedBytes)
        for (v in floatArrayOf(100f, 100f, 2f, 2f)) b.putFloat(v) // fx fy cx cy
        repeat(dataLen) { b.put((it * 3 + 1).toByte()) }
        return b.array()
    }

    /** One byte truncated off a section is refused as a MALFORMED FRAME — a
     *  RecordingException ("malformed frame N"), not EOF, not an escaping
     *  IllegalArgumentException (review F-4). */
    @Test
    fun truncatedSectionIsRefusedAsMalformedFrame() {
        val cases = listOf(
            "light" to (byteArrayOf(1) + lightSectionBytes().copyOf(51)),
            "pose-fix" to (byteArrayOf(0, 1) + poseFixSectionBytes().copyOf(51)),
            "second-depth" to
                (byteArrayOf(0, 0, 1) + secondDepthSectionBytes(32).copyOfRange(0, 32 + 31)),
        )
        for ((name, tail) in cases) {
            val file = writeV6File(v6BlockBytes(*tail))
            try {
                val ex = assertThrows(RecordingException::class.java) {
                    RecordingReader.read(file.absolutePath)
                }
                assertTrue(
                    "$name: wrong message: ${ex.message}",
                    ex.message!!.startsWith("malformed frame"))
            } finally {
                file.delete()
            }
        }
    }

    /** A section flag byte is 0 (absent) or 1 (present) — anything else is
     *  refused instead of silently dropping the section (review F-4; the
     *  reader used to treat 2 as "absent"). */
    @Test
    fun sectionFlagByteOtherThanZeroOrOneIsRefused() {
        val file = writeV6File(v6BlockBytes(2))
        try {
            val ex = assertThrows(RecordingException::class.java) {
                RecordingReader.read(file.absolutePath)
            }
            assertTrue(
                "wrong message: ${ex.message}",
                ex.message!!.contains("light-section flag 2"))
        } finally {
            file.delete()
        }
    }

    /** A header JSON length of 0, negative or oversized is refused at read
     *  time, before any frame (review F-4). */
    @Test
    fun hostileHeaderJsonLengthIsRefused() {
        for (len in listOf(0, -5, 64_000_001)) {
            val file = writeV6File(v6BlockBytes(0, 0, 0), jsonLenOverride = len)
            try {
                val ex = assertThrows(RecordingException::class.java) {
                    RecordingReader.read(file.absolutePath)
                }
                assertEquals("corrupt header json length", ex.message)
            } finally {
                file.delete()
            }
        }
    }

    /** A second-depth `usedBytes` that is a legal RANGE value but lies about
     *  the block's remaining bytes is refused as a malformed frame — never a
     *  short buffer handed back as data (review F-4). */
    @Test
    fun secondDepthUsedBytesBeyondTheBlockIsRefused() {
        val file = writeV6File(v6BlockBytes(0, 0, 1) + secondDepthSectionBytes(8, usedBytes = 512))
        try {
            val ex = assertThrows(RecordingException::class.java) {
                RecordingReader.read(file.absolutePath)
            }
            assertTrue(
                "wrong message: ${ex.message}",
                ex.message!!.startsWith("malformed frame"))
        } finally {
            file.delete()
        }
    }

    /** A v6 block torn mid-stream reads as `truncated == true` in recover
     *  mode (no packet, no crash) and is refused in STRICT mode (review
     *  F-4; RECOVER_INCOMPLETE behaviour unchanged). */
    @Test
    fun tornV6BlockInRecoverModeReportsTruncated() {
        val block = v6BlockBytes(0, 0, 0)
        val file = writeV6File(block, blockBytesToWrite = block.size / 2)
        try {
            val data = RecordingReader.readRecovering(file.absolutePath)
            assertTrue(data.truncated)
            assertEquals(0, data.packets.size)
            assertThrows(RecordingException::class.java) {
                RecordingReader.read(file.absolutePath)
            }
        } finally {
            file.delete()
        }
    }

    // ── B-0: a distance weight that is OFF although its band is not valid ──

    /** A hand-built recording whose binary settings block ends with the
     *  given distance-weight bytes ([dwEnabled], [dwStart], [dwEnd],
     *  [dwFloor]); written byte-by-byte — NEVER through [CaptureSettings],
     *  which cannot hold an invalid band. [version] 6 carries the header
     *  JSON after the settings block; version 5 does not. One 4x4 frame
     *  follows, then the clean footer. */
    private fun writeDwFile(
        version: Int,
        dwEnabled: Byte,
        dwStart: Float,
        dwEnd: Float,
        dwFloor: Float,
    ): File {
        val file = File.createTempFile("structura-dw-band", ".str1")
        val out = ByteArrayOutputStream()
        fun i32(v: Int) =
            out.write(ByteBuffer.allocate(4).order(ByteOrder.LITTLE_ENDIAN).putInt(v).array())
        fun i64(v: Long) =
            out.write(ByteBuffer.allocate(8).order(ByteOrder.LITTLE_ENDIAN).putLong(v).array())
        val s = ByteBuffer.allocate(128).order(ByteOrder.LITTLE_ENDIAN)
        val mode = "room".toByteArray(Charsets.UTF_8)
        s.putInt(mode.size); s.put(mode)
        s.putFloat(0.03f); s.putFloat(0.2f); s.putFloat(12f); s.putFloat(25f)
        s.putInt(1_500_000); s.putInt(2); s.putInt(64)
        s.put(1); s.putFloat(0.15f)
        s.put(0); s.putFloat(0.5f); s.put(1)
        s.putInt(30)
        s.putFloat(0.02f); s.putFloat(0.006f); s.putFloat(0.5f); s.put(0)
        s.put(0); s.putFloat(1f); s.putFloat(0.05f)
        s.put(dwEnabled); s.putFloat(dwStart); s.putFloat(dwEnd); s.putFloat(dwFloor)
        i32(Recording.MAGIC); i32(version)
        i32(s.position()); out.write(s.array(), 0, s.position())
        if (version >= Recording.VERSION_6) {
            val json = """{"voxelCap":4096,"confidenceMode":"HARD"}""".toByteArray(Charsets.UTF_8)
            i32(json.size); out.write(json)
        }
        // Version 6 appends the three section flag bytes (all absent);
        // version 5 ends the block at the depth-to-camera table.
        val block = if (version >= Recording.VERSION_6) v6BlockBytes(0, 0, 0)
        else v5FramePrefix(7).let { p ->
            ByteArrayOutputStream().also { o -> o.write(p.array(), 0, p.position()) }
                .toByteArray()
        }
        i32(block.size); i32(0)
        out.write(block)
        i64(crc32(block, 0, block.size))
        i32(Recording.FOOTER)
        file.writeBytes(out.toByteArray())
        return file
    }

    /** The iPhone writer of the contract round records the distance weight
     *  OFF with the band 0 / 0 / 0, which CaptureSettings cannot hold (it
     *  demands start > 0, end >= start and floor in 0..1 unconditionally).
     *  An OFF weight never looks at its band (`distanceWeightScale` returns
     *  1 everywhere when off), so an OFF weight whose band is invalid reads
     *  the band as today's defaults — version 6 with header JSON and
     *  version 5 without alike. */
    @Test
    fun offDistanceWeightWithAnInvalidBandReadsTheDefaults() {
        // Version 6: OFF + zero band → OFF with the default band; the
        // header JSON and the frame after it still read.
        val v6 = writeDwFile(Recording.VERSION, 0, 0f, 0f, 0f)
        try {
            val data = RecordingReader.read(v6.absolutePath)
            assertFalse(data.settings.distanceWeightEnabled)
            assertEquals(4f, data.settings.distanceWeightStartMeters, 0f)
            assertEquals(6f, data.settings.distanceWeightEndMeters, 0f)
            assertEquals(0.25f, data.settings.distanceWeightFloor, 0f)
            assertEquals(4096, data.header!!.voxelCap)
            assertEquals(1, data.packets.size)
        } finally {
            v6.delete()
        }
        // Version 5 (no header JSON): the same fallback.
        val v5 = writeDwFile(Recording.VERSION_5, 0, 0f, 0f, 0f)
        try {
            val data = RecordingReader.read(v5.absolutePath)
            assertFalse(data.settings.distanceWeightEnabled)
            assertEquals(4f, data.settings.distanceWeightStartMeters, 0f)
            assertEquals(6f, data.settings.distanceWeightEndMeters, 0f)
            assertEquals(0.25f, data.settings.distanceWeightFloor, 0f)
            assertNull(data.header)
            assertEquals(1, data.packets.size)
        } finally {
            v5.delete()
        }
    }

    /** A valid band that is not the default stays as recorded even when the
     *  weight is OFF (today's recordings must read unchanged). */
    @Test
    fun offDistanceWeightWithAValidBandKeepsTheBand() {
        val file = writeDwFile(Recording.VERSION, 0, 2f, 3f, 0.5f)
        try {
            val data = RecordingReader.read(file.absolutePath)
            assertFalse(data.settings.distanceWeightEnabled)
            assertEquals(2f, data.settings.distanceWeightStartMeters, 0f)
            assertEquals(3f, data.settings.distanceWeightEndMeters, 0f)
            assertEquals(0.5f, data.settings.distanceWeightFloor, 0f)
            assertEquals(1, data.packets.size)
        } finally {
            file.delete()
        }
    }

    /** With the weight ON an invalid band is still a malformed header. */
    @Test
    fun onDistanceWeightWithAnInvalidBandIsStillRefused() {
        val file = writeDwFile(Recording.VERSION, 1, 0f, 0f, 0f)
        try {
            val ex = assertThrows(RecordingException::class.java) {
                RecordingReader.read(file.absolutePath)
            }
            assertEquals(
                "malformed recording header: distanceWeightStartMeters must be positive",
                ex.message)
        } finally {
            file.delete()
        }
    }

    /** A negative start is not valid either: an OFF weight with start −1
     *  reads the defaults, not the band. */
    @Test
    fun offDistanceWeightWithANegativeStartReadsTheDefaults() {
        val file = writeDwFile(Recording.VERSION, 0, -1f, 6f, 0.25f)
        try {
            val data = RecordingReader.read(file.absolutePath)
            assertFalse(data.settings.distanceWeightEnabled)
            assertEquals(4f, data.settings.distanceWeightStartMeters, 0f)
            assertEquals(6f, data.settings.distanceWeightEndMeters, 0f)
            assertEquals(0.25f, data.settings.distanceWeightFloor, 0f)
            assertEquals(1, data.packets.size)
        } finally {
            file.delete()
        }
    }
}
