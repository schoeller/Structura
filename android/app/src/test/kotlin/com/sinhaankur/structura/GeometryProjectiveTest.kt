package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.abs

/** Projective-observation coherence, packet aggregation, and absolute position. */
class GeometryProjectiveTest {
    private val identity = FramePose(0f, 0f, 0f, 0f, 0f, 0f, 1f)

    private fun packet(
        settings: CaptureSettings,
        width: Int,
        height: Int,
        fx: Float,
        depthMm: IntArray,
        confidence: ByteArray? = null,
        yValues: ByteArray? = null,
        specialColorPixel: Int = -1,
    ): RawFramePacket {
        val depth = PooledBuffer.allocate(width * height * 2)
        for (mm in depthMm) {
            depth.buffer.put((mm and 0xff).toByte())
            depth.buffer.put((mm ushr 8).toByte())
        }
        depth.buffer.flip()
        val conf = confidence?.let {
            PooledBuffer.allocate(it.size).apply { buffer.put(it); buffer.flip() }
        }
        var yuv: CameraYuvPlanes? = null
        var mapping: FloatArray? = null
        if (yValues != null) {
            val y = PooledBuffer.allocate(yValues.size).apply { buffer.put(yValues); buffer.flip() }
            val chromaBytes = width * ((height + 1) / 2)
            val u = PooledBuffer.allocate(chromaBytes).apply {
                buffer.put(ByteArray(chromaBytes) { 128.toByte() }); buffer.flip()
            }
            val v = PooledBuffer.allocate(chromaBytes).apply {
                buffer.put(ByteArray(chromaBytes) { 128.toByte() }); buffer.flip()
            }
            yuv = CameraYuvPlanes(y, u, v, width, height,
                width, width, width, 1, 1, 1)
            mapping = FloatArray(width * height * 2).also {
                for (py in 0 until height) for (px in 0 until width) {
                    val cameraPixel = if (specialColorPixel >= 0) {
                        val su = specialColorPixel % width
                        val sv = specialColorPixel / width
                        if (px == su && py == sv) 2 + 2 * width else py * width + px
                    } else py * width + px
                    it[(py * width + px) * 2] = (cameraPixel % width) + 0.5f
                    it[(py * width + px) * 2 + 1] = (cameraPixel / width) + 0.5f
                }
            }
        }
        return RawFramePacket(
            packetId = 1, frameTimestampNanos = 1, depthTimestampNanos = 1,
            cameraTimestampNanos = if (yValues == null) 0 else 1,
            trackingState = TrackingStates.TRACKING, pose = identity,
            depthIntrinsics = Intrinsics(fx, fx, width / 2f, height / 2f, width, height),
            cpuIntrinsics = null, depth = depth, depthWidth = width, depthHeight = height,
            depthRowStride = width * 2, confidence = conf,
            confidenceRowStride = if (conf == null) 0 else width,
            cameraYuv = yuv, depthToCameraPixels = mapping, settings = settings)
    }

    private fun mismatchedSettings(confidenceGate: Boolean = false) = CaptureSettings(
        modeLabel = "projected-coherence", voxelSizeMeters = 0.1f,
        minDepthMeters = 0.2f, maxDepthMeters = 2f,
        depthStepPixels = 1, minConfidence = if (confidenceGate) 128 else 0,
        incidenceEnabled = false, edgeWeight = 0.2f,
        integrationMode = IntegrationMode.VOXEL_CENTER)

    private fun mismatchedDepth(): IntArray {
        val depth = IntArray(25) { 1000 }
        // Source (2,1): depth spike 1.2, DDA enters at z=1.0 in voxel
        // (0,1,-10). Its centre (0.05,0.15,-0.95) projects to pixel (3,0).
        // Source and destination deliberately differ in depth/quality/colour;
        // their four-neighbourhoods are also disjoint for this depth edge.
        depth[2 + 1 * 5] = 1200
        return depth
    }

    @Test
    fun projectedPixelSuppliesDepthIncidenceAndColourTogether() {
        val s = mismatchedSettings()
        // Source (2,1) has weight 0.2. Its first DDA centre (0,1,-10)
        // projects to (3,0): depth 1 m, full non-edge weight 1, black colour.
        // The source ray has luminance 200, so first-ray colour cannot pass.
        val y = ByteArray(25) { 200.toByte() }
        y[2 + 2 * 5] = 0 // colour actually reached through (3,0)'s mapping
        val grid = TsdfGrid(s)
        grid.integrate(packet(s, 5, 5, 10f, mismatchedDepth(), yValues = y,
            specialColorPixel = 3))

        val voxel = grid.voxelAt(0, 1, -10)
        assertNotNull("coherent projected observation must be integrated", voxel)
        assertEquals(0.95f - 1.0f, voxel!!.sdf, 1e-6f)
        assertEquals("projected boundary quality, not source edge quality", 1f, voxel.weight, 1e-6f)
        assertTrue(voxel.hasColor)
        assertEquals(0f, voxel.r, 1e-6f)
        assertEquals(0f, voxel.g, 1e-6f)
        assertEquals(0f, voxel.b, 1e-6f)
    }

    @Test
    fun projectedPixelConfidenceMatchesItsDepth() {
        val s = mismatchedSettings(confidenceGate = true)
        val confidence = ByteArray(25) { 255.toByte() }
        confidence[3] = 0 // destination low confidence; source remains trusted
        val grid = TsdfGrid(s)
        grid.integrate(packet(s, 5, 5, 10f, mismatchedDepth(), confidence = confidence))
        assertNull("low projected confidence must reject this centre observation",
            grid.voxelAt(0, 1, -10))
        assertTrue(grid.depthStats.confGated > 0)
    }

