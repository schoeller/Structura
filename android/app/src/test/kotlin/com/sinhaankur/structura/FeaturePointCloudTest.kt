package com.sinhaankur.structura

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.sqrt

/**
 * Pure JVM tests for [FeaturePointCloud] — the ARCore-point-cloud (ARKit
 * rawFeaturePoints parity) accumulator: FIFO sample history per id, 2σ robust
 * mean, the ≥5-sample export gate, the 8192-point cap favouring the
 * most-sampled tracks, determinism, and the reset contract.
 */
class FeaturePointCloudTest {

    /** One id's history fed sample by sample. */
    private fun feed(cloud: FeaturePointCloud, id: Int, vararg xyz: Float) {
        cloud.add(intArrayOf(id), xyz)
    }

    /** Exported positions as a list of (x, y, z) for readable assertions. */
    private fun exported(cloud: FeaturePointCloud): List<Triple<Float, Float, Float>> {
        val s = cloud.snapshot()
        return List(s.size / 3) { i ->
            Triple(s[i * 3], s[i * 3 + 1], s[i * 3 + 2])
        }
    }

    // ── outlier rejection: a far outlier never moves the representative ─────

    @Test
    fun farOutlierIsRejected_representativeStaysNearTheTrueCentre() {
        val cloud = FeaturePointCloud()
        // 9 samples tightly clustered around (1, 2, 3)…
        for (i in 0 until 9) {
            val dx = ((i * 7) % 5 - 2) * 0.001f
            val dy = ((i * 11) % 5 - 2) * 0.001f
            val dz = ((i * 13) % 5 - 2) * 0.001f
            feed(cloud, 7, 1f + dx, 2f + dy, 3f + dz)
        }
        // …and one far outlier (10 accumulated samples in total).
        feed(cloud, 7, 100f, 100f, 100f)

        val points = exported(cloud)
        assertEquals("the track exports exactly one representative", 1, points.size)
        val (x, y, z) = points.single()
        assertEquals(1f, x, 0.01f)
        assertEquals(2f, y, 0.01f)
        assertEquals(3f, z, 0.01f)
        val distance = sqrt(
            (x - 1f) * (x - 1f) + (y - 2f) * (y - 2f) + (z - 3f) * (z - 3f))
        assertTrue("representative must sit near the cluster centre, not halfway",
            distance < 0.05f)
    }

    @Test
    fun zeroSigmaIdenticalSamplesAreExportedAtTheirSharedPosition() {
        val cloud = FeaturePointCloud()
        repeat(6) { feed(cloud, 3, 4f, -5f, 6f) }
        val points = exported(cloud)
        assertEquals(1, points.size)
        assertEquals(Triple(4f, -5f, 6f), points.single())
    }

    // ── the ≥5-sample export gate ─────────────────────────────────────────────

    @Test
    fun fewerThanFiveSamplesAreNotExported_fiveAre() {
        val cloud = FeaturePointCloud()
        repeat(4) { i -> feed(cloud, 1, i.toFloat(), 0f, 0f) }
        assertTrue("a 4-sample track must not export", exported(cloud).isEmpty())
        repeat(3) { i -> feed(cloud, 2, 50f + i, 0f, 0f) } // also below the gate
        assertTrue(exported(cloud).isEmpty())

        feed(cloud, 1, 4f, 0f, 0f) // id 1 reaches exactly 5 samples
        val points = exported(cloud)
        assertEquals("only the 5-sample track exports", 1, points.size)
        // Samples were x = 0, 1, 2, 3, 4 — the representative is their mean.
        assertEquals(2f, points.single().first, 1e-4f)
    }

    // ── FIFO cap: 100 samples per id ──────────────────────────────────────────

    @Test
    fun fifoKeepsAtMost100Samples_andTheOldestAreDropped() {
        val cloud = FeaturePointCloud()
        // Samples march along +x: sample k sits at (0.1·k, 0, 0). After 150
        // adds the window holds samples 50..149, whose mean is 9.95.
        for (k in 0 until 150) {
            cloud.add(intArrayOf(11), floatArrayOf(k * 0.1f, 0f, 0f))
        }
        assertEquals(100, cloud.sampleCount(11))
        val points = exported(cloud)
        assertEquals(1, points.size)
        val (x, _, _) = points.single()
        assertEquals("the representative reflects only the kept window",
            9.95f, x, 1e-3f)
        // One more sample shifts the window by one and moves the mean by 0.1.
        cloud.add(intArrayOf(11), floatArrayOf(150 * 0.1f, 0f, 0f))
        assertEquals("still capped at 100 samples", 100, cloud.sampleCount(11))
        assertEquals(10.05f, exported(cloud).single().first, 1e-3f)
    }

