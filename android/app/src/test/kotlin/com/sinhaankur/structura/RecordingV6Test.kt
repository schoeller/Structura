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
}
