package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * Pure JVM tests for the LIVE VECTORIZE channel contract (Phase 2 + the
 * scan-quality feature/camera additions):
 *
 *  - the decimation helper (stride k = ceil(count / budget); ≤ budget points
 *    out; every k-th point; deterministic);
 *  - the live event-map extras for a synthetic snapshot (all seven keys
 *    present, byte length == count × 12, float order xyz, little-endian; the
 *    camera keys appear only when a pose was published);
 *  - the flag-OFF gate: the progress event map built with [liveExtras] null
 *    contains NONE of the live keys (and the flag-ON map contains all of
 *    them, plus the camera keys when carried);
 *  - the [ScanFusion]-level gate: with `liveVectorize == false` the live
 *    listener never fires while the pre-existing inset snapshot path is
 *    unchanged; with it true, one live event per [ScanFusion.liveSnapshotFrames]
 *    integrated frames, sequence numbers 1..n, bounded points, planes from
 *    the provider.
 */
class LiveVectorizeTest {

    // ── decimation helper ────────────────────────────────────────────────────

    @Test
    fun stride_isCeilCountOverBudget_andKeepsAtMostBudgetPoints() {
        assertEquals(1, LiveVectorizeCodec.strideFor(1))
        assertEquals(1, LiveVectorizeCodec.strideFor(20_000))
        assertEquals(2, LiveVectorizeCodec.strideFor(20_001))
        assertEquals(15, LiveVectorizeCodec.strideFor(300_000))
        // Degenerate inputs keep stride 1 and never throw.
        assertEquals(1, LiveVectorizeCodec.strideFor(0))
        assertEquals(1, LiveVectorizeCodec.strideFor(10, 0))
        for (c in intArrayOf(0, 1, 5, 19_999, 20_000, 20_001, 45_677, 300_000, 1_000_000)) {
            assertTrue("kept(c=$c) must be ≤ budget",
                LiveVectorizeCodec.keptFor(c) <= LiveVectorizeCodec.livePointBudget)
            assertEquals("decimated byte size is kept × 12",
                LiveVectorizeCodec.keptFor(c) * 12,
                LiveVectorizeCodec.decimateToXyzBytes(FloatArray(c * 6), c).size)
        }
        assertEquals(0, LiveVectorizeCodec.keptFor(0))
    }

    @Test
    fun decimation_takesEveryKthPoint_inFloat32LittleEndianXyz_deterministically() {
        val count = 100
        val budget = 30
        val k = LiveVectorizeCodec.strideFor(count, budget)
        assertEquals("ceil(100/30) = 4", 4, k)
        assertEquals("ceil(100/4) = 25 points out", 25, LiveVectorizeCodec.keptFor(count, budget))
        // Whole float array filled with its index: every float is checkable.
        val data = FloatArray(count * 6) { i -> i.toFloat() }
        val pts = LiveVectorizeCodec.decimateToXyzBytes(data, count, budget)
        assertEquals(25 * 12, pts.size)
        val bb = ByteBuffer.wrap(pts).order(ByteOrder.LITTLE_ENDIAN)
        for (i in 0 until 25) {
            val src = i * k * 6 // every k-th point, in snapshot order
            assertEquals(data[src].toBits(), bb.float.toBits())     // x
            assertEquals(data[src + 1].toBits(), bb.float.toBits()) // y
            assertEquals(data[src + 2].toBits(), bb.float.toBits()) // z
        }
        assertFalse(bb.hasRemaining())
        // Deterministic: a second run over the same snapshot is identical.
        assertEquals(pts.toList(),
            LiveVectorizeCodec.decimateToXyzBytes(data, count, budget).toList())
        // The rgb columns of the snapshot are NOT part of the live payload:
        // the xyz order is (index i*6, i*6+1, i*6+2) as asserted above.
    }

    @Test
    fun decimation_negativeCountRejected() {
        try {
            LiveVectorizeCodec.decimateToXyzBytes(FloatArray(0), -1)
            throw AssertionError("negative count must be rejected")
        } catch (e: IllegalArgumentException) {
            assertEquals("negative point count", e.message)
        }
    }

