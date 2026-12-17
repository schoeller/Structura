package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.abs
import kotlin.math.sqrt

/**
 * The per-voxel/per-point sample count (contract "points are the scan"
 * section 2, items B-1 and B-2):
 *  - a voxel's count equals the observations integrated into it (one
 *    observation = one depth sample's update of one voxel in the truncation
 *    band), counted below the weight cap AND at it; a voxel refused at the
 *    hard cap is never created, so it carries no count;
 *  - a Surface Nets vertex's count is the MEAN of its cell's eight corners'
 *    counts, rounded half-up, at least 1 — never the sum (a corner belongs
 *    to up to eight cells; a sum would overstate about eightfold);
 *  - the STC1 blob carries flags `0x1 | 0x4` with the sections in the
 *    contract's order (positions, colours, sample count);
 *  - a replay of the same frames written to a v6 recording produces the
 *    byte-identical cloud blob — replay = live, sample counts included.
 */
class SampleCountTest {

    // ── B-1: the voxel's count ────────────────────────────────────────────

    /** Constant-depth wall frame (z metres straight ahead, identity pose). */
    private fun wallPacket(grid: TsdfGrid, z: Float, depthTs: Long): RawFramePacket {
        val w = 32; val h = 24
        val depthBytes = w * 2 * h
        val depth = PooledBuffer.allocate(depthBytes)
        val mm = (z * 1000f + 0.5f).toInt()
        for (i in 0 until w * h) {
            depth.buffer.put((mm and 0xFF).toByte())
            depth.buffer.put(((mm shr 8) and 0xFF).toByte())
        }
        depth.buffer.flip()
        return RawFramePacket(
            packetId = depthTs,
            frameTimestampNanos = depthTs,
            depthTimestampNanos = depthTs,
            cameraTimestampNanos = 0,
            trackingState = TrackingStates.TRACKING,
            pose = FramePose(0f, 0f, 0f, 0f, 0f, 0f, 1f),
            depthIntrinsics = Intrinsics(100f, 100f, w / 2f, h / 2f, w, h),
            cpuIntrinsics = null,
            depth = depth,
            depthWidth = w,
            depthHeight = h,
            depthRowStride = w * 2,
            confidence = null,
            confidenceRowStride = 0,
            cameraYuv = null,
            depthToCameraPixels = null,
            settings = grid.settings,
        )
    }

    @Test
    fun voxelSampleCountEqualsTheObservationsIntegrated() {
        val grid = TsdfGrid(
            CaptureSettings(
                modeLabel = "sc-test", voxelSizeMeters = 0.03f, maxWeight = 25f,
                rejectStalePoseDepthPairs = false))
        grid.integrate(wallPacket(grid, 2f, 1L))
        assertTrue("grid has voxels", grid.voxels.isNotEmpty())
        // Every stored voxel was observed at least once: creation counts the
        // sample that opened it, every blend counts one more.
        for ((_, v) in grid.voxels) assertTrue("samples >= 1", v.samples >= 1)
        // The counter and the engine's own observation tally are the SAME
        // events: one depth sample's update of one voxel, new or refined.
        val sum = grid.voxels.values.sumOf { it.samples.toLong() }
        assertEquals(grid.integrationStats.observations, sum)
        // Re-integrating the IDENTICAL frame touches exactly the same
        // (voxel, pixel) pairs, so every voxel's count exactly doubles —
        // one observation per depth sample's update, no more, no less.
        val before = grid.voxels.values.map { it.samples }.sorted()
        grid.integrate(wallPacket(grid, 2f, 2L))
        val after = grid.voxels.values.map { it.samples }.sorted()
        assertEquals(before.map { it * 2 }, after)
        assertEquals(grid.integrationStats.observations, grid.voxels.values.sumOf { it.samples.toLong() })
    }

