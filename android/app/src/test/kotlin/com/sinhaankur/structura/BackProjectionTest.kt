package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.abs
import kotlin.math.sqrt

/**
 * Milestone 2 tests: CORRECT depth back-projection.
 *
 * The shipped code read image rows with the computer-vision convention
 * dy = (v − cy)/fy — a vertical mirror of ARCore's +Y-up camera frame. The
 * corrected contract is dy = (cy − v − 0.5)/fy with −Z forward and intrinsics
 * from camera.textureIntrinsics scaled to the depth image.
 *
 * These tests discriminate the sign POSITIVELY (a feature ABOVE the optical
 * axis must land at +Y world), not just self-consistently — the old symmetric
 * cube passed under the wrong sign because renderer and reader shared it.
 */
class BackProjectionTest {

    private fun settings(vs: Float = 0.005f) = CaptureSettings(
        modeLabel = "test-asymmetric",
        voxelSizeMeters = vs,
        minDepthMeters = 0.2f,
        maxDepthMeters = 2.0f,
    )

    private fun integrate(poses: List<FramePose>, vs: Float = 0.005f): TsdfGrid {
        val grid = TsdfGrid(settings(vs))
        for (p in poses) {
            val f = ScanFusionSelfTest.renderFrame(p)
            grid.integrate(ScanFusionSelfTest.packetFrom(f, grid.settings))
        }
        return grid
    }

    @Test
    fun imageRowYBecomesCameraPlusY_upwardFeatureLandsAbove() {
        // A pose level with the box, shifted DOWN so the box sits ABOVE the
        // optical axis: its pixels are in the TOP image rows (small v). With the
        // correct (cy − v) convention the fused surface must land at +Y world.
        val pose = ScanFusionSelfTest.lookPose(
            ex = ScanFusionSelfTest.CX0, ey = -0.35f, ez = ScanFusionSelfTest.CZ0 + 0.7f,
            yawDeg = 0f, pitchDeg = 0f, rollDeg = 0f)
        val grid = integrate(listOf(pose))
        // zero-crossing neighbourhood voxels
        var sumY = 0.0
        var n = 0
        for ((key, v) in grid.voxels) {
            if (abs(v.sdf) > grid.settings.voxelSizeMeters * 0.5f) continue
            val yi = grid.signed21(((key shr 21) and 0x1FFFFF).toInt())
            sumY += (yi + 0.5) * grid.settings.voxelSizeMeters
            n++
        }
        assertTrue("surface voxels found", n > 50)
        val meanY = sumY / n
        // box centre Y is CY0 = 0.03 m; camera at −0.35 m sees it well above.
        assertTrue(
            "box ABOVE the axis must fuse at +Y (mean $meanY), the old (v−cy) code mirrored it below",
            meanY > ScanFusionSelfTest.CY0 - 0.05f,
        )
    }

    @Test
    fun downwardFeatureLandsBelowWithTheSameConvention() {
        // Same scene flipped: camera ABOVE the box → the box is in the BOTTOM
        // rows (large v) and must fuse at Y below the camera.
        val pose = ScanFusionSelfTest.lookPose(
            ex = ScanFusionSelfTest.CX0, ey = 0.40f, ez = ScanFusionSelfTest.CZ0 + 0.7f,
            yawDeg = 0f, pitchDeg = 0f, rollDeg = 0f)
        val grid = integrate(listOf(pose))
        var sumY = 0.0
        var n = 0
        for ((key, v) in grid.voxels) {
            if (abs(v.sdf) > grid.settings.voxelSizeMeters * 0.5f) continue
            val yi = grid.signed21(((key shr 21) and 0x1FFFFF).toInt())
            sumY += (yi + 0.5) * grid.settings.voxelSizeMeters
            n++
        }
        assertTrue(n > 50)
        val meanY = sumY / n
        assertTrue("box BELOW the axis must fuse below (mean $meanY)", meanY < ScanFusionSelfTest.CY0 + 0.05f)
    }

    @Test
    fun asymmetricYawPitchRollOrbitsReconstructTheAnalyticSurface() {
        // 7 poses with yaw AND pitch AND roll — the old test only yawed.
        val grid = integrate(ScanFusionSelfTest.testPoses())
        var sumSq = 0.0
        var maxE = 0.0
        var n = 0
        val vs = grid.settings.voxelSizeMeters
        for ((key, v) in grid.voxels) {
            val xi = grid.signed21((key shr 42).toInt())
            val yi = grid.signed21(((key shr 21) and 0x1FFFFF).toInt())
            val zi = grid.signed21((key and 0x1FFFFF).toInt())
            val dTrue = ScanFusionSelfTest.boxDistance(
                (xi + 0.5f) * vs, (yi + 0.5f) * vs, (zi + 0.5f) * vs)
            if (abs(dTrue) > 0.5f * vs) continue
            val e = abs(v.sdf + dTrue) // sdf = t − z is the negated analytic SDF
            sumSq += (e * e).toDouble()
            if (e > maxE) maxE = e.toDouble()
            n++
        }
        val rms = sqrt(sumSq / n)
        assertTrue("enough zero-crossing voxels ($n)", n > 500)
        assertTrue("rms $rms mm must stay at DEPTH16 quantization level", rms < 8e-3)
        assertTrue("max $maxE mm", maxE < 1.5e-2)
    }

