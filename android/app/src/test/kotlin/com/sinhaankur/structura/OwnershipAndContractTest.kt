package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.abs

/**
 * Hardening-milestone tests: packet ownership across reacquisition, the
 * colour-mapping contract, and the pool's byte bound.
 */
class OwnershipAndContractTest {

    // ── packet ownership: stale release after reacquisition ─────────────────

    @Test
    fun staleReleaseAfterReacquisitionCannotAliasTheNewOwner() {
        val pool = FrameBufferPool(maxBuffers = 2)
        val depthBytes = 64
        val depth = pool.acquire(depthBytes)!!
        for (i in 0 until depthBytes) depth.buffer.put(0x11)
        depth.buffer.flip()

        val first = packetOf(depth)
        assertTrue("first release succeeds", first.releaseInto(pool))

        // The pool hands the SAME buffer to a NEW owner.
        val reacquired = pool.acquire(depthBytes)!!
        assertTrue(reacquired === depth)
        val second = packetOf(reacquired)
        for (i in 0 until depthBytes) reacquired.buffer.put(0x22)
        reacquired.buffer.flip()

        // The STALE packet's release must be rejected WITHOUT releasing the
        // buffer — the new owner keeps exclusive access.
        assertFalse("stale release rejected", first.releaseInto(pool))
        assertEquals(1, pool.inFlight)
        // new owner's content untouched by the stale attempt
        reacquired.buffer.position(0)
        for (i in 0 until depthBytes) {
            assertEquals("new owner's bytes intact", 0x22, reacquired.buffer.get().toInt() and 0xFF)
        }
        // and the new owner can still release normally
        assertTrue(second.releaseInto(pool))
        assertEquals(0, pool.inFlight)
    }

    private fun packetOf(depth: PooledBuffer): RawFramePacket = RawFramePacket(
        packetId = 1, frameTimestampNanos = 0, depthTimestampNanos = 0,
        cameraTimestampNanos = 0, trackingState = TrackingStates.TRACKING,
        pose = FramePose(0f, 0f, 0f, 0f, 0f, 0f, 1f),
        depthIntrinsics = Intrinsics(100f, 100f, 2f, 2f, 4, 4),
        cpuIntrinsics = null, depth = depth,
        depthWidth = 4, depthHeight = 4, depthRowStride = 8,
        confidence = null, confidenceRowStride = 0, cameraYuv = null,
        depthToCameraPixels = null, settings = CaptureSettings(),
    )

    // ── construction-time length/stride validation ──────────────────────────

    @Test
    fun constructionRejectsUndersizedBuffers() {
        val tiny = PooledBuffer.allocate(8)
        val e = try {
            packetOf(tiny)
            null
        } catch (e: IllegalArgumentException) {
            e
        }
        assertTrue("undersized depth buffer rejected", e != null)
        assertTrue(e!!.message!!.contains("depth buffer too small"))
    }

    @Test
    fun constructionRejectsNarrowConfidenceStride() {
        val depth = PooledBuffer.allocate(32 * 8 * 2).apply {
            buffer.put(ByteArray(32 * 8 * 2)); buffer.flip()
        }
        val conf = PooledBuffer.allocate(8 * 8).apply {
            buffer.put(ByteArray(8 * 8)); buffer.flip()
        }
        val e = try {
            RawFramePacket(
                packetId = 1, frameTimestampNanos = 0, depthTimestampNanos = 0,
                cameraTimestampNanos = 0, trackingState = 0,
                pose = FramePose(0f, 0f, 0f, 0f, 0f, 0f, 1f),
                depthIntrinsics = Intrinsics(100f, 100f, 8f, 8f, 16, 8),
                cpuIntrinsics = null, depth = depth,
                depthWidth = 16, depthHeight = 8, depthRowStride = 32,
                confidence = conf, confidenceRowStride = 8, cameraYuv = null,
                depthToCameraPixels = null, settings = CaptureSettings(),
            )
            null
        } catch (e: IllegalArgumentException) {
            e
        }
        assertTrue("narrow confidence stride rejected", e != null)
    }

    // ── colour-mapping contract ──────────────────────────────────────────────

    @Test
    fun normalizedDepthGridFeedsCoordinatesDirectly() {
        // Google's documented depth→CPU conversion feeds NORMALIZED DEPTH
        // COORDINATES — s = (u+0.5)/w, t = (v+0.5)/h — with NO manual flip.
        val g = DepthColorMapping.normalizedDepthGrid(width = 4, height = 2)
        assertEquals(16, g.size)
        // first pixel (0,0): centre of the top-left cell
        assertEquals(0.125f, g[0], 1e-6f) // (0+0.5)/4
        assertEquals(0.25f, g[1], 1e-6f)  // (0+0.5)/2
        // last pixel (3,1)
        val last = (1 * 4 + 3) * 2
        assertEquals(0.875f, g[last], 1e-6f)     // (3+0.5)/4
        assertEquals(0.75f, g[last + 1], 1e-6f)  // (1+0.5)/2
        // strictly increasing along both axes (monotone, no flip)
        for (u in 1 until 4) {
            assertTrue(g[u * 2] > g[(u - 1) * 2])
        }
        val row1 = 1 * 4 * 2
        assertTrue(g[row1 + 1] > g[1])
    }

    // ── pool byte bound ──────────────────────────────────────────────────────

