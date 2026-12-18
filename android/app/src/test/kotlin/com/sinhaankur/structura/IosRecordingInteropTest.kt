package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * An iPhone writes frame recordings with a Swift encoder
 * (`ios/Runner/FrameRecorder.swift`; version 6 from v0.16.0 on). The
 * committed sample (`test/fixtures/ios_sample.str1`) is the version-6
 * recording the iOS pipeline of `main` writes (pull request #56, head
 * `c370076`) — three synthetic frames, 96,489 bytes, sha256
 * `3ca0d328…4f1b0` — written by the frame recorder harness's own two lines
 * (the iOS workflow's harness step), first on Linux (Ubuntu 24.04,
 * Swift 6.4.4), then byte for byte the same on GitHub's macOS runner (the
 * workflow's runs 50233578941 and 50235159091); never on an iPhone. This
 * test reads it with the Android reader and replays it through the Android
 * scan engine: proof that a recording from the iOS pipeline stays readable
 * and analysable with the Android tooling.
 */
class IosRecordingInteropTest {
    private fun fixture(): File {
        val candidates = listOf(
            File("src/test/resources/ios_sample.str1"),
            File("../../test/fixtures/ios_sample.str1"),
        )
        return candidates.firstOrNull { it.isFile }
            ?: error("ios_sample.str1 fixture missing; regenerate it with the iOS workflow")
    }

