package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * Phase 3 GOAL B — STR1 records the live-snapshot cadence and the replay
 * emits the SAME live snapshot sequence live capture would have produced:
 *
 *  - the cadence round-trips through the recording header (v3) and legacy
 *    recordings (v1/v2, including the committed fixture) read as the default;
 *  - the committed fixture replay's snapshot summaries are deterministic
 *    across two runs;
 *  - a live capture (real [ScanFusion] snapshot path) and the replay of ITS
 *    OWN recording produce byte-identical snapshot sequences
 *    (seq, pointCount, SHA-256 of the point bytes).
 */
class ReplayLiveSnapshotTest {

    /** Locate the committed fixture recording from the module working dir. */
    private fun fixtureFile(): File {
        var dir = File(System.getProperty("user.dir")!!)
        repeat(4) {
            val candidate = File(dir, "test/fixtures/frames.str1")
            if (candidate.isFile) return candidate
            dir = dir.parentFile ?: dir
        }
        throw AssertionError("committed fixture test/fixtures/frames.str1 not found from ${System.getProperty("user.dir")}")
    }

    private fun buildPackets(settings: CaptureSettings): List<RawFramePacket> {
        val poses = ScanFusionSelfTest.testPoses()
        // Enough frames to cross the 30-frame live cadence twice (the 7-scene
        // poses cycle, like the live capture tests do).
        return List(66) { i ->
            ScanFusionSelfTest.packetFrom(ScanFusionSelfTest.renderFrame(poses[i % poses.size]), settings)
        }
    }

    private fun writeRecording(path: String, settings: CaptureSettings, packets: List<RawFramePacket>) {
        RecordingWriter(path).use { w ->
            w.writeSettings(settings)
            packets.forEach { w.append(it) }
        }
    }

    /** A synthetic v2 header (the layout before Phase 3 added the cadence). */
    private fun writeV2SettingsBlock(out: ByteArrayOutputStream, settings: CaptureSettings) {
        val mode = settings.modeLabel.toByteArray(Charsets.UTF_8)
        val fields = ByteBuffer.allocate(mode.size + 43).order(ByteOrder.LITTLE_ENDIAN)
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
        out.write(ByteBuffer.allocate(4).order(ByteOrder.LITTLE_ENDIAN).putInt(fields.position()).array())
        out.write(fields.array())
    }

    // ── cadence round-trip through the recording header ──────────────────────

    @Test
    fun cadenceRoundTripsThroughTheRecordingHeader() {
        for (cadence in intArrayOf(1, 7, 30, 45, 10_000)) {
            val s = CaptureSettings(modeLabel = "cadence-rt", liveSnapshotFrames = cadence)
            val tmp = File.createTempFile("structura-cadence-rt", ".str1")
            try {
                writeRecording(tmp.absolutePath, s, emptyList())
                val read = RecordingReader.read(tmp.absolutePath)
                assertEquals(cadence, read.settings.liveSnapshotFrames)
            } finally {
                tmp.delete()
                File(tmp.parent, tmp.name + ".meta.json").delete()
            }
        }
        // The default is the shared Phase 2 constant.
        assertEquals(
            CaptureSettings.DEFAULT_LIVE_SNAPSHOT_FRAMES,
            CaptureSettings().liveSnapshotFrames)
        assertEquals(
            CaptureSettings.DEFAULT_LIVE_SNAPSHOT_FRAMES,
            ScanFusion.liveSnapshotFrames)
    }

    @Test
    fun legacyRecordingsWithoutTheFieldReadTheDefaultCadence() {
        val s = CaptureSettings(modeLabel = "legacy-v2-cadence", voxelSizeMeters = 0.005f)
        // v2: the settings block ends at integrationMode — no cadence field.
        val body = ByteArrayOutputStream()
        body.write(ByteBuffer.allocate(8).order(ByteOrder.LITTLE_ENDIAN)
            .putInt(Recording.MAGIC).putInt(Recording.VERSION_2).array())
        writeV2SettingsBlock(body, s)
        body.write(ByteBuffer.allocate(4).order(ByteOrder.LITTLE_ENDIAN)
            .putInt(Recording.FOOTER).array())
        val tmp = File.createTempFile("structura-legacy-v2-cadence", ".str1")
        try {
            tmp.writeBytes(body.toByteArray())
            val read = RecordingReader.read(tmp.absolutePath)
            assertEquals("v2 recordings default to the shared cadence",
                CaptureSettings.DEFAULT_LIVE_SNAPSHOT_FRAMES, read.settings.liveSnapshotFrames)
        } finally {
            tmp.delete()
        }
    }

    // ── the committed fixture: deterministic snapshot summaries ──────────────