    @Test
    fun poolIsBoundedByTotalBytesNotOnlyCount() {
        val pool = FrameBufferPool(maxBuffers = 100, maxTotalBytes = 1024)
        val a = pool.acquire(512)
        val b = pool.acquire(512)
        assertNotNull(a); assertNotNull(b)
        assertEquals(1024L, pool.totalAllocatedBytes)
        // 1 more byte would exceed the byte ceiling — dropped even though the
        // COUNT cap (100) is far away
        assertNull(pool.acquire(1))
        // releasing frees byte budget
        pool.release(a!!)
        val c = pool.acquire(512)
        assertNotNull(c)
        assertEquals(1024L, pool.totalAllocatedBytes)
    }

    // ── VOXEL_CENTER once-per-packet dedupe ─────────────────────────────────

    @Test
    fun projectiveModeUpdatesEachVoxelAtMostOncePerPacket() {
        val s = CaptureSettings(
            modeLabel = "dedupe",
            voxelSizeMeters = 0.01f,
            minDepthMeters = 0.2f,
            maxDepthMeters = 2f,
            integrationMode = IntegrationMode.VOXEL_CENTER,
        )
        // the asymmetric scene's central pose covers many pixels per voxel:
        // one packet must never add more observations than voxels touched
        val grid = TsdfGrid(s)
        val packet = ScanFusionSelfTest.packetFrom(
            ScanFusionSelfTest.renderFrame(
                ScanFusionSelfTest.lookPose(0.05f, -0.2f, 0.85f, 8f, 12f, 5f)), s)
        grid.integrate(packet)
        assertTrue("projective observations recorded",
            grid.integrationStats.projectiveObservations > 100)
        assertTrue(
            "one update per voxel per packet: ${grid.integrationStats.observations} obs " +
                "vs ${grid.integrationStats.voxelsNew} new + ${grid.integrationStats.voxelsRefined} refined",
            grid.integrationStats.voxelsNew + grid.integrationStats.voxelsRefined ==
                grid.integrationStats.projectiveObservations,
        )
        // and a second identical packet refines each touched voxel exactly once
        val before = grid.integrationStats.projectiveObservations
        grid.integrate(packet)
        val refined = grid.integrationStats.voxelsRefined
        assertEquals("second packet: every touched voxel refined exactly once",
            before, refined)
    }

    @Test
    fun edgePixelsNoLongerCarryMaximumWeight() {
        val s = CaptureSettings(
            modeLabel = "edge-weight",
            voxelSizeMeters = 0.01f,
            edgePolicy = DepthEdgePolicy.KEEP,
            // 0.2 discriminates the old behaviour: the shipped 0.5 FLOOR would
            // make even a single edge observation weigh 0.5.
            edgeWeight = 0.2f,
            // This packet carries NO confidence image, so the missing-
            // confidence discount (precision review A) would multiply every
            // observation by 0.5. The property under test here is EDGE
            // weighting only — restore full trust to isolate it.
            missingConfidenceWeight = 1f,
        )
        // a depth-edge pixel (valid centre, missing neighbours) must weigh 0.5
        val grid = TsdfGrid(s)
        val w = 16; val h = 16
        val depth = PooledBuffer.allocate(w * 2 * h)
        for (v in 0 until h) {
            for (u in 0 until w) {
                // a SINGLE valid pixel: one observation per voxel, so each
                // inserted voxel carries exactly its own edge weight
                val mm = if (u == 8 && v == 8) 1000 else 0
                depth.buffer.put((mm and 0xFF).toByte())
                depth.buffer.put(((mm shr 8) and 0xFF).toByte())
            }
        }
        depth.buffer.flip()
        val packet = RawFramePacket(
            packetId = 1, frameTimestampNanos = 0, depthTimestampNanos = 1,
            cameraTimestampNanos = 0, trackingState = TrackingStates.TRACKING,
            pose = FramePose(0f, 0f, 0f, 0f, 0f, 0f, 1f),
            depthIntrinsics = Intrinsics(100f, 100f, 8f, 8f, w, h),
            cpuIntrinsics = null, depth = depth,
            depthWidth = w, depthHeight = h, depthRowStride = w * 2,
            confidence = null, confidenceRowStride = 0, cameraYuv = null,
            depthToCameraPixels = null, settings = s,
        )
        grid.integrate(packet)
        // RAY_BAND's band march may touch one voxel from several steps, so
        // weights are k·edgeWeight. The pinned contract: single-touch voxels
        // carry EXACTLY edgeWeight (the shipped 0.5 floor would force 0.5),
        // and nothing ever exceeds its observation count × edgeWeight.
        val weights = grid.voxels.values.map { it.weight }
        assertTrue("voxels inserted", weights.isNotEmpty())
        // This geometry's band steps touch each voxel 2–3 times, so every
        // weight is k·edgeWeight. That is the discriminating property: the
        // shipped 0.5 floor would force the first observation of a 0.2-weight
        // edge pixel up to 0.5, breaking the multiples (and the totals).
        for (w in weights) {
            val k = w / s.edgeWeight
            assertTrue(
                "weight $w must be an integer multiple of edgeWeight ${s.edgeWeight}",
                abs(k - kotlin.math.round(k)) < 1e-3f,
            )
        }
        assertTrue(
            "two-touch voxels weigh exactly 2×edgeWeight: $weights",
            weights.any { abs(it - 2 * s.edgeWeight) < 1e-4f },
        )
        assertTrue(
            "three-touch voxels weigh exactly 3×edgeWeight: $weights",
            weights.any { abs(it - 3 * s.edgeWeight) < 1e-4f },
        )
    }
}
