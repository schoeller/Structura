package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * STR1 settings version 5: the four distance-weight settings a replay needs
 * to discount far depth exactly as the capture did
 * ([CaptureSettings.distanceWeightEnabled],
 * [CaptureSettings.distanceWeightStartMeters],
 * [CaptureSettings.distanceWeightEndMeters],
 * [CaptureSettings.distanceWeightFloor]) round-trip through the settings
 * block, every older version still reads (with today's defaults for the
 * fields it predates), and the version 4 gate settings keep round-tripping.
 */
class RecordingSettingsVersionTest {

    private val W = 32
    private val H = 24

    /** Non-default value for EVERY one of the seven version 4 fields. */
    private val nonDefault = CaptureSettings(
        modeLabel = "settings-v4",
        voxelSizeMeters = 0.01f,
        minConfidence = 128,
        edgeThresholdRelative = 0.075f,
        edgeThresholdMinMeters = 0.021f,
        missingConfidenceWeight = 0.25f,
        rejectStalePoseDepthPairs = false,
        confidenceMode = ConfidenceMode.SOFT,
        confidenceSoftExponent = 2.5f,
        confidenceSoftFloor = 0.4f,
    )

    /** Non-default value for EVERY one of the four version 5 fields. */
    private val distanceNonDefault = CaptureSettings(
        modeLabel = "settings-v5",
        distanceWeightEnabled = false,
        distanceWeightStartMeters = 2.5f,
        distanceWeightEndMeters = 5f,
        distanceWeightFloor = 0.1f,
    )

    private fun tempRecording(name: String): File = File.createTempFile(name, ".str1")

    private fun cleanup(file: File) {
        File(file.parent, file.name + ".partial").delete()
        File(file.parent, file.name + ".meta.json").delete()
        file.delete()
    }

    /** Constant-depth wall with a constant confidence byte. */
    private fun wallPacket(settings: CaptureSettings, depthTs: Long, confidence: Int): RawFramePacket {
        val depth = PooledBuffer.allocate(W * 2 * H)
        val mm = 1000
        for (i in 0 until W * H) {
            depth.buffer.put((mm and 0xFF).toByte())
            depth.buffer.put(((mm shr 8) and 0xFF).toByte())
        }
        depth.buffer.flip()
        val conf = PooledBuffer.allocate(W * H).apply {
            buffer.put(ByteArray(W * H) { confidence.toByte() })
            buffer.flip()
        }
        return RawFramePacket(
            packetId = depthTs,
            frameTimestampNanos = depthTs,
            depthTimestampNanos = depthTs,
            cameraTimestampNanos = 0,
            trackingState = TrackingStates.TRACKING,
            pose = FramePose(0f, 0f, 0f, 0f, 0f, 0f, 1f),
            depthIntrinsics = Intrinsics(100f, 100f, W / 2f, H / 2f, W, H),
            cpuIntrinsics = null,
            depth = depth,
            depthWidth = W,
            depthHeight = H,
            depthRowStride = W * 2,
            confidence = conf,
            confidenceRowStride = W,
            cameraYuv = null,
            depthToCameraPixels = null,
            settings = settings,
        )
    }

    /**
     * The self-test box seen from every face, every pixel carrying
     * confidence 40 (below the recorded cutoff of 128): a closed surface
     * Surface Nets can mesh — but only when the pixels are not rejected.
     */
    private fun boxPackets(): List<RawFramePacket> {
        val poses = ScanFusionSelfTest.testPoses()
        return poses.mapIndexed { index, pose ->
            val frame = ScanFusionSelfTest.renderFrame(pose)
            val w = ScanFusionSelfTest.W
            val h = ScanFusionSelfTest.H
            val depth = PooledBuffer.allocate(frame.depth.size).apply {
                buffer.put(frame.depth); buffer.flip()
            }
            val conf = PooledBuffer.allocate(w * h).apply {
                buffer.put(ByteArray(w * h) { 40.toByte() }); buffer.flip()
            }
            val timestamp = index + 1L
            RawFramePacket(
                packetId = timestamp,
                frameTimestampNanos = timestamp,
                depthTimestampNanos = timestamp,
                cameraTimestampNanos = 0,
                trackingState = TrackingStates.TRACKING,
                pose = pose,
                depthIntrinsics = Intrinsics(
                    ScanFusionSelfTest.FX, ScanFusionSelfTest.FY,
                    ScanFusionSelfTest.CX, ScanFusionSelfTest.CY, w, h),
                cpuIntrinsics = null,
                depth = depth,
                depthWidth = w,
                depthHeight = h,
                depthRowStride = w * 2,
                confidence = conf,
                confidenceRowStride = w,
                cameraYuv = null,
                depthToCameraPixels = null,
                settings = nonDefault,
            )
        }
    }

    @Test
    fun newRecordingsCarrySettingsVersion5() {
        assertEquals(5, Recording.VERSION)
        assertEquals(4, Recording.VERSION_4)
        val file = tempRecording("structura-settings-version")
        try {
            RecordingWriter(file.absolutePath).use { it.writeSettings(CaptureSettings()) }
            val version = ByteBuffer.wrap(file.readBytes()).order(ByteOrder.LITTLE_ENDIAN).getInt(4)
            assertEquals(Recording.VERSION_5, version)
        } finally {
            cleanup(file)
        }
    }

