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
 * (`ios/Runner/FrameRecorder.swift`). This reads a sample that encoder
 * produced on GitHub's macOS runner (`test/fixtures/ios_sample.str1`,
 * three synthetic frames) with the Android reader and replays it through the
 * Android scan engine: proof that a recording from an iPhone stays readable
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
    }

    /// Little-endian unsigned 16-bit depth sample in millimetres at (x, y).
    private fun sample(p: RawFramePacket, x: Int, y: Int): Int {
        val i = p.depthRowStride * y + 2 * x
        val lo = p.depth.buffer.get(i).toInt() and 0xFF
        val hi = p.depth.buffer.get(i + 1).toInt() and 0xFF
        return lo or (hi shl 8)
    }
}