    @Test
    fun saturatedVoxelKeepsCountingAtTheWeightCap() {
        // maxWeight 1: after enough identical frames every voxel sits at the
        // cap, so a further frame goes through the AT-CAP branch of blendSdf
        // for every voxel — the count must still grow (a saturated voxel
        // keeps observing) while the weight stays pinned at the cap.
        val grid = TsdfGrid(
            CaptureSettings(
                modeLabel = "sc-sat", voxelSizeMeters = 0.03f, maxWeight = 1f,
                rejectStalePoseDepthPairs = false))
        repeat(20) { i -> grid.integrate(wallPacket(grid, 2f, 1L + i)) }
        val snap1 = grid.voxels.mapValues { it.value.samples to it.value.weight }
        assertTrue(snap1.isNotEmpty())
        for ((_, v) in snap1) {
            assertEquals("every voxel saturated", 1f, v.second, 0f)
            assertTrue(v.first >= 1)
        }
        val obsBefore = grid.integrationStats.observations
        val sumBefore = grid.voxels.values.sumOf { it.samples.toLong() }
        grid.integrate(wallPacket(grid, 2f, 500L))
        val snap2 = grid.voxels.mapValues { it.value.samples to it.value.weight }
        for ((k, v1) in snap1) {
            val v2 = snap2.getValue(k)
            assertTrue("count grows at the cap", v2.first > v1.first)
            assertEquals("weight pinned at the cap", 1f, v2.second, 0f)
        }
        // Every observation of the extra frame went into the saturated
        // voxels: the counter sum moves exactly with the engine's tally.
        assertEquals(grid.integrationStats.observations - obsBefore,
            grid.voxels.values.sumOf { it.samples.toLong() } - sumBefore)
    }

    @Test
    fun refusedVoxelHasNoCount() {
        // A voxel refused at the hard cap is never created: the cap hit adds
        // no observation to anyone, the stored voxels keep counts of 1+ and
        // the counter sum still equals the engine's observation tally.
        val grid = TsdfGrid(
            CaptureSettings(
                modeLabel = "sc-cap", voxelSizeMeters = 0.06f, hardVoxelCap = 16))
        grid.integrate(wallPacket(grid, 2f, 1L))
        assertTrue("cap reached", grid.capReached)
        assertTrue("cap hits recorded", grid.integrationStats.capHits > 0)
        assertEquals(grid.settings.hardVoxelCap.toLong(), grid.voxels.size.toLong())
        for ((_, v) in grid.voxels) assertTrue(v.samples >= 1)
        assertEquals(grid.integrationStats.observations, grid.voxels.values.sumOf { it.samples.toLong() })
    }

    // ── B-2: the vertex's count ───────────────────────────────────────────

    /** Fill a grid's voxels directly from an analytic box SDF (negative
     *  outside — the engine convention sdf = t − z), with the observation
     *  counts set per voxel by [samplesOf]. */
    private fun boxGrid(
        half: Float = 0.06f,
        vs: Float = 0.01f,
        samplesOf: (x: Int, y: Int, z: Int) -> Int,
    ): TsdfGrid {
        val grid = TsdfGrid(CaptureSettings(modeLabel = "sc-mesh", voxelSizeMeters = vs))
        val r = (half / vs).toInt() + 2
        for (x in -r..r) for (y in -r..r) for (z in -r..r) {
            val qx = abs(x * vs) - half
            val qy = abs(y * vs) - half
            val qz = abs(z * vs) - half
            val ox = maxOf(qx, 0f); val oy = maxOf(qy, 0f); val oz = maxOf(qz, 0f)
            val outside = sqrt(ox * ox + oy * oy + oz * oz)
            val inside = minOf(maxOf(qx, maxOf(qy, qz)), 0f)
            val d = outside + inside
            val v = TsdfGrid.Voxel()
            v.sdf = -d
            v.weight = 1f
            v.samples = samplesOf(x, y, z)
            grid.voxels[grid.keyFromIndices(x, y, z)] = v
        }
        return grid
    }

    /** A checkerboard of corner counts makes every dual cell hold the SAME
     *  multiset (four of each value — x/y/z parity flips with every index
     *  step, and the eight corners cover both parities exactly four times),
     *  so the expected vertex count is independent of WHICH cell produced
     *  the vertex: mean (a·4 + b·4)/8, rounded half-up, never the sum.
     *  The rows with a .5 mean pin the rule: 1.5 → 2, 3.5 → 4 and 2.5 → 3
     *  all round half-UP — the 2.5 row is the one half-to-even would decide
     *  differently (2), so it is what proves the rounding is half-up. */
    @Test
    fun vertexCountIsTheRoundedMeanOfItsCornersNotTheSum() {
        val cases = listOf(
            1 to 3, // mean 2.0 → 2 (a sum would say 16)
            1 to 2, // mean 1.5 → 2 (half-up rounding; a sum would say 12)
            2 to 5, // mean 3.5 → 4 (half-up rounding)
            1 to 4, // mean 2.5 → 3 (half-up rounds the tie UP; half-even would say 2)
        )
        for ((a, b) in cases) {
            val expected = Math.round((a * 4f + b * 4f) / 8f)
            val grid = boxGrid { x, y, z ->
                if (((x + y + z) and 1) == 0) a else b
            }
            val fr = SurfaceExtractor.extractAll(grid)
            assertTrue("vertices exist", fr.cloudCount > 0)
            assertEquals("one count per point", fr.cloudCount, fr.cloudSamples.size)
            for (i in 0 until fr.cloudCount) {
                assertEquals("vertex $i of case $a/$b", expected, fr.cloudSamples[i])
                assertTrue(fr.cloudSamples[i] >= 1)
            }
        }
    }