    @Test
    fun androidReaderReadsAnIphoneRecording() {
        val data = RecordingReader.read(fixture().absolutePath)
        run {
            assertEquals(3, data.packets.size)
            val p0 = data.packets[0]
            assertEquals(64, p0.depthWidth)
            assertEquals(48, p0.depthHeight)
            // Harness pattern: mm = 500 + (7x + 11y) % 4000; (0,0) is invalid (0).
            assertEquals(0, sample(p0, 0, 0))
            assertEquals(500 + (7 * 63) % 4000, sample(p0, 63, 0))
            assertEquals(511, sample(p0, 0, 1))
            assertEquals(0, p0.trackingState)
            assertEquals(0.1f, p0.pose.tx, 1e-6f)
            assertEquals(0.2f, data.packets[1].pose.tx, 1e-6f)
            // frame 2 turns 90 degrees about Y: q = (0, sqrt(0.5), 0, sqrt(0.5)),
            // so its forward direction (-Z) maps to -X
            assertEquals(Math.sqrt(0.5).toFloat(), data.packets[1].pose.qy, 1e-5f)
            val fwd = FloatArray(3)
            data.packets[1].pose.rotateVector(floatArrayOf(0f, 0f, -1f), 0, fwd, 0)
            assertEquals(-1f, fwd[0], 1e-5f)
            assertEquals(0f, fwd[1], 1e-5f)
            assertNotNull(p0.cameraYuv)
            assertEquals(96, p0.cameraYuv!!.width)
            assertEquals(54, p0.cameraYuv.height)
            // frame 1 carries a confidence image; frame 2 (the iPhone shape) does not
            assertNotNull(p0.confidence)
            assertNull(data.packets[1].confidence)
            assertEquals(33_333_333L + 12345L, p0.frameTimestampNanos)
            // frame 3 is recorded while not tracking and without CPU intrinsics
            assertEquals(1, data.packets[2].trackingState)
            assertNull(data.packets[2].cpuIntrinsics)
            assertEquals(60f, p0.cpuIntrinsics!!.fx, 1e-4f)
            assertNotNull(p0.depthToCameraPixels)
            // ── version 6, through the reader's own result ─────────────────
            // The reader's result carries the file version only through the
            // header JSON and the three per-frame sections: the header JSON is
            // read for version >= 6 alone (Recording.kt readHeader) and the
            // sections decode for version >= 6 alone (Recording.kt
            // deserialize). A non-null header with THESE bytes is therefore
            // the version-6 marker; the reader refuses every version it does
            // not know.
            assertNotNull(data.header)
            assertEquals(
                "{\"fusion\":\"voxel-mean\",\"voxelSize\":0.01,\"voxelCap\":1000," +
                    "\"confidenceWeight\":\"none\",\"poseCorrection\":true," +
                    "\"smoothedDepth\":true,\"imageMinIntervalMs\":100}",
                data.header!!.rawJson,
            )
            // The keys the replay reads back: voxelCap and poseCorrection land,
            // and "confidenceWeight" is NOT misread as confidenceMode.
            assertEquals(1000, data.header!!.voxelCap)
            assertEquals(true, data.header!!.poseCorrection)
            assertNull(data.header!!.confidenceMode)
            assertNull(data.header!!.confidenceModeRaw)
            // The settings block: the harness's own values (room, 0.03 m) and
            // the version-5 distance weight — the switch OFF with the VALID
            // band 4 / 6 / 0.25, which the reader keeps as recorded (a valid
            // band stays even with the weight off).
            assertEquals("room", data.settings.modeLabel)
            assertEquals(0.03f, data.settings.voxelSizeMeters, 0f)
            assertFalse(data.settings.distanceWeightEnabled)
            assertEquals(4f, data.settings.distanceWeightStartMeters, 0f)
            assertEquals(6f, data.settings.distanceWeightEndMeters, 0f)
            assertEquals(0.25f, data.settings.distanceWeightFloor, 0f)
            // ── what version 6 carries per frame over version 4 ────────────
            // Light sections: frames 1 and 2 carry the harness's estimate
            // (lightMode 1, the iOS case); frame 3 has none. The four
            // ARCore-only fields carry the contract's absent constants.
            val light0 = p0.light
            assertNotNull(light0)
            assertEquals(1, light0!!.lightMode)
            assertEquals(950.5f, light0.ambientIntensity, 0f)
            assertEquals(4980.0f, light0.colorTemperature, 0f)
            assertEquals(8333L, light0.exposureNanos)
            assertEquals(1.25f, light0.exposureOffset, 0f)
            assertTrue(light0.rgbCorrection.contentEquals(floatArrayOf(1f, 1f, 1f)))
            assertEquals(0, light0.sensitivityIso)
            assertEquals(-1, light0.awbMode)
            assertTrue(light0.neutralColorPoint.contentEquals(floatArrayOf(0f, 0f)))
            val light1 = data.packets[1].light
            assertNotNull(light1)
            assertEquals(950.5f, light1!!.ambientIntensity, 0f)
            assertEquals(4980.0f, light1.colorTemperature, 0f)
            assertNull(data.packets[2].light)
            // The pose-correction section: the harness writes no frame with it
            // (all three flag bytes 0) — absent on every packet.
            assertNull(p0.poseFix)
            assertNull(data.packets[1].poseFix)
            assertNull(data.packets[2].poseFix)
            // The second depth section: frame 2 only — 32x24 tight rows with
            // ITS OWN intrinsics and the harness's millimetre formula
            // 300 + (13x + 5y) % 2000, (3,3) invalid (0).
            assertNull(p0.fullDepth)
            assertNull(data.packets[2].fullDepth)
            val d2 = data.packets[1]
            assertEquals(32, d2.fullDepthWidth)
            assertEquals(24, d2.fullDepthHeight)
            assertEquals(64, d2.fullDepthRowStride)
            assertEquals(64 * (24 - 1) + 2 * 32, d2.fullDepthUsedBytes)
            assertNotNull(d2.fullDepth)
            assertEquals(200f, d2.fullDepthIntrinsics!!.fx, 0f)
            assertEquals(200f, d2.fullDepthIntrinsics!!.fy, 0f)
            assertEquals(16f, d2.fullDepthIntrinsics!!.cx, 0f)
            assertEquals(12f, d2.fullDepthIntrinsics!!.cy, 0f)
            assertEquals(300, u16(d2.fullDepth!!, 0, 0))
            assertEquals(0, u16(d2.fullDepth!!, 3, 3))
            assertEquals(300 + (13 * 31 + 5 * 23) % 2000, u16(d2.fullDepth!!, 31, 23))
            // Packet ids survive: the harness numbers the frames 1, 2, 3 and
            // stamps the same nanoseconds on all three streams of a frame.
            assertEquals(1L, p0.packetId)
            assertEquals(2L, data.packets[1].packetId)
            assertEquals(3L, data.packets[2].packetId)
            assertEquals(33_333_333L + 12345L, p0.depthTimestampNanos)
            assertEquals(33_333_333L + 12345L, p0.cameraTimestampNanos)
            // Confidence content (the harness's byte pattern (x + 2y) % 256).
            assertEquals(64, p0.confidenceRowStride)
            assertEquals(0, p0.confidence!!.buffer.get(0).toInt() and 0xFF)
            assertEquals(1, p0.confidence!!.buffer.get(1).toInt() and 0xFF)
            assertEquals(2, p0.confidence!!.buffer.get(64).toInt() and 0xFF)
            // Camera planes (the harness's patterns; tight rows).
            assertEquals(96, p0.cameraYuv!!.yRowStride)
            assertEquals(48, p0.cameraYuv!!.uRowStride)
            assertEquals(0, p0.cameraYuv!!.y.buffer.get(0).toInt() and 0xFF)
            assertEquals(3, p0.cameraYuv!!.y.buffer.get(1).toInt() and 0xFF)
            assertEquals(5, p0.cameraYuv!!.y.buffer.get(96).toInt() and 0xFF)
            assertEquals(0, p0.cameraYuv!!.u.buffer.get(0).toInt() and 0xFF)
            assertEquals(1, p0.cameraYuv!!.u.buffer.get(1).toInt() and 0xFF)
            assertEquals(0, p0.cameraYuv!!.v.buffer.get(0).toInt() and 0xFF)
            assertEquals(2, p0.cameraYuv!!.v.buffer.get(1).toInt() and 0xFF)
            // The depth-to-camera grid (x * 1.5, y * 1.125), one pair per pixel.
            assertEquals(64 * 48 * 2, p0.depthToCameraPixels!!.size)
            assertEquals(0f, p0.depthToCameraPixels!![0], 0f)
            assertEquals(0f, p0.depthToCameraPixels!![1], 0f)
            assertEquals(3f, p0.depthToCameraPixels!![4], 0f)
            // pixel (0, 1): u stays 0 * 1.5, v becomes 1 * 1.125
            assertEquals(0f, p0.depthToCameraPixels!![128], 0f)
            assertEquals(1.125f, p0.depthToCameraPixels!![129], 0f)
            // Depth intrinsics: the harness's depth-space values.
            assertEquals(180f, p0.depthIntrinsics.fx, 0f)
            assertEquals(64, p0.depthIntrinsics.width)
            assertEquals(48, p0.depthIntrinsics.height)
        }
    }

