package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.Assert.assertNotNull
import java.io.File

/**
 * Milestone 7 tests: opt-in STR1 recording + deterministic replay through the
 * production grid, extractors and encoders. A replay of a recording must be
 * byte-identical to the live integration — the recording is a geometry golden
 * (unlike ARCore MP4 playback, which is not).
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

    private fun meshBlob(grid: TsdfGrid): ByteArray {
        val mesh = SurfaceExtractor.extract(grid)
        return StmCodec.encodeStm1(mesh.positions, mesh.normals, mesh.indices, mesh.colors)
    }

    @Test
    fun replayOfARecordingIsByteIdenticalToLiveIntegration() {
        val s = CaptureSettings(modeLabel = "replay-test", voxelSizeMeters = 0.005f)
        val packets = buildPackets(s)

        val liveBlob = meshBlob(integrateAll(packets))

        val tmp = File.createTempFile("structura-replay-test", ".str1")
        try {
            RecordingWriter(tmp.absolutePath).use { w ->
                w.writeSettings(s)
                packets.forEach { w.append(it) }
            }
            val data = RecordingReader.read(tmp.absolutePath)
            assertEquals("all frames recorded", packets.size, data.packets.size)
            assertEquals("settings round-trip", s.voxelSizeMeters, data.settings.voxelSizeMeters, 1e-9f)
            assertEquals(s.modeLabel, data.settings.modeLabel)
            assertEquals(s.minConfidence, data.settings.minConfidence)
            assertEquals(s.integrationMode, data.settings.integrationMode)

            val replayGrid = TsdfGrid(data.settings)
            data.packets.forEach { replayGrid.integrate(it) }
            val replayBlob = meshBlob(replayGrid)

            assertTrue(
                "replay mesh blob must be byte-identical to the live run " +
                    "(live ${liveBlob.size} B vs replay ${replayBlob.size} B)",
                liveBlob.contentEquals(replayBlob),
            )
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
            RecordingWriter(tmp.absolutePath).use { w ->
                w.writeSettings(s)
                packets.forEach { w.append(it) }
            }
            val blob1 = meshBlob(integrateAll(RecordingReader.read(tmp.absolutePath).packets))
            val blob2 = meshBlob(integrateAll(RecordingReader.read(tmp.absolutePath).packets))
            assertTrue(blob1.contentEquals(blob2))
        } finally {
            tmp.delete()
        }
    }

    @Test
    fun recordedPacketsCarryTheirFullProvenance() {
        val s = CaptureSettings(modeLabel = "provenance", voxelSizeMeters = 0.005f)
        val packets = buildPackets(s)
        val tmp = File.createTempFile("structura-provenance", ".str1")
        try {
            RecordingWriter(tmp.absolutePath).use { w ->
                w.writeSettings(s)
                packets.forEach { w.append(it) }
            }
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
            RecordingWriter(tmp.absolutePath).use { w ->
                w.writeSettings(s)
                packets.forEach { w.append(it) }
            }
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
    fun truncatedRecordingIsRejectedNotGarbled() {
        val s = CaptureSettings(modeLabel = "trunc", voxelSizeMeters = 0.005f)
        val packets = buildPackets(s)
        val tmp = File.createTempFile("structura-trunc", ".str1")
        try {
            RecordingWriter(tmp.absolutePath).use { w ->
                w.writeSettings(s)
                packets.forEach { w.append(it) }
            }
            val bytes = tmp.readBytes()
            tmp.writeBytes(bytes.copyOf(bytes.size / 2))
            // A truncated file must either fail with the typed exception or
            // parse to strictly fewer frames — it must never pretend to be
            // a complete recording.
            val data = try {
                RecordingReader.read(tmp.absolutePath)
            } catch (e: RecordingException) {
                null
            }
            assertTrue(
                "truncated read yields fewer frames than recorded",
                data == null || data.packets.size < packets.size,
            )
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
     */
    @Test
    fun exportCrossLanguageFixtures() {
        val dir = System.getenv("STRUCTURA_FIXTURES_DIR") ?: return
        val out = File(dir).apply { mkdirs() }
        val s = CaptureSettings(modeLabel = "fixture", voxelSizeMeters = 0.005f)
        val packets = buildPackets(s)
        val grid = integrateAll(packets)
        val mesh = SurfaceExtractor.extract(grid)
        val (positions, colors) = SurfaceExtractor.packSurfaceCloud(grid)

        File(out, "mesh.stm1").writeBytes(
            StmCodec.encodeStm1(mesh.positions, mesh.normals, mesh.indices, mesh.colors))
        File(out, "cloud.stc1").writeBytes(StmCodec.encodeStc1(positions, colors))
        RecordingWriter(File(out, "frames.str1").absolutePath).use { w ->
            w.writeSettings(s)
            packets.forEach { w.append(it) }
        }
        File(out, "scene.json").writeText(
            """{"voxelMeters":${s.voxelSizeMeters},"frames":${packets.size},""" +
                """"vertices":${mesh.vertexCount},"triangles":${mesh.triangleCount},""" +
                """"points":${positions.size / 3},""" +
                """"spanX":0.42,"spanY":0.17,"spanZ":0.29}""",
        )
        assertNotNull(mesh)
        assertTrue(mesh.triangleCount > 0)
    }
}