    // ── B-3: the STC1 blob ────────────────────────────────────────────────

    @Test
    fun cloudBlobCarriesFlagsAndSectionsInTheContractOrder() {
        // Two points, colours AND sample counts: magic, count, flags 0x1|0x4,
        // positions, colours, sample count — little-endian throughout.
        val positions = floatArrayOf(1f, 2f, 3f, 4f, 5f, 6f)
        val colors = byteArrayOf(
            10, 11, 12, 127.toByte(), 20, 21, 22, 255.toByte())
        val samples = intArrayOf(3, 9)
        val blob = StmCodec.encodeStc1(positions, colors, samples)
        assertEquals(12 + 24 + 8 + 8, blob.size)
        val d = ByteBuffer.wrap(blob).order(ByteOrder.LITTLE_ENDIAN)
        assertEquals(0x53544331, d.int)
        assertEquals(2, d.int)
        assertEquals(0x1 or 0x4, d.int)
        for (f in positions) assertEquals(f, d.float, 0f)
        for (b in colors) assertEquals(b.toByte(), d.get())
        assertEquals(3, d.int)
        assertEquals(9, d.int)
        // Colours only (the pre-count shape): flags 0x1, no fourth section.
        val coloursOnly = StmCodec.encodeStc1(positions, colors)
        val dc = ByteBuffer.wrap(coloursOnly).order(ByteOrder.LITTLE_ENDIAN)
        dc.int; dc.int
        assertEquals(0x1, dc.int)
        // Sample counts only: flag 0x4 alone (a reader must accept any
        // combination; Android writes 0x1|0x4).
        val samplesOnly = StmCodec.encodeStc1(positions, null, samples)
        val ds = ByteBuffer.wrap(samplesOnly).order(ByteOrder.LITTLE_ENDIAN)
        ds.int; ds.int
        assertEquals(0x4, ds.int)
        // An EMPTY cloud writes no optional section and no flag (today's
        // behaviour stands: no point, no origin).
        val empty = StmCodec.encodeStc1(FloatArray(0))
        val de = ByteBuffer.wrap(empty).order(ByteOrder.LITTLE_ENDIAN)
        de.int; de.int
        assertEquals(0x0, de.int)
        assertEquals(0, empty.size - 12)
    }

    // ── replay = live ─────────────────────────────────────────────────────

    /** The same frames integrated live and replayed from a v6 recording
     *  yield the byte-identical cloud blob — positions, colours AND the
     *  per-point sample counts travel the replay path unchanged. */
    @Test
    fun replayCarriesTheSamePerPointSampleCountsAsLive() {
        val s = CaptureSettings(modeLabel = "sc-replay", voxelSizeMeters = 0.005f)
        val packets = ScanFusionSelfTest.testPoses().map { pose ->
            ScanFusionSelfTest.packetFrom(ScanFusionSelfTest.renderFrame(pose), s)
        }
        val liveGrid = TsdfGrid(s)
        packets.forEach { liveGrid.integrate(it) }
        val live = SurfaceExtractor.extractAll(liveGrid)
        assertTrue(live.cloudCount > 0)
        val liveBlob = StmCodec.encodeStc1(live.cloudPositions, live.cloudColors, live.cloudSamples)

        val tmp = File.createTempFile("structura-sc-replay", ".str1")
        try {
            RecordingWriter(tmp.absolutePath).use { w ->
                w.writeSettings(s)
                packets.forEach { w.append(it) }
            }
            val outcome = RecordingReader.open(tmp.absolutePath).use { src ->
                FusionReplay.replaySequential(
                    generateSequence { src.next() }.takeWhile { it != null }.map { it!! },
                    src.settings,
                    truncatedRecording = src.truncated)
            }
            val rp = outcome.result!!
            assertEquals(live.cloudCount, rp.cloudCount)
            assertTrue("sample counts survive the replay",
                liveBlob.contentEquals(
                    StmCodec.encodeStc1(rp.cloudPositions, rp.cloudColors, rp.cloudSamples)))
            for (i in 0 until rp.cloudCount) assertTrue(rp.cloudSamples[i] >= 1)
        } finally {
            tmp.delete()
        }
    }
}