    @Test
    fun theDistanceWeightSettingsRoundTrip() {
        val file = tempRecording("structura-settings-v5-roundtrip")
        try {
            val packets = listOf(
                wallPacket(distanceNonDefault, 1_000_000_000L, 200),
                wallPacket(distanceNonDefault, 1_033_000_000L, 200),
            )
            RecordingWriter(file.absolutePath).use { w ->
                w.writeSettings(distanceNonDefault)
                packets.forEach { w.append(it) }
            }
            val data = RecordingReader.read(file.absolutePath)
            val s = data.settings
            assertEquals(distanceNonDefault.modeLabel, s.modeLabel)
            assertEquals(distanceNonDefault.distanceWeightEnabled, s.distanceWeightEnabled)
            assertEquals(distanceNonDefault.distanceWeightStartMeters,
                s.distanceWeightStartMeters, 0f)
            assertEquals(distanceNonDefault.distanceWeightEndMeters,
                s.distanceWeightEndMeters, 0f)
            assertEquals(distanceNonDefault.distanceWeightFloor,
                s.distanceWeightFloor, 0f)
            // Every one of them is a NON-default value, so the equality above
            // cannot be satisfied by the reader falling back to the defaults.
            val defaults = CaptureSettings()
            assertTrue(defaults.distanceWeightEnabled != s.distanceWeightEnabled)
            assertTrue(defaults.distanceWeightStartMeters != s.distanceWeightStartMeters)
            assertTrue(defaults.distanceWeightEndMeters != s.distanceWeightEndMeters)
            assertTrue(defaults.distanceWeightFloor != s.distanceWeightFloor)
            assertEquals(2, data.packets.size)
            assertTrue(!data.truncated)
        } finally {
            cleanup(file)
        }
    }

    @Test
    fun theSevenFusionSettingsRoundTrip() {
        val file = tempRecording("structura-settings-v4-roundtrip")
        try {
            val packets = listOf(
                wallPacket(nonDefault, 1_000_000_000L, 40),
                wallPacket(nonDefault, 1_033_000_000L, 40),
            )
            RecordingWriter(file.absolutePath).use { w ->
                w.writeSettings(nonDefault)
                packets.forEach { w.append(it) }
            }
            val data = RecordingReader.read(file.absolutePath)
            val s = data.settings
            assertEquals("settings round-trip", nonDefault.modeLabel, s.modeLabel)
            assertEquals(nonDefault.edgeThresholdRelative, s.edgeThresholdRelative, 0f)
            assertEquals(nonDefault.edgeThresholdMinMeters, s.edgeThresholdMinMeters, 0f)
            assertEquals(nonDefault.missingConfidenceWeight, s.missingConfidenceWeight, 0f)
            assertEquals(nonDefault.rejectStalePoseDepthPairs, s.rejectStalePoseDepthPairs)
            assertEquals(nonDefault.confidenceMode, s.confidenceMode)
            assertEquals(nonDefault.confidenceSoftExponent, s.confidenceSoftExponent, 0f)
            assertEquals(nonDefault.confidenceSoftFloor, s.confidenceSoftFloor, 0f)
            // Every one of them is a NON-default value, so the equality above
            // cannot be satisfied by the reader falling back to the defaults.
            val defaults = CaptureSettings()
            assertTrue(defaults.edgeThresholdRelative != s.edgeThresholdRelative)
            assertTrue(defaults.edgeThresholdMinMeters != s.edgeThresholdMinMeters)
            assertTrue(defaults.missingConfidenceWeight != s.missingConfidenceWeight)
            assertTrue(defaults.rejectStalePoseDepthPairs != s.rejectStalePoseDepthPairs)
            assertTrue(defaults.confidenceMode != s.confidenceMode)
            assertTrue(defaults.confidenceSoftExponent != s.confidenceSoftExponent)
            assertTrue(defaults.confidenceSoftFloor != s.confidenceSoftFloor)
            // The fields version 3 already carried are untouched.
            assertEquals(defaults.liveSnapshotFrames, s.liveSnapshotFrames)
            assertEquals(nonDefault.minConfidence, s.minConfidence)
            assertEquals(2, data.packets.size)
            assertTrue(!data.truncated)
        } finally {
            cleanup(file)
        }
    }

