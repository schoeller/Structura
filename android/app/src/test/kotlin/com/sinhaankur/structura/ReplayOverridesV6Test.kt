package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * Replay overrides of contract section 5, D-6 (voxelCap, confidenceMode,
 * poseCorrection): each override shows up in the result's diagnostics, a
 * small cap refuses NEW voxels while integration continues into existing
 * ones, and a recorded pose-correction section changes the fused geometry
 * ONLY when the override is on.
 */
class ReplayOverridesV6Test {

    private fun buildPackets(settings: CaptureSettings): List<RawFramePacket> =
        ScanFusionSelfTest.testPoses().map { pose ->
            ScanFusionSelfTest.packetFrom(ScanFusionSelfTest.renderFrame(pose), settings)
        }

    private fun writeRecording(path: String, settings: CaptureSettings, packets: List<RawFramePacket>) {
        RecordingWriter(path).use { w ->
            w.writeSettings(settings)
            packets.forEach { w.append(it) }
        }
    }

    private fun replay(path: File, overrides: ReplayOverrides = ReplayOverrides()): FusionReplay.Result =
        RecordingReader.open(path.absolutePath).use { src ->
            FusionReplay.replaySequential(
                generateSequence { src.next() }.takeWhile { it != null }.map { it!! },
                src.settings, overrides)
        }

    @Test
    fun effectiveSettingsDiagnosticsShowEachOverride() {
        val s = CaptureSettings(modeLabel = "override-v6", voxelSizeMeters = 0.01f)
        val tmp = File.createTempFile("structura-override-v6", ".str1")
        try {
            writeRecording(tmp.absolutePath, s, buildPackets(s))
            val outcome = replay(tmp, ReplayOverrides(
                voxelCap = 777_777,
                confidenceMode = ConfidenceMode.SOFT,
                poseCorrection = false))
            // The APPLIED settings carry every override; the recorded settings
            // stay untouched provenance.
            assertEquals(777_777, outcome.appliedSettings.hardVoxelCap)
            assertEquals(ConfidenceMode.SOFT, outcome.appliedSettings.confidenceMode)
            assertEquals(s.hardVoxelCap, outcome.recordingSettings.hardVoxelCap)
            assertEquals(s.confidenceMode, outcome.recordingSettings.confidenceMode)
            // The report names each applied override explicitly.
            val report = outcome.reportJson()
            assertTrue(report.contains("\"voxelCap\":777777"))
            assertTrue(report.contains("\"confidenceMode\":\"SOFT\""))
            // No correction ran (override off) — the diagnostics say so.
            assertTrue(report.contains("\"poseCorrectedFrames\":0"))
            assertEquals(0, outcome.poseCorrectedFrames)
        } finally {
            tmp.delete()
        }
    }

    /** Review F-9: the v6 header's voxelCap/confidenceMode/poseCorrection
     *  are replay DEFAULTS — the report lists them under `headerDefaults`
     *  and `overrides` keeps only what the caller passed. */
    @Test
    fun headerSuppliedValuesAreReportedAsDefaultsNotOverrides() {
        val s = CaptureSettings(modeLabel = "header-defaults-v6", voxelSizeMeters = 0.01f)
        val tmp = File.createTempFile("structura-header-defaults", ".str1")
        try {
            writeRecording(tmp.absolutePath, s, buildPackets(s))
            val overrides = ReplayOverrides(voxelCap = 777_777).withHeaderDefaults(
                RecordingHeader.parse(
                    """{"voxelCap":4096,"confidenceMode":"SOFT","poseCorrection":true}"""))
            val outcome = replay(tmp, overrides)
            // The explicit argument wins over the header; the header's keys
            // still apply where no argument was given.
            assertEquals(777_777, outcome.appliedSettings.hardVoxelCap)
            assertEquals(ConfidenceMode.SOFT, outcome.appliedSettings.confidenceMode)
            val report = outcome.reportJson()
            val overridesJson = report
                .substringAfter("\"overrides\":").substringBefore(",\"headerDefaults\"")
            assertEquals("""{"voxelCap":777777}""", overridesJson)
            val defaultsJson = report
                .substringAfter("\"headerDefaults\":").substringBefore(",\"poseCorrectedFrames\"")
            assertEquals("""{"confidenceMode":"SOFT","poseCorrection":true}""", defaultsJson)
            // No header → no defaults; the overrides JSON is unchanged.
            val plain = replay(tmp, ReplayOverrides(voxelCap = 555_555))
            val plainReport = plain.reportJson()
            assertEquals(
                """{"voxelCap":555555}""",
                plainReport.substringAfter("\"overrides\":").substringBefore(",\"headerDefaults\""))
            assertTrue(plainReport.contains("\"headerDefaults\":{}"))
        } finally {
            tmp.delete()
        }
    }

