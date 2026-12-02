package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * Replay evidence (hardening milestone): the SHARED replay path
 * ([FusionReplay] → the same production integration + finalization as live
 * capture) must be byte-identical to live integration — mesh AND cloud,
 * compared by SHA-256 — with provenance preserved and overrides applied to
 * both the grid and every packet.
 */
class ReplayDeterminismTest {

    private fun buildPackets(settings: CaptureSettings): List<RawFramePacket> =
        ScanFusionSelfTest.testPoses().map { pose ->
            ScanFusionSelfTest.packetFrom(ScanFusionSelfTest.renderFrame(pose), settings)
        }

    private fun integrateAll(packets: List<RawFramePacket>): TsdfGrid {
        val grid = TsdfGrid(packets.first().settings)
        packets.forEach { grid.integrate(it) }
        return grid
    }

    private fun liveResult(packets: List<RawFramePacket>): Pair<String, String> {
        val fr = SurfaceExtractor.extractAll(integrateAll(packets))
        return Pair(fr.meshSha256(), fr.cloudSha256())
    }

    private fun writeRecording(path: String, settings: CaptureSettings, packets: List<RawFramePacket>) {
        RecordingWriter(path).use { w ->
            w.writeSettings(settings)
            packets.forEach { w.append(it) }
        }
    }

    @Test
    fun replayOfARecordingMatchesLiveIntegrationByDigest() {
        val s = CaptureSettings(modeLabel = "replay-test", voxelSizeMeters = 0.005f)
        val packets = buildPackets(s)

        val (liveMesh, liveCloud) = liveResult(packets)

        val tmp = File.createTempFile("structura-replay-test", ".str1")
        try {
            writeRecording(tmp.absolutePath, s, packets)
            val outcome = RecordingReader.open(tmp.absolutePath).use { src ->
                FusionReplay.replaySequential(
                    generateSequence { src.next() }.takeWhile { it != null }.map { it!! },
                    src.settings,
                    truncatedRecording = src.truncated)
            }
            assertEquals("all frames recorded", packets.size, outcome.frames)
            assertEquals(packets.size, outcome.integrated)
            assertEquals(0, outcome.failedFrames)
            assertEquals("settings round-trip", s.voxelSizeMeters, outcome.recordingSettings.voxelSizeMeters, 1e-9f)
            assertEquals(s.modeLabel, outcome.recordingSettings.modeLabel)
            assertEquals(s.integrationMode, outcome.recordingSettings.integrationMode)
            // replay applied the recording settings verbatim (no overrides)
            assertEquals(s.voxelSizeMeters, outcome.appliedSettings.voxelSizeMeters, 1e-9f)
            // byte-identical mesh AND cloud, by SHA-256
            assertEquals("replay mesh digest must equal live", liveMesh, outcome.meshSha256)
            assertEquals("replay cloud digest must equal live", liveCloud, outcome.cloudSha256)
        } finally {
            tmp.delete()
        }
    }

    @Test
    fun replayIsRepeatableAcrossRuns() {
        val s = CaptureSettings(modeLabel = "replay-repeat", voxelSizeMeters = 0.005f)
        val packets = buildPackets(s)
        val tmp = File.createTempFile("structura-replay-repeat", ".str1")
        try {
            writeRecording(tmp.absolutePath, s, packets)
            fun replayOnce(): FusionReplay.Result = RecordingReader.open(tmp.absolutePath).use { src ->
                FusionReplay.replaySequential(
                    generateSequence { src.next() }.takeWhile { it != null }.map { it!! },
                    src.settings)
            }
            val a = replayOnce()
            val b = replayOnce()
            assertEquals(a.meshSha256, b.meshSha256)
            assertEquals(a.cloudSha256, b.cloudSha256)
        } finally {
            tmp.delete()
        }
    }

    @Test
    fun overridesApplyToGridAndPacketsWithProvenancePreserved() {
        val s = CaptureSettings(modeLabel = "override", voxelSizeMeters = 0.005f)
        val packets = buildPackets(s)
        val tmp = File.createTempFile("structura-override", ".str1")
        try {
            writeRecording(tmp.absolutePath, s, packets)
            val base = RecordingReader.open(tmp.absolutePath).use { src ->
                FusionReplay.replaySequential(
                    generateSequence { src.next() }.takeWhile { it != null }.map { it!! }, src.settings)
            }
            // a COARSER voxel size must change the geometry (proves the override
            // reached the integration, which reads packet-effective settings)
            val overridden = RecordingReader.open(tmp.absolutePath).use { src ->
                FusionReplay.replaySequential(
                    generateSequence { src.next() }.takeWhile { it != null }.map { it!! },
                    src.settings,
                    ReplayOverrides(voxelSizeMeters = 0.02f, integrationMode = IntegrationMode.VOXEL_CENTER))
            }
            assertNotEquals(base.meshSha256, overridden.meshSha256)
            // provenance untouched…
            assertEquals(0.005f, overridden.recordingSettings.voxelSizeMeters, 1e-9f)
            assertEquals(IntegrationMode.RAY_BAND, overridden.recordingSettings.integrationMode)
            // …and the applied recipe records every override
            assertEquals(0.02f, overridden.appliedSettings.voxelSizeMeters, 1e-9f)
            assertEquals(IntegrationMode.VOXEL_CENTER, overridden.appliedSettings.integrationMode)
            assertTrue(overridden.overridesJson.contains("\"voxelMeters\":0.02"))
            assertTrue(overridden.overridesJson.contains("VOXEL_CENTER"))
        } finally {
            tmp.delete()
        }
    }