    @Test
    fun androidEngineReplaysAnIphoneRecording() {
        RecordingReader.open(fixture().absolutePath).use { src ->
            val r = FusionReplay.replaySequential(src)
            assertNull(r.failureCode)
            assertEquals(3, r.integrated + r.stalePairSkipped.toInt())
            assertNotNull(r.result)
        }
        // ── the production call: the iOS header's values are the defaults ──
        // The app replays with `overrides.withHeaderDefaults(src.header)`
        // (StructuraCapturePlugin.kt); the bare ReplayOverrides() above never
        // reads the header. Through the production call the header JSON
        // contributes voxelCap 1000 and poseCorrection true: both reported
        // under headerDefaults, the cap applied to the settings, the flag
        // taken as the override. The sample carries no pose-correction
        // section, so the fused geometry cannot show the flag.
        RecordingReader.open(fixture().absolutePath).use { src ->
            val overrides = ReplayOverrides().withHeaderDefaults(src.header)
            assertEquals(true, overrides.poseCorrection)
            assertEquals(1000, overrides.voxelCap)
            val p = FusionReplay.replaySequential(src, overrides)
            assertNull(p.failureCode)
            assertEquals(3, p.integrated + p.stalePairSkipped.toInt())
            assertEquals("{\"voxelCap\":1000,\"poseCorrection\":true}", p.headerDefaultsJson)
            assertEquals(1000, p.appliedSettings.hardVoxelCap)
        }
    }

    /// Little-endian unsigned 16-bit depth sample in millimetres at (x, y).
    private fun sample(p: RawFramePacket, x: Int, y: Int): Int {
        val i = p.depthRowStride * y + 2 * x
        val lo = p.depth.buffer.get(i).toInt() and 0xFF
        val hi = p.depth.buffer.get(i + 1).toInt() and 0xFF
        return lo or (hi shl 8)
    }

    /// Little-endian unsigned 16-bit millimetre sample of the SECOND depth
    /// map at (x, y) — tight rows of `width` samples.
    private fun u16(p: PooledBuffer, x: Int, y: Int): Int {
        val i = 2 * (y * 32 + x)
        val lo = p.buffer.get(i).toInt() and 0xFF
        val hi = p.buffer.get(i + 1).toInt() and 0xFF
        return lo or (hi shl 8)
    }
}