    @Test
    fun repeatedProjectedObservationsFormOneMaximumQualityPacketVote() {
        val s = mismatchedSettings()
        val grid = TsdfGrid(s)
        grid.integrate(packet(s, 5, 5, 10f, mismatchedDepth()))
        // Many DDA visits resolve to an identical centre/pixel pair. They are
        // not independent evidence: SDF is unchanged, weight is max(quality),
        // and exactly one blend is applied to each touched voxel per packet.
        val touched = grid.voxelCount
        assertTrue(touched > 1)
        assertEquals(touched.toLong(), grid.integrationStats.projectiveObservations)
        assertEquals(touched.toLong(), grid.integrationStats.observations)
        assertEquals(0L, grid.integrationStats.voxelsRefined)
        assertEquals(1f, grid.voxelAt(0, 1, -10)!!.weight, 1e-6f)

        val before = grid.voxelAt(0, 1, -10)!!.sdf
        grid.integrate(packet(s, 5, 5, 10f, mismatchedDepth()))
        assertEquals(before, grid.voxelAt(0, 1, -10)!!.sdf, 0f)
        assertEquals((2 * touched).toLong(), grid.integrationStats.projectiveObservations)
        assertEquals(touched.toLong(), grid.integrationStats.voxelsRefined)
    }

    @Test
    fun missingProjectedConfidenceIsExplicitlyMeasured() {
        val s = mismatchedSettings(confidenceGate = true)
        val grid = TsdfGrid(s)
        grid.integrate(packet(s, 5, 5, 10f, mismatchedDepth()))
        assertTrue(grid.voxelCount > 0)
        assertEquals(25L, grid.depthStats.framesNoConfidence)
        assertEquals(25L, grid.depthStats.validPixels)
    }

    @Test
    fun sourceRayTraversalOrderDoesNotChangeAnyVoxel() {
        val s = CaptureSettings(
            modeLabel = "projective-order", voxelSizeMeters = 0.01f,
            minDepthMeters = 0.2f, maxDepthMeters = 2f,
            integrationMode = IntegrationMode.VOXEL_CENTER)
        val packet = ScanFusionSelfTest.packetFrom(
            ScanFusionSelfTest.renderFrame(
                ScanFusionSelfTest.lookPose(0.05f, -0.2f, 0.85f, 8f, 12f, 5f)), s)
        val forward = TsdfGrid(s)
        val reverse = TsdfGrid(s)
        forward.integrateProjectiveForTest(packet, s, reverseRayOrder = false)
        reverse.integrateProjectiveForTest(packet, s, reverseRayOrder = true)
        assertTrue(forward.voxelCount > 100)
        assertEquals(forward.voxels.keys, reverse.voxels.keys)
        for (key in forward.voxels.keys) {
            val a = forward.voxels.getValue(key)
            val b = reverse.voxels.getValue(key)
            assertEquals("SDF bits at $key", a.sdf.toRawBits(), b.sdf.toRawBits())
            assertEquals("weight bits at $key", a.weight.toRawBits(), b.weight.toRawBits())
            assertEquals("colour validity at $key", a.hasColor, b.hasColor)
            assertEquals(a.r.toRawBits(), b.r.toRawBits())
            assertEquals(a.g.toRawBits(), b.g.toRawBits())
            assertEquals(a.b.toRawBits(), b.b.toRawBits())
        }
    }

    @Test
    fun multiFrameProjectiveWallExtractsAtItsAbsoluteCenterSamplePosition() {
        val s = CaptureSettings(
            modeLabel = "projective-wall", voxelSizeMeters = 0.01f,
            minDepthMeters = 0.2f, maxDepthMeters = 2f, depthStepPixels = 1,
            integrationMode = IntegrationMode.VOXEL_CENTER)
        // Camera forward is world −Z: the surface at camera depth 1.005 is
        // world z=-1.005, exactly the centre of lattice voxel iz=-101.
        val depth = IntArray(32 * 24) { 1005 }
        val grid = TsdfGrid(s)
        repeat(2) { grid.integrate(packet(s, 32, 24, 100f, depth)) }
        // The optical-axis row v=12 has a +Y-up centre
        // below zero, hence y=-1 rather than y=0.
        val atSurface = grid.voxelAt(0, -1, -101)
        assertNotNull(atSurface)
        assertEquals(0f, atSurface!!.sdf, 1e-6f)
        val front = grid.voxelAt(0, -1, -100)
        val behind = grid.voxelAt(0, -1, -102)
        assertNotNull(front); assertNotNull(behind)
        assertTrue("front must be free space: ${front!!.sdf}", front.sdf < 0f)
        assertTrue("behind must be solid: ${behind!!.sdf}", behind.sdf > 0f)

        val mesh = SurfaceExtractor.extract(grid)
        assertTrue("wall mesh: vertices=${mesh.vertexCount}, voxels=${grid.voxelCount}",
            mesh.vertexCount > 100)
        for (i in 0 until mesh.vertexCount) {
            assertEquals("no global translation or half-voxel shift", -1.005f,
                mesh.positions[i * 3 + 2], 2e-6f)
        }
        assertTrue(mesh.normals.indices.all { abs(mesh.normals[it]) <= 1.0001f })
    }
}