    // ── determinism ───────────────────────────────────────────────────────────

    @Test
    fun identicalAccumulationHistoriesProduceByteIdenticalSnapshots() {
        val ids = IntArray(200) { 1000 + it }
        val points = FloatArray(200 * 3) { i -> ((i * 37) % 91) * 0.01f }
        fun build(): FeaturePointCloud = FeaturePointCloud().apply {
            // Three frames with per-frame jitter derived from the frame index.
            for (frame in 0 until 3) {
                val jittered = FloatArray(200 * 3) { i ->
                    points[i] + frame * 0.0005f * ((i % 7) - 3)
                }
                add(ids, jittered)
            }
        }
        val a = build().snapshot()
        val b = build().snapshot()
        assertEquals(a.size, b.size)
        assertArrayEquals(a, b, 0f)
        assertEquals("bit-identical, not just almost-equal",
            a.map { it.toRawBits() }, b.map { it.toRawBits() })
    }

    @Test
    fun snapshotIsDeterministicRegardlessOfInsertionOrder() {
        // The SAME per-id data, fed in opposite frame orders: the export order
        // (most samples first, id ascending) must make the snapshots identical
        // even though the underlying HashMap's iteration order may differ.
        fun build(reversed: Boolean): FeaturePointCloud = FeaturePointCloud().apply {
            for (frame in 0 until 6) {
                // id order flips with `reversed`; each id's position follows
                // ITS id (x == id, then id+100), so the (id → history) mapping
                // is identical in both builds.
                val ids = IntArray(64) { if (reversed) 63 - it else it }
                val pts = FloatArray(64 * 3)
                for (i in 0 until 64) {
                    val id = ids[i]
                    pts[i * 3] = if (frame >= 3) 100f + id else id.toFloat()
                }
                add(ids, pts)
            }
        }
        val forward = build(false).snapshot()
        val backward = build(true).snapshot()
        assertEquals(forward.size, backward.size)
        assertArrayEquals(forward, backward, 0f)
        // Export order is id-ascending (equal sample counts), and the per-id
        // robust mean sits at id+50 (three frames at id, three at id+100, none
        // rejected — the 2σ gate keeps ±50 distances).
        for (i in 0 until forward.size / 3) {
            assertEquals(50f + i, forward[i * 3], 1e-4f)
        }
    }

    // ── the 8192-point export cap favours the most-sampled tracks ────────────

    @Test
    fun capPicksTheMostSampledPoints_whenMoreQualify() {
        val cloud = FeaturePointCloud()
        // 3000 strong tracks (9 samples each) and 6000 weak ones (6 samples):
        // every track qualifies (≥5), but only 8192 may export — the strong
        // ones must all win. Position encodes the id (x == id).
        for (id in 0 until 9000) {
            val samples = if (id < 3000) 9 else 6
            repeat(samples) { cloud.add(intArrayOf(id), floatArrayOf(id.toFloat(), 0f, 0f)) }
        }
        assertEquals(9000, cloud.trackedIdCount())
        val snapshot = cloud.snapshot()
        assertEquals(FeaturePointCloud.DEFAULT_EXPORT_CAP, snapshot.size / 3)

        val exportedIds = HashSet<Int>(snapshot.size / 3)
        for (i in 0 until snapshot.size / 3) exportedIds.add(snapshot[i * 3].toInt())
        for (id in 0 until 3000) {
            assertTrue("every 9-sample track must survive the cap", id in exportedIds)
        }
        val weakExported = exportedIds.count { it >= 3000 }
        assertEquals("the remaining slots go to the 6-sample tracks",
            FeaturePointCloud.DEFAULT_EXPORT_CAP - 3000, weakExported)
    }

    // ── add() bookkeeping: new-id counting, non-finite skipping, reset ───────