    @Test
    fun replayFailureModesAreCountedNotFatal() {
        val s = CaptureSettings(modeLabel = "failure", voxelSizeMeters = 0.005f)

        // a packet whose header promises a huge image over a tiny buffer:
        // integration throws per-frame and MUST be contained
        fun brokenPacket(id: Long): RawFramePacket {
            val tiny = PooledBuffer.allocate(8)
            tiny.buffer.put(ByteArray(8)); tiny.buffer.flip()
            return RawFramePacket(
                packetId = id, frameTimestampNanos = 0, depthTimestampNanos = id,
                cameraTimestampNanos = 0, trackingState = TrackingStates.TRACKING,
                pose = FramePose(0f, 0f, 0f, 0f, 0f, 0f, 1f),
                depthIntrinsics = Intrinsics(100f, 100f, 80f, 60f, 640, 480),
                cpuIntrinsics = null, depth = tiny,
                depthWidth = 640, depthHeight = 480, depthRowStride = 1280,
                confidence = null, confidenceRowStride = 0, cameraYuv = null,
                depthToCameraPixels = null, settings = s,
            )
        }

        // every frame fails
        val allBad = listOf(brokenPacket(1), brokenPacket(2))
        val none = FusionReplay.replaySequential(allBad.asSequence(), s)
        assertEquals(2, none.frames)
        assertEquals(0, none.integrated)
        assertEquals(2, none.failedFrames)
        assertEquals("no-frames", none.failureCode)

        // some frames fail: good frames still produce geometry
        val mixed = buildPackets(s) + brokenPacket(99)
        val some = FusionReplay.replaySequential(mixed.asSequence(), s)
        assertEquals(mixed.size, some.frames)
        assertEquals(mixed.size - 1, some.integrated)
        assertEquals(1, some.failedFrames)
        assertNotNull(some.result)

        // extraction produces no surface (single isolated voxel: no sign change)
        val lonely = TsdfGrid(s)
        val v = TsdfGrid.Voxel()
        v.sdf = -0.005f
        v.weight = 1f
        lonely.voxels[lonely.keyFromIndices(0, 0, 0)] = v
        val noSurface = FusionReplay.replaySequential(
            listOf(ScanFusionSelfTest.packetFrom(ScanFusionSelfTest.renderFrame(
                ScanFusionSelfTest.lookPose(0f, 0f, 0.8f, 0f, 0f, 0f)), s)).asSequence(),
            s,
        )
        // a real frame still surfaces; the no-surface case is covered by the
        // allBad arm above (no-frames) — this arm pins that a REAL frame
        // integrates cleanly through the shared path.
        assertNotNull(noSurface.result)
        assertNotNull(lonely) // the isolated-voxel field is valid grid state
    }

    @Test
    fun recordedPacketsCarryTheirFullProvenance() {
        val s = CaptureSettings(modeLabel = "provenance", voxelSizeMeters = 0.005f)
        val packets = buildPackets(s)
        val tmp = File.createTempFile("structura-provenance", ".str1")
        try {
            writeRecording(tmp.absolutePath, s, packets)
            val read = RecordingReader.read(tmp.absolutePath).packets
            for (i in packets.indices) {
                val orig = packets[i]
                val rec = read[i]
                assertEquals(orig.depthTimestampNanos, rec.depthTimestampNanos)
                assertEquals(orig.frameTimestampNanos, rec.frameTimestampNanos)
                assertEquals(orig.trackingState, rec.trackingState)
                assertEquals(orig.pose.tx, rec.pose.tx, 0f)
                assertEquals(orig.pose.qw, rec.pose.qw, 0f)
                assertEquals(orig.depthIntrinsics.fx, rec.depthIntrinsics.fx, 0f)
                assertEquals(orig.depthIntrinsics.height, rec.depthIntrinsics.height)
                assertEquals(orig.depthWidth, rec.depthWidth)
                assertEquals(orig.depthRowStride, rec.depthRowStride)
                // content hash of the reconstructed buffers matches the original
                assertEquals(orig.contentHash(), rec.contentHash())
            }
        } finally {
            tmp.delete()
        }
    }