    /** Constant-depth wall packet at z = 1 m (32x24, no conf); when
     *  [corrected] is given the packet carries a v6 pose-fix section. */
    private fun wallPacket(settings: CaptureSettings, ts: Long, corrected: FramePose? = null): RawFramePacket {
        val w = 32; val h = 24
        val depth = PooledBuffer.allocate(w * 2 * h)
        for (i in 0 until w * h) {
            depth.buffer.put((1000 and 0xFF).toByte())
            depth.buffer.put(((1000 shr 8) and 0xFF).toByte())
        }
        depth.buffer.flip()
        return RawFramePacket(
            packetId = ts, frameTimestampNanos = ts, depthTimestampNanos = ts,
            cameraTimestampNanos = 0, trackingState = TrackingStates.TRACKING,
            pose = FramePose(0f, 0f, 0f, 0f, 0f, 0f, 1f),
            depthIntrinsics = Intrinsics(100f, 100f, w / 2f, h / 2f, w, h),
            cpuIntrinsics = null, depth = depth, depthWidth = w, depthHeight = h,
            depthRowStride = w * 2, confidence = null, confidenceRowStride = 0,
            cameraYuv = null, depthToCameraPixels = null, settings = settings,
            poseFix = corrected?.let { c ->
                // Carried-over floor fit (source 0): the correction the
                // replay must apply ONLY under the override.
                PoseFixSample(
                    correctedPose = c,
                    floorNormal = floatArrayOf(0f, 1f, 0f),
                    floorOffset = -1f, source = 0, inliers = 0)
            })
    }

    @Test
    fun smallCapRefusesNewVoxelsAndStillIntegratesIntoExistingOnes() {
        val s = CaptureSettings(
            modeLabel = "cap-override", voxelSizeMeters = 0.01f,
            minDepthMeters = 0.2f, maxDepthMeters = 3f, minConfidence = 0)
        val frames = (1L..3L).map { wallPacket(s, it) }
        val tmp = File.createTempFile("structura-cap-override", ".str1")
        try {
            writeRecording(tmp.absolutePath, s, frames)
            val uncapped = replay(tmp)
            assertTrue("uncapped grid holds hundreds of voxels", uncapped.voxels > 100)
            // The override cap sits BELOW the natural fill: new voxels are
            // refused at exactly the cap, while every frame still integrated
            // (refinement of existing voxels continues — no frame is dropped).
            val capped = replay(tmp, ReplayOverrides(voxelCap = 40))
            assertEquals(frames.size, capped.integrated)
            assertEquals(0, capped.failedFrames)
            assertEquals(40, capped.voxels)
            assertEquals(40, capped.appliedSettings.hardVoxelCap)
            assertTrue(capped.voxels < uncapped.voxels)
            val report = capped.reportJson()
            assertTrue(report.contains("\"voxelCap\":40"))
        } finally {
            tmp.delete()
        }
    }

    @Test
    fun recordedPoseCorrectionChangesFusionOnlyWhenOverrideTrue() {
        val s = CaptureSettings(modeLabel = "pose-fix", voxelSizeMeters = 0.01f)
        // The self-test scene fuses into a real surface (a one-sided wall band
        // has no SDF sign change and would extract nothing). Every packet
        // EXCEPT the second records a corrected pose 5 cm along +x — at
        // 10 mm voxels a different fused field.
        val packets = buildPackets(s).mapIndexed { i, p ->
            if (i == 1) p else p.withAddedPoseFix(s, p)
        }
        val tmp = File.createTempFile("structura-pose-fix", ".str1")
        try {
            writeRecording(tmp.absolutePath, s, packets)
            // Off (explicit false) and absent behave identically: the recorded
            // sections are provenance, not applied.
            val plain = replay(tmp)
            val off = replay(tmp, ReplayOverrides(poseCorrection = false))
            assertEquals(plain.meshSha256, off.meshSha256)
            assertEquals(plain.cloudSha256, off.cloudSha256)
            assertEquals(0, off.poseCorrectedFrames)
            // On: every corrected frame integrates with its recorded pose — a
            // different geometry, and the diagnostics count exactly those.
            val on = replay(tmp, ReplayOverrides(poseCorrection = true))
            assertEquals(packets.size - 1, on.poseCorrectedFrames)
            assertTrue(on.reportJson().contains("\"poseCorrectedFrames\":${packets.size - 1}"))
            assertNotEquals("corrected poses must fuse differently", plain.meshSha256, on.meshSha256)
            assertNotEquals(plain.cloudSha256, on.cloudSha256)
        } finally {
            tmp.delete()
        }
    }