    @Test
    fun addReturnsNewlyTrackedIds_skipsNonFinite_andResetClearsEverything() {
        val cloud = FeaturePointCloud()
        assertEquals(3, cloud.add(intArrayOf(1, 2, 3),
            floatArrayOf(0f, 0f, 0f, 1f, 0f, 0f, 2f, 0f, 0f)))
        assertEquals("a second sighting of the same ids adds nothing",
            0, cloud.add(intArrayOf(1, 2, 3),
                floatArrayOf(0.1f, 0f, 0f, 1.1f, 0f, 0f, 2.1f, 0f, 0f)))
        assertEquals("non-finite samples are skipped entirely",
            0, cloud.add(intArrayOf(4), floatArrayOf(Float.NaN, 0f, 0f)))
        assertEquals(3, cloud.trackedIdCount())
        assertEquals(3L, cloud.distinctIdsTracked)
        assertEquals(2, cloud.sampleCount(1))
        assertEquals(0, cloud.sampleCount(999))

        cloud.reset()
        assertEquals(0, cloud.trackedIdCount())
        assertEquals(0L, cloud.distinctIdsTracked)
        assertEquals(0, cloud.sampleCount(1))
        assertTrue(cloud.snapshot().isEmpty())
        assertEquals("a reset accumulator tracks fresh ids again",
            1, cloud.add(intArrayOf(5), floatArrayOf(7f, 7f, 7f)))
    }

    @Test
    fun addRejectsTornInputs() {
        val cloud = FeaturePointCloud()
        try {
            cloud.add(intArrayOf(1, 2), floatArrayOf(0f, 0f, 0f))
            throw AssertionError("points must cover every id")
        } catch (_: IllegalArgumentException) {
        }
        try {
            cloud.add(intArrayOf(1), floatArrayOf(0f, 0f))
            throw AssertionError("points must be whole XYZ triples")
        } catch (_: IllegalArgumentException) {
        }
    }

    // ── wire encoding: float32 little-endian XYZ bytes ────────────────────────

    @Test
    fun xyzFloat32BytesAreLittleEndianXyz() {
        val bytes = FeaturePointCloud.xyzFloat32Bytes(floatArrayOf(1f, -2f, 3.5f))
        assertEquals(12, bytes.size)
        val bb = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN)
        assertEquals(1f, bb.float, 0f)
        assertEquals(-2f, bb.float, 0f)
        assertEquals(3.5f, bb.float, 0f)
        assertFalse(bb.hasRemaining())
        // The explicit little-endian pin: -2f is 0xC0000000, so its sign byte
        // lands at the TOP byte of its slot (index 7), not the first.
        assertEquals(0xC0.toByte(), bytes[7])
    }

    @Test
    fun emptyAccumulatorExportsNothing() {
        val cloud = FeaturePointCloud()
        assertTrue(cloud.snapshot().isEmpty())
        assertTrue(exported(cloud).isEmpty())
    }

    // ── diagnostics parity: the counter ships in the ScanFusion JSON ─────────

    /** Deterministic inline worker (same pattern as LiveVectorizeTest). */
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
    fun featurePointsTrackedShipsInTheScanFusionDiagnosticsJson() {
        val queue = InlineQueue()
        val fusion = ScanFusion(
            settings = CaptureSettings(modeLabel = "feature-counter-test"),
            queue = queue,
        )
        fusion.configure(fusion.settings)
        queue.drain()

        // The GL renderer's exact bookkeeping: add() returns the newly tracked
        // ids and the renderer adds them to the session counter.
        val cloud = FeaturePointCloud()
        val added = cloud.add(
            intArrayOf(1, 2, 3),
            floatArrayOf(0f, 0f, 0f, 1f, 0f, 0f, 2f, 0f, 0f))
        fusion.counters.featurePointsTracked.addAndGet(added.toLong())
        assertEquals(3L, fusion.counters.featurePointsTracked.get())

        var json = ""
        fusion.diagnostics { json = it }
        queue.drain()
        assertTrue("diagnostics counters must carry the key: $json",
            json.contains("\"featurePointsTracked\":3"))
        assertEquals(3L, fusion.counters.snapshot()["featurePointsTracked"])
    }
}