    @Test
    fun fixtureReplaySnapshotSummariesAreDeterministicAcrossRuns() {
        val path = fixtureFile().absolutePath
        // At the fixture's recorded cadence (v2 → 30, more than the fixture's
        // 7 frames) the summary list is empty — determinism pinned anyway.
        val plain = RecordingReader.open(path).use { src -> FusionReplay.replaySequential(src) }
        val plain2 = RecordingReader.open(path).use { src -> FusionReplay.replaySequential(src) }
        assertEquals(CaptureSettings.DEFAULT_LIVE_SNAPSHOT_FRAMES,
            plain.appliedSettings.liveSnapshotFrames)
        assertEquals(emptyList<LiveSnapshotSummary>(), plain.liveSnapshots)
        assertEquals(plain.liveSnapshots, plain2.liveSnapshots)

        // Overridden to the fixture's own scale, the snapshots carry real
        // content — and two runs agree byte-for-byte on seq/count/digest.
        fun replayAtCadence(cadence: Int): FusionReplay.Result =
            RecordingReader.open(path).use { src ->
                FusionReplay.replaySequential(src, ReplayOverrides(liveSnapshotFrames = cadence))
            }
        val a = replayAtCadence(2)
        val b = replayAtCadence(2)
        assertTrue("fixture replay must produce snapshots at cadence 2", a.liveSnapshots.isNotEmpty())
        assertEquals(a.liveSnapshots, b.liveSnapshots)
        assertEquals("seqs are 1..n", (1..a.liveSnapshots.size).toList(),
            a.liveSnapshots.map { it.seq })
        assertTrue(a.liveSnapshots.all { it.pointCount > 0 })
        assertTrue(a.liveSnapshots.all { it.pointsSha256.length == 64 })
        // A different cadence produces a different sequence (the cadence
        // override demonstrably reaches the snapshot emission).
        val c = replayAtCadence(3)
        assertNotEquals(a.liveSnapshots, c.liveSnapshots)
        // …and the report JSON carries the deterministic summaries.
        val report = a.reportJson()
        assertTrue(report.contains("\"liveSnapshots\":["))
        assertTrue(report.contains("\"liveSnapshotFrames\":2"))
        assertTrue(report.contains("\"pointsSha256\":\"${a.liveSnapshots[0].pointsSha256}\""))
    }

    // ── golden: live capture and replay agree on the snapshot sequence ───────

    /** Deterministic inline worker — mirrors LiveVectorizeTest. */
    private class InlineQueue : ScanFusion.WorkerQueue {
        private val posted = ArrayDeque<Runnable>()
        override fun post(r: Runnable): Boolean {
            synchronized(posted) { posted.addLast(r) }
            return true
        }

        fun drain() {
            while (true) {
                val r = synchronized(posted) {
                    if (posted.isEmpty()) null else posted.removeFirst()
                } ?: return
                r.run()
            }
        }
    }

    @Test
    fun replayEmitsTheSameSnapshotSequenceLiveProduced() {
        val s = CaptureSettings(modeLabel = "live-replay-agree", voxelSizeMeters = 0.005f)
        val packets = buildPackets(s)
        assertTrue("enough frames for at least one snapshot", packets.size >= ScanFusion.liveSnapshotFrames)

        // LIVE: the real snapshot path — one live event per cadence with the
        // decimated points and the monotonic liveSeq.
        val queue = InlineQueue()
        val fusion = ScanFusion(settings = s, queue = queue)
        data class LiveEvent(val seq: Int, val pointCount: Int, val sha: String)
        val liveEvents = ArrayList<LiveEvent>()
        fusion.setLiveSnapshotListener(object : ScanFusion.LiveSnapshotListener {
            override fun onLiveSnapshot(
                liveSeq: Int, points: ByteArray, pointCount: Int,
                planes: List<Map<String, Double>>,
            ) {
                liveEvents.add(LiveEvent(liveSeq, pointCount, sha256Hex(points)))
            }
        })
        fusion.liveVectorize = true
        fusion.configure(s)
        queue.drain()
        packets.forEach { p ->
            assertTrue(fusion.submit(p))
            queue.drain()
        }
        assertTrue("live capture produced snapshots", liveEvents.isNotEmpty())

        // REPLAY: the same frames from their own recording, recorded cadence.
        val tmp = File.createTempFile("structura-live-replay-agree", ".str1")
        try {
            writeRecording(tmp.absolutePath, s, packets)
            val outcome = RecordingReader.open(tmp.absolutePath).use { src ->
                FusionReplay.replaySequential(src)
            }
            assertEquals(liveEvents.map { it.seq }, outcome.liveSnapshots.map { it.seq })
            assertEquals(liveEvents.map { it.pointCount }, outcome.liveSnapshots.map { it.pointCount })
            assertEquals("live and replay snapshot bytes agree by digest",
                liveEvents.map { it.sha }, outcome.liveSnapshots.map { it.pointsSha256 })
        } finally {
            tmp.delete()
            File(tmp.parent, tmp.name + ".meta.json").delete()
        }
    }
}