    @Test
    fun replayIntegratesWithTheStoredSettingsNotTodaysDefaults() {
        val file = tempRecording("structura-settings-v4-replay")
        try {
            // A wall whose every pixel carries confidence 40 — below the
            // recorded cutoff of 128. Under the recorded SOFT mode nothing is
            // rejected for confidence and the wall is fused; under today's
            // HARD default every pixel is refused and the grid stays empty.
            val packets = boxPackets()
            RecordingWriter(file.absolutePath).use { w ->
                w.writeSettings(nonDefault)
                packets.forEach { w.append(it) }
            }
            val outcome = RecordingReader.open(file.absolutePath).use { src ->
                FusionReplay.replaySequential(src)
            }
            assertEquals("no override: the stored recipe is the applied recipe",
                ConfidenceMode.SOFT, outcome.appliedSettings.confidenceMode)
            assertEquals(nonDefault.edgeThresholdRelative, outcome.appliedSettings.edgeThresholdRelative, 0f)
            assertEquals(nonDefault.confidenceSoftExponent, outcome.appliedSettings.confidenceSoftExponent, 0f)
            assertEquals("{}", outcome.overridesJson)
            assertNull("the recorded SOFT mode fuses the low-confidence wall",
                outcome.failureCode)
            assertNotNull(outcome.result)

            // Control: the SAME frames under today's default HARD mode fuse
            // nothing — so the outcome above really came from the stored value.
            val hard = RecordingReader.open(file.absolutePath).use { src ->
                FusionReplay.replaySequential(src, ReplayOverrides(confidenceMode = ConfidenceMode.HARD))
            }
            assertEquals("no-frames", hard.failureCode)
        } finally {
            cleanup(file)
        }
    }

    /** A synthetic version 3 settings block: the layout before version 4
     *  appended the fusion gate settings. */
    private fun writeV3Recording(file: File, settings: CaptureSettings) {
        val mode = settings.modeLabel.toByteArray(Charsets.UTF_8)
        val fields = ByteBuffer.allocate(mode.size + 47).order(ByteOrder.LITTLE_ENDIAN)
        fields.putInt(mode.size).put(mode)
        fields.putFloat(settings.voxelSizeMeters)
        fields.putFloat(settings.minDepthMeters)
        fields.putFloat(settings.maxDepthMeters)
        fields.putFloat(settings.maxWeight)
        fields.putInt(settings.hardVoxelCap)
        fields.putInt(settings.depthStepPixels)
        fields.putInt(settings.minConfidence)
        fields.put(if (settings.incidenceEnabled) 1 else 0)
        fields.putFloat(settings.minIncidenceCos)
        fields.put(0) // edgePolicy KEEP
        fields.putFloat(settings.edgeWeight)
        fields.put(0) // RAY_BAND
        fields.putInt(settings.liveSnapshotFrames)
        val body = ByteBuffer.allocate(12 + fields.position() + 4).order(ByteOrder.LITTLE_ENDIAN)
        body.putInt(Recording.MAGIC)
        body.putInt(Recording.VERSION_3)
        body.putInt(fields.position())
        body.put(fields.array())
        body.putInt(Recording.FOOTER)
        file.writeBytes(body.array())
    }

    @Test
    fun version3BlockStillReadsWithTodaysDefaultsForTheLaterFields() {
        val file = tempRecording("structura-settings-v3-legacy")
        try {
            writeV3Recording(file, CaptureSettings(modeLabel = "legacy-v3", liveSnapshotFrames = 7))
            val data = RecordingReader.read(file.absolutePath)
            val s = data.settings
            assertTrue(data.packets.isEmpty())
            assertTrue(!data.truncated)
            assertEquals("legacy-v3", s.modeLabel)
            assertEquals("the version 3 field it does carry", 7, s.liveSnapshotFrames)
            // …and the version 4/5 fields as today's defaults.
            val defaults = CaptureSettings()
            assertEquals(defaults.edgeThresholdRelative, s.edgeThresholdRelative, 0f)
            assertEquals(defaults.edgeThresholdMinMeters, s.edgeThresholdMinMeters, 0f)
            assertEquals(defaults.missingConfidenceWeight, s.missingConfidenceWeight, 0f)
            assertEquals(defaults.rejectStalePoseDepthPairs, s.rejectStalePoseDepthPairs)
            assertEquals(defaults.confidenceMode, s.confidenceMode)
            assertEquals(defaults.confidenceSoftExponent, s.confidenceSoftExponent, 0f)
            assertEquals(defaults.confidenceSoftFloor, s.confidenceSoftFloor, 0f)
            assertEquals(defaults.distanceWeightEnabled, s.distanceWeightEnabled)
            assertEquals(defaults.distanceWeightStartMeters, s.distanceWeightStartMeters, 0f)
            assertEquals(defaults.distanceWeightEndMeters, s.distanceWeightEndMeters, 0f)
            assertEquals(defaults.distanceWeightFloor, s.distanceWeightFloor, 0f)
        } finally {
            cleanup(file)
        }
    }

    @Test
    fun unknownFutureVersionIsStillRefused() {
        val file = tempRecording("structura-settings-v99")
        try {
            val body = ByteArrayOutputStream()
            body.write(ByteBuffer.allocate(8).order(ByteOrder.LITTLE_ENDIAN)
                .putInt(Recording.MAGIC).putInt(99).array())
            file.writeBytes(body.toByteArray())
            org.junit.Assert.assertThrows(RecordingException::class.java) {
                RecordingReader.read(file.absolutePath)
            }
        } finally {
            cleanup(file)
        }
    }
}