    // ── planes: stable order, cap, wire maps ─────────────────────────────────

    @Test
    fun planes_sortedStablyBySortKey_cappedAtSixteen_andMappedWithExactKeys() {
        val planes = (0 until 20).map { i ->
            LivePlane(nx = 0.0, ny = 1.0, nz = 0.0,
                cx = i.toDouble(), cy = 0.0, cz = 0.0, sortKey = 100 - i)
        }
        val capped = LiveVectorizeCodec.sortAndCap(planes)
        assertEquals(16, capped.size)
        // Ascending sortKey (100-i): the 16 smallest keys win, order stable —
        // those are the planes with cx 19 down to 4.
        assertEquals((19 downTo 4).map { it.toDouble() }, capped.map { it.cx })
        // Deterministic for a given list.
        assertEquals(capped, LiveVectorizeCodec.sortAndCap(planes))
        val maps = LiveVectorizeCodec.planeMaps(capped)
        assertEquals(listOf("nx", "ny", "nz", "cx", "cy", "cz"), maps[0].keys.toList())
        assertTrue(maps.all { m -> m.values.all { it is Double } })
        assertEquals(0.0, maps[0]["nx"]!!, 0.0)
        assertEquals(1.0, maps[0]["ny"]!!, 0.0)
    }

    // ── event-map extras for a synthetic snapshot ────────────────────────────

    @Test
    fun liveExtras_syntheticSnapshot_allSevenKeys_byteLength12PerPoint_floatOrderXyz() {
        val count = 5
        val data = FloatArray(count * 6)
        for (i in 0 until count) {
            data[i * 6] = i.toFloat()          // x
            data[i * 6 + 1] = i + 0.5f         // y
            data[i * 6 + 2] = -(i + 0.25f)     // z
            data[i * 6 + 3] = 0.1f             // r — never sent
            data[i * 6 + 4] = 0.2f             // g — never sent
            data[i * 6 + 5] = 0.3f             // b — never sent
        }
        val points = LiveVectorizeCodec.decimateToXyzBytes(data, count)
        val planes = LiveVectorizeCodec.planeMaps(listOf(
            LivePlane(0.0, 1.0, 0.0, 1.0, 2.0, 3.0, sortKey = 1)))
        val features = FeaturePointCloud.xyzFloat32Bytes(
            floatArrayOf(0.5f, 1.5f, -2.5f, 3f, 4f, 5f))
        val extras = LiveVectorizeCodec.liveExtras(
            7, points, count, planes,
            featureCount = 2, featureBytes = features)

        // All seven contract keys, exact types.
        assertEquals(LiveVectorizeCodec.liveKeys, extras.keys)
        assertEquals(7, extras["liveSeq"])
        assertEquals(count, extras["livePointCount"])
        assertTrue(extras["livePoints"] is ByteArray)
        assertEquals("byte length == count × 12", count * 12,
            (extras["livePoints"] as ByteArray).size)
        assertEquals("livePlaneCount is the plane list size", 1, extras["livePlaneCount"])
        assertTrue(extras["livePlanes"] is List<*>)
        assertEquals(planes, extras["livePlanes"])
        assertEquals("liveFeatureCount is the robust feature count", 2, extras["liveFeatureCount"])
        assertTrue(extras["liveFeaturePoints"] is ByteArray)
        assertEquals("feature bytes are count × 12", 24,
            (extras["liveFeaturePoints"] as ByteArray).size)
        // No camera pose published → the camera keys are absent.
        assertEquals(0, (extras.keys intersect LiveVectorizeCodec.liveCameraKeys).size)

        // Float order is xyz per point, little-endian.
        val bb = ByteBuffer.wrap(points).order(ByteOrder.LITTLE_ENDIAN)
        assertEquals(0.0f, bb.float, 0f)
        assertEquals(0.5f, bb.float, 0f)
        assertEquals(-0.25f, bb.float, 0f)
        val p1 = bb.position()
        bb.position(p1 + 3 * 4) // skip point 1
        assertEquals(2.0f, bb.float, 0f)        // x of point 2
        assertEquals(2.5f, bb.float, 0f)        // y
        assertEquals(-2.25f, bb.float, 0f)      // z
    }