    @Test
    fun replayArgsOfTheWrongTypeAreRefusedNotDropped() {
        // Review F-3: a wrong type is a typed error, never silently "absent"
        // (the old `as?` parsing turned a string voxelCap into "absent" and a
        // string poseCorrection into the default false).
        fun refused(vararg pairs: Pair<String, Any?>): String =
            assertThrows(ReplayArgsException::class.java) {
                parseReplayOverrides(linkedMapOf(*pairs))
            }.message!!
        // voxelCap: a string, 1.9 and a bool are all refused.
        assertEquals("voxelCap must be a whole number: 12", refused("voxelCap" to "12"))
        assertEquals("voxelCap must be a whole number: 1.9", refused("voxelCap" to 1.9))
        assertEquals("voxelCap must be a whole number: true", refused("voxelCap" to true))
        // poseCorrection: a string and 1 are refused.
        assertEquals("poseCorrection must be a bool: true", refused("poseCorrection" to "true"))
        assertEquals("poseCorrection must be a bool: 1", refused("poseCorrection" to 1))
        // The argument path's existing typed refusals stand unchanged.
        assertEquals("voxelCap must be an integer above 0: 0", refused("voxelCap" to 0))
        assertEquals("unknown confidenceMode: SIDEWAYS (use HARD or SOFT)",
            refused("confidenceMode" to "SIDEWAYS"))
        // An explicit null counts as absent.
        val absent = parseReplayOverrides(linkedMapOf("voxelCap" to null, "poseCorrection" to null))
        assertNull(absent.voxelCap)
        assertNull(absent.poseCorrection)
        assertFalse(absent.any)
        // The whole number 2.0 IS a whole number; a Long rides through; the
        // accepted types parse into the overrides.
        assertEquals(2, parseReplayOverrides(mapOf("voxelCap" to 2.0)).voxelCap)
        val parsed = parseReplayOverrides(
            mapOf("voxelCap" to 40L, "poseCorrection" to true, "voxelSize" to 0.03))
        assertEquals(40, parsed.voxelCap)
        assertEquals(true, parsed.poseCorrection)
        assertEquals(0.03f, parsed.voxelSizeMeters)
    }

    @Test
    fun nanAndInfinityReplayArgsAreRefusedAsNonFinite() {
        // B-0c: NaN and ±Infinity rode `is Number -> v.toFloat()` straight
        // through. The typed requires downstream stop them only PARTLY:
        // +Infinity passes every `>=`/`>` gate (maxWeight silently disables
        // the weight cap; the edge thresholds and the distance-weight band
        // go degenerate) and bare `Infinity` lands in the settings JSON —
        // invalid JSON in the report. Refused at the parser, in its style.
        fun refused(vararg pairs: Pair<String, Any?>): String =
            assertThrows(ReplayArgsException::class.java) {
                parseReplayOverrides(linkedMapOf(*pairs))
            }.message!!
        assertEquals("maxWeight must be a finite number: Infinity",
            refused("maxWeight" to Float.POSITIVE_INFINITY))
        assertEquals("maxWeight must be a finite number: -Infinity",
            refused("maxWeight" to Float.NEGATIVE_INFINITY))
        assertEquals("voxelSize must be a finite number: NaN",
            refused("voxelSize" to Float.NaN))
        assertEquals("voxelSize must be a finite number: NaN",
            refused("voxelSize" to Double.NaN))
        // Every float override goes through the same choke point.
        for (key in listOf("minDepth", "maxDepth", "minIncidenceCos", "edgeWeight",
                "edgeThresholdRelative", "edgeThresholdMinMeters",
                "missingConfidenceWeight", "confidenceSoftExponent",
                "confidenceSoftFloor", "distanceWeightStartMeters",
                "distanceWeightEndMeters", "distanceWeightFloor")) {
            assertEquals("$key must be a finite number: Infinity",
                refused(key to Double.POSITIVE_INFINITY))
            assertEquals("$key must be a finite number: NaN",
                refused(key to Double.NaN))
        }
        // `whole()` keys already refused non-finite values on their own.
        assertEquals("minConfidence must be a whole number: NaN",
            refused("minConfidence" to Double.NaN))
        assertEquals("voxelCap must be a whole number: Infinity",
            refused("voxelCap" to Double.POSITIVE_INFINITY))
        // Finite values still parse.
        assertEquals(25f, parseReplayOverrides(mapOf("maxWeight" to 25.0)).maxWeight)
    }

    /** The packet with a v6 pose-fix section whose corrected pose is the
     *  packet's own pose pushed 5 cm along +x. */
    private fun RawFramePacket.withAddedPoseFix(settings: CaptureSettings, own: RawFramePacket): RawFramePacket {
        val ownPose = own.pose
        return RawFramePacket(
            packetId = packetId, frameTimestampNanos = frameTimestampNanos,
            depthTimestampNanos = depthTimestampNanos,
            cameraTimestampNanos = cameraTimestampNanos,
            trackingState = trackingState, pose = pose,
            depthIntrinsics = depthIntrinsics, cpuIntrinsics = null,
            depth = depth, depthWidth = depthWidth, depthHeight = depthHeight,
            depthRowStride = depthRowStride, confidence = null,
            confidenceRowStride = 0, cameraYuv = null,
            depthToCameraPixels = null, settings = settings,
            poseFix = PoseFixSample(
                correctedPose = FramePose(
                    ownPose.tx + 0.05f, ownPose.ty, ownPose.tz,
                    ownPose.qx, ownPose.qy, ownPose.qz, ownPose.qw),
                floorNormal = floatArrayOf(0f, 1f, 0f),
                floorOffset = -1f, source = 1, inliers = 320))
    }
}