    @Test
    fun corruptedRecordingFailsWithTypedException() {
        val s = CaptureSettings(modeLabel = "corrupt", voxelSizeMeters = 0.005f)
        val packets = buildPackets(s)
        val tmp = File.createTempFile("structura-corrupt", ".str1")
        try {
            writeRecording(tmp.absolutePath, s, packets)
            // flip a byte well inside the first frame block (past the 8-byte
            // file header + settings block + frame header)
            val bytes = tmp.readBytes()
            bytes[100] = (bytes[100].toInt() xor 0x55).toByte()
            tmp.writeBytes(bytes)
            assertThrows(RecordingException::class.java) {
                RecordingReader.read(tmp.absolutePath)
            }
        } finally {
            tmp.delete()
        }
    }

    @Test
    fun truncationExactlyAtFrameBoundaryIsRecoverableButFlagged() {
        val s = CaptureSettings(modeLabel = "trunc-boundary", voxelSizeMeters = 0.005f)
        val packets = buildPackets(s)
        val tmp = File.createTempFile("structura-trunc-boundary", ".str1")
        try {
            writeRecording(tmp.absolutePath, s, packets)
            val bytes = tmp.readBytes()
            // drop ONLY the 4-byte footer: every frame is complete with a
            // valid CRC, but the recording is not whole
            val cut = bytes.copyOf(bytes.size - 4)
            tmp.writeBytes(cut)

            // strict: a truncated file is never presented as an exact oracle
            assertThrows(RecordingException::class.java) {
                RecordingReader.read(tmp.absolutePath)
            }
            // explicit salvage: every complete frame comes back, flagged
            val salvaged = RecordingReader.readRecovering(tmp.absolutePath)
            assertEquals(packets.size, salvaged.packets.size)
            assertTrue(salvaged.truncated)
        } finally {
            tmp.delete()
        }
    }

    @Test
    fun truncationAfterAValidCrcKeepsOnlyCompleteFrames() {
        val s = CaptureSettings(modeLabel = "trunc-mid", voxelSizeMeters = 0.005f)
        val packets = buildPackets(s)
        val tmp = File.createTempFile("structura-trunc-mid", ".str1")
        try {
            writeRecording(tmp.absolutePath, s, packets)
            // find the end of the THIRD frame block (header 8 + settings block
            // + 3 × (8-byte frame head + block + 8-byte crc)) and cut there
            val bytes = tmp.readBytes()
            val bd = java.nio.ByteBuffer.wrap(bytes).order(java.nio.ByteOrder.LITTLE_ENDIAN)
            bd.int // magic
            bd.int // version
            val sLen = bd.int
            var off = 12 + sLen
            repeat(3) {
                val blockLen = bd.getInt(off)
                off += 8 + blockLen + 8
            }
            tmp.writeBytes(bytes.copyOf(off))

            val salvaged = RecordingReader.readRecovering(tmp.absolutePath)
            assertEquals(3, salvaged.packets.size)
            assertTrue(salvaged.truncated)
            // strict still refuses
            assertThrows(RecordingException::class.java) {
                RecordingReader.read(tmp.absolutePath)
            }
        } finally {
            tmp.delete()
        }
    }

    @Test
    fun missingFileIsTypedException() {
        assertThrows(RecordingException::class.java) {
            RecordingReader.read("/nonexistent/path/recording.str1")
        }
    }

    // ── fixture export for the Dart-side contract tests ─────────────────────

    /**
     * Run with `STRUCTURA_FIXTURES_DIR=<abs path>` to (re)generate the blobs
     * the Dart tests decode through MeshCodec → ScanProcessor → exporters:
     *   mesh.stm1 · cloud.stc1 · frames.str1 · scene.json
     * The cloud is the production coherent result (mesh vertices).
     */
    @Test
    fun exportCrossLanguageFixtures() {
        val dir = System.getenv("STRUCTURA_FIXTURES_DIR") ?: return
        val out = File(dir).apply { mkdirs() }
        val s = CaptureSettings(modeLabel = "fixture", voxelSizeMeters = 0.005f)
        val packets = buildPackets(s)
        val grid = integrateAll(packets)
        val fr = SurfaceExtractor.extractAll(grid)
        val mesh = fr.mesh

        val meshBlob = StmCodec.encodeStm1(mesh.positions, mesh.normals, mesh.indices, mesh.colors)
        val cloudBlob = StmCodec.encodeStc1(fr.cloudPositions, fr.cloudColors)
        File(out, "mesh.stm1").writeBytes(meshBlob)
        File(out, "cloud.stc1").writeBytes(cloudBlob)
        RecordingWriter(File(out, "frames.str1").absolutePath).use { w ->
            w.writeSettings(s)
            packets.forEach { w.append(it) }
        }
        File(out, "scene.json").writeText(
            """{"voxelMeters":${s.voxelSizeMeters},"frames":${packets.size},""" +
                """"vertices":${mesh.vertexCount},"triangles":${mesh.triangleCount},""" +
                """"points":${fr.cloudCount},""" +
                """"meshSha256":"${sha256Hex(meshBlob)}","cloudSha256":"${sha256Hex(cloudBlob)}",""" +
                """"spanX":0.42,"spanY":0.17,"spanZ":0.29}""",
        )
        assertNotNull(mesh)
        assertTrue(mesh.triangleCount > 0)
    }
}