    @Test
    fun liveExtras_cameraPoseRidesOnlyWhenPublished() {
        val base = { position: List<Double>?, forward: List<Double>? ->
            LiveVectorizeCodec.liveExtras(
                1, ByteArray(12), 1, emptyList(),
                cameraPosition = position, cameraForward = forward)
        }
        val withPose = base(listOf(1.0, 2.0, 3.0), listOf(0.0, 0.0, -1.0))
        assertEquals(
            LiveVectorizeCodec.liveKeys + LiveVectorizeCodec.liveCameraKeys,
            withPose.keys)
        assertEquals(listOf(1.0, 2.0, 3.0), withPose["cameraPosition"])
        assertEquals(listOf(0.0, 0.0, -1.0), withPose["cameraForward"])
        assertTrue(withPose["cameraPosition"] is List<*>)
        assertTrue((withPose["cameraPosition"] as List<*>).all { it is Double })
        assertTrue((withPose["cameraForward"] as List<*>).all { it is Double })

        val withoutPose = base(null, null)
        assertEquals("no pose published → no camera keys",
            LiveVectorizeCodec.liveKeys, withoutPose.keys)
    }

    // ── flag OFF: no live keys ever ──────────────────────────────────────────

    @Test
    fun flagFalse_progressEventMapContainsNoneOfTheLiveKeys() {
        val map = ProgressEventBuilder.build(
            coverage = 0.5, frameCount = 3, vertexCount = 1234,
            frameMsAvg = 1.5f, frameMsMax = 4.5f,
            counters = FusionCounters(), stats = SessionStats(),
            voxelFill = 0.25, voxelCapReached = false,
            spatial = SpatialCoverage(FloatArray(8), 0f, 0f),
            cameraYawDeg = 90.0,
            liveExtras = null)
        for (key in LiveVectorizeCodec.liveKeys + LiveVectorizeCodec.liveCameraKeys) {
            assertFalse("flag OFF must never add '$key'", map.containsKey(key))
        }
        // …and the historical event is intact.
        assertEquals(0.5, map["coverage"])
        assertEquals(3, map["frameCount"])
        assertEquals(1234, map["vertexCount"])
        assertEquals(1.5, map["frameMsAvg"])
        assertEquals(listOf("coverage", "frameCount", "vertexCount"), map.keys.take(3))

        // Flag ON: the same builder carries exactly the live keys extra — the
        // seven always-present keys plus the camera pair when a pose rides
        // along (the scan-quality tracked-feature/camera additions).
        val live = ProgressEventBuilder.build(
            coverage = 0.5, frameCount = 3, vertexCount = 1234,
            frameMsAvg = 1.5f, frameMsMax = 4.5f,
            counters = FusionCounters(), stats = SessionStats(),
            voxelFill = 0.25, voxelCapReached = false,
            spatial = SpatialCoverage(FloatArray(8), 0f, 0f),
            cameraYawDeg = 90.0,
            liveExtras = LiveVectorizeCodec.liveExtras(
                1, ByteArray(36), 3, emptyList(),
                featureCount = 2, featureBytes = ByteArray(24),
                cameraPosition = listOf(0.0, 1.0, 2.0),
                cameraForward = listOf(0.0, 0.0, -1.0)))
        assertEquals(
            LiveVectorizeCodec.liveKeys + LiveVectorizeCodec.liveCameraKeys,
            live.keys - map.keys)
        for (key in LiveVectorizeCodec.liveKeys + LiveVectorizeCodec.liveCameraKeys) {
            assertTrue("flag ON must carry '$key'", live.containsKey(key))
        }
        assertEquals("liveFeatureCount type is Int", 2, live["liveFeatureCount"])
        assertTrue(live["liveFeaturePoints"] is ByteArray)
    }