    @Test
    fun differingAspectRatioReconstructsTheTrueSpans() {
        // fx ≠ fy by ~10%, image 211×127, principal point off-centre — the
        // fused bounds must still match the analytic box spans per axis.
        val grid = integrate(ScanFusionSelfTest.testPoses())
        val vs = grid.settings.voxelSizeMeters
        var minX = Int.MAX_VALUE; var maxX = Int.MIN_VALUE
        var minY = Int.MAX_VALUE; var maxY = Int.MIN_VALUE
        var minZ = Int.MAX_VALUE; var maxZ = Int.MIN_VALUE
        for ((key, v) in grid.voxels) {
            if (abs(v.sdf) > vs * 0.5f) continue
            val xi = grid.signed21((key shr 42).toInt())
            val yi = grid.signed21(((key shr 21) and 0x1FFFFF).toInt())
            val zi = grid.signed21((key and 0x1FFFFF).toInt())
            if (xi < minX) minX = xi; if (xi > maxX) maxX = xi
            if (yi < minY) minY = yi; if (yi > maxY) maxY = yi
            if (zi < minZ) minZ = zi; if (zi > maxZ) maxZ = zi
        }
        val spanX = (maxX - minX + 1) * vs
        val spanY = (maxY - minY + 1) * vs
        val spanZ = (maxZ - minZ + 1) * vs
        // true spans: 0.42 × 0.17 × 0.29 (+ the trunc band pads each side ~2 voxels)
        val tol = 0.04f
        assertEquals(0.42f, spanX, tol)
        assertEquals(0.17f, spanY, tol)
        assertEquals(0.29f, spanZ, tol)
    }

    @Test
    fun voxelCenterProjectiveAblationAlsoReconstructsTheSurface() {
        // The ablation mode must reconstruct the same surface (coarser gates:
        // measured, not shipped — this pins that the mode is geometrically sane).
        val s = CaptureSettings(
            modeLabel = "test-voxel-center",
            voxelSizeMeters = 0.005f,
            minDepthMeters = 0.2f,
            maxDepthMeters = 2.0f,
            integrationMode = IntegrationMode.VOXEL_CENTER,
        )
        val grid = TsdfGrid(s)
        for (p in ScanFusionSelfTest.testPoses()) {
            grid.integrate(ScanFusionSelfTest.packetFrom(ScanFusionSelfTest.renderFrame(p), s))
        }
        var sumSq = 0.0
        var n = 0
        val vs = s.voxelSizeMeters
        for ((key, v) in grid.voxels) {
            val xi = grid.signed21((key shr 42).toInt())
            val yi = grid.signed21(((key shr 21) and 0x1FFFFF).toInt())
            val zi = grid.signed21((key and 0x1FFFFF).toInt())
            val dTrue = ScanFusionSelfTest.boxDistance(
                (xi + 0.5f) * vs, (yi + 0.5f) * vs, (zi + 0.5f) * vs)
            if (abs(dTrue) > 0.5f * vs) continue
            val e = abs(v.sdf + dTrue)
            sumSq += (e * e).toDouble(); n++
        }
        val rms = sqrt(sumSq / n)
        assertTrue("voxel-center rms $rms", rms < 8e-3)
    }

    @Test
    fun confidenceGatingDropsLowConfidencePixels() {
        val pose = ScanFusionSelfTest.lookPose(0f, 0f, 0.8f, 0f, 0f, 0f)
        val frame = ScanFusionSelfTest.renderFrame(pose)
        val s = settings()
        val packet = ScanFusionSelfTest.packetFrom(frame, s)
        // Build a confidence buffer that marks half the pixels untrusted.
        val confBytes = packet.depthRowStride * packet.depthHeight
        val conf = PooledBuffer.allocate(confBytes)
        for (v in 0 until packet.depthHeight) {
            for (u in 0 until packet.depthWidth) {
                conf.buffer.put((if (u < packet.depthWidth / 2) 255 else 0).toByte())
            }
        }
        conf.buffer.flip()
        val gated = RawFramePacket(
            packetId = 9, frameTimestampNanos = 1, depthTimestampNanos = 2,
            cameraTimestampNanos = 0, trackingState = TrackingStates.TRACKING,
            pose = packet.pose, depthIntrinsics = packet.depthIntrinsics,
            cpuIntrinsics = null, depth = packet.depth,
            depthWidth = packet.depthWidth, depthHeight = packet.depthHeight,
            depthRowStride = packet.depthRowStride, confidence = conf,
            confidenceRowStride = packet.depthWidth, cameraYuv = null,
            depthToCameraPixels = null, settings = s,
        )
        val grid = TsdfGrid(s)
        grid.integrate(gated)
        assertTrue("confidence stats recorded", grid.depthStats.confGated > 0)
        assertTrue("some pixels passed", grid.depthStats.validPixels > 0)
        // The gated (right) half must have contributed nothing: no surface voxels beyond u/2.
        var maxU = -1.0
        for ((key, v) in grid.voxels) {
            if (abs(v.sdf) > s.voxelSizeMeters * 0.5f) continue
            val x = (grid.signed21((key shr 42).toInt()) + 0.5) * s.voxelSizeMeters
            if (x > maxU) maxU = x
        }
        // x < ~0.5·width·z/fx from the optical axis; anything near the right edge is a leak
        val halfFovX = (packet.depthWidth / 2.0 - ScanFusionSelfTest.CX) / ScanFusionSelfTest.FX * 1.0
        assertTrue("no voxels from confidence-gated pixels (max x $maxU)", maxU < halfFovX + 0.05)
    }
}