    // ── ScanFusion level: the flag gates the live stream, cadence is the
    //    pre-existing snapshot cadence ────────────────────────────────────────

    /** Deterministic inline worker — mirrors ScanFusionCheckpointTest. */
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

    /** One analytic-cube frame — the proven-extractable packet fixture. */
    private fun scenePacket(fusion: ScanFusion, index: Int): RawFramePacket {
        val pose = ScanFusionSelfTest.testPoses()[index % ScanFusionSelfTest.testPoses().size]
        val frame = ScanFusionSelfTest.renderFrame(pose)
        val timestamp = (index + 1).toLong()
        val depth = PooledBuffer.allocate(frame.depth.size).apply {
            buffer.put(frame.depth)
            buffer.flip()
        }
        return RawFramePacket(
            packetId = timestamp,
            frameTimestampNanos = timestamp,
            depthTimestampNanos = timestamp,
            cameraTimestampNanos = 0,
            trackingState = TrackingStates.TRACKING,
            pose = pose,
            depthIntrinsics = Intrinsics(
                ScanFusionSelfTest.FX, ScanFusionSelfTest.FY,
                ScanFusionSelfTest.CX, ScanFusionSelfTest.CY,
                ScanFusionSelfTest.W, ScanFusionSelfTest.H),
            cpuIntrinsics = null,
            depth = depth,
            depthWidth = ScanFusionSelfTest.W,
            depthHeight = ScanFusionSelfTest.H,
            depthRowStride = ScanFusionSelfTest.W * 2,
            confidence = null,
            confidenceRowStride = 0,
            cameraYuv = null,
            depthToCameraPixels = null,
            settings = fusion.settings,
        )
    }

    private class LiveRecorder : ScanFusion.LiveSnapshotListener {
        val seqs = ArrayList<Int>()
        val payloads = ArrayList<Pair<ByteArray, Int>>()
        val planeLists = ArrayList<List<Map<String, Double>>>()
        override fun onLiveSnapshot(
            liveSeq: Int, points: ByteArray, pointCount: Int,
            planes: List<Map<String, Double>>,
        ) {
            seqs.add(liveSeq)
            payloads.add(points to pointCount)
            planeLists.add(planes)
        }
    }

    private fun newFusion(queue: InlineQueue): ScanFusion = ScanFusion(
        settings = CaptureSettings(modeLabel = "live-vectorize-test", voxelSizeMeters = 0.005f),
        queue = queue,
    )

    @Test
    fun flagFalse_liveListenerNeverFires_andInsetSnapshotPathIsUnchanged() {
        val queue = InlineQueue()
        val fusion = newFusion(queue)
        val live = LiveRecorder()
        val snapshots = ArrayList<Int>()
        fusion.setLiveSnapshotListener(live)
        fusion.setSnapshotListener { _, count -> snapshots.add(count) }
        assertEquals("flag defaults to OFF", false, fusion.liveVectorize)
        fusion.configure(fusion.settings)
        queue.drain()
        // A configure publishes ONE empty snapshot: the "new scan, nothing
        // drawn yet" clear for the renderer's point preview.
        assertEquals("configure clears the preview", listOf(0), snapshots)

        // 65 integrated frames cross the 30-frame snapshot cadence twice.
        repeat(65) { i ->
            assertTrue(fusion.submit(scenePacket(fusion, i % 6)))
            queue.drain()
        }
        assertEquals("inset snapshots unchanged (plus the configure clear)",
            listOf(0, snapshots[1], snapshots[2]), snapshots)
        assertTrue(snapshots.drop(1).all { it > 0 })
        assertEquals("no live events with the flag OFF", 0, live.seqs.size)
    }

    @Test
    fun flagTrue_liveEventPerSnapshotCadence_boundedPoints_planesFromProvider() {
        val queue = InlineQueue()
        val fusion = newFusion(queue)
        val live = LiveRecorder()
        val providerPlanes = listOf(
            LivePlane(0.0, 1.0, 0.0, 1.0, 0.0, -2.0, sortKey = 2),
            LivePlane(1.0, 0.0, 0.0, -1.5, 1.2, 0.0, sortKey = 1),
        )
        fusion.livePlanesProvider = { providerPlanes }
        fusion.setLiveSnapshotListener(live)
        var snapshotCount = 0
        // Only REAL snapshots count here: the empty configure clear is not one.
        fusion.setSnapshotListener { _, count -> if (count > 0) snapshotCount++ }
        fusion.liveVectorize = true
        fusion.configure(fusion.settings)
        queue.drain()

        repeat(65) { i ->
            assertTrue(fusion.submit(scenePacket(fusion, i % 6)))
            queue.drain()
        }
        assertEquals("one live event per inset snapshot", snapshotCount, live.seqs.size)
        assertTrue("the cube scene produced snapshots", snapshotCount >= 2)
        assertEquals("sequence numbers 1..n", (1..snapshotCount).toList(), live.seqs)

        for ((payload, pointCount) in live.payloads) {
            assertTrue("point count bounded by the budget",
                pointCount in 1..LiveVectorizeCodec.livePointBudget)
            assertEquals("byte length == pointCount × 12",
                pointCount * 12, payload.size)
        }
        assertEquals("planes come from the provider, sorted and mapped",
            LiveVectorizeCodec.planeMaps(LiveVectorizeCodec.sortAndCap(providerPlanes)),
            live.planeLists[0])
    }

    @Test
    fun configureResetsLiveSeqBackToZero() {
        val queue = InlineQueue()
        val fusion = newFusion(queue)
        val live = LiveRecorder()
        fusion.liveVectorize = true
        fusion.setLiveSnapshotListener(live)
        fusion.configure(fusion.settings)
        queue.drain()
        repeat(ScanFusion.liveSnapshotFrames) { i ->
            assertTrue(fusion.submit(scenePacket(fusion, i % 6)))
            queue.drain()
        }
        assertEquals(listOf(1), live.seqs)

        // A fresh session resets the sequence: the next live event is 1 again.
        fusion.configure(fusion.settings)
        queue.drain()
        repeat(ScanFusion.liveSnapshotFrames) { i ->
            assertTrue(fusion.submit(scenePacket(fusion, i % 6)))
            queue.drain()
        }
        assertEquals(listOf(1, 1), live.seqs)
        assertNotNull(live.payloads[1])
    }

    @Test
    fun configurePublishesAnEmptyPreviewSnapshot_NeverALiveEvent() {
        val queue = InlineQueue()
        val fusion = newFusion(queue)
        val live = LiveRecorder()
        val preview = ArrayList<Int>()
        fusion.liveVectorize = true
        fusion.setLiveSnapshotListener(live)
        fusion.setSnapshotListener { data, count ->
            preview.add(count)
            if (count == 0) assertTrue(data.isEmpty())
        }
        fusion.configure(fusion.settings)
        queue.drain()

        // The renderer's point preview is told to clear …
        assertEquals("one empty snapshot per configure", listOf(0), preview)
        // …and the live sequence is untouched: no event, and the next real
        // snapshot is still liveSeq 1.
        assertEquals(emptyList<Int>(), live.seqs)
        repeat(ScanFusion.liveSnapshotFrames) { i ->
            assertTrue(fusion.submit(scenePacket(fusion, i % 6)))
            queue.drain()
        }
        assertEquals(listOf(1), live.seqs)
        assertEquals(listOf(0, preview[1]), preview)
        assertTrue(preview[1] > 0)

        // Without a surface-preview listener a configure publishes nothing
        // (and must not throw): the live listener alone is never told.
        val bareQueue = InlineQueue()
        val bare = newFusion(bareQueue)
        val bareLive = LiveRecorder()
        bare.liveVectorize = true
        bare.setLiveSnapshotListener(bareLive)
        bare.configure(bare.settings)
        bareQueue.drain()
        assertEquals(emptyList<Int>(), bareLive.seqs)
    }
}
