package com.sinhaankur.structura

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.io.OutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder

/** Real-layout recording tests, including payloads omitted by the old fixtures. */
class RecordingPayloadTest {
    private fun plane(bytes: ByteArray): PooledBuffer = PooledBuffer.allocate(bytes.size).apply {
        buffer.put(bytes)
        buffer.flip()
    }

    private fun bytes(buffer: PooledBuffer, count: Int): ByteArray {
        val view = buffer.buffer.duplicate()
        view.position(0)
        return ByteArray(count).also { view.get(it) }
    }

    private fun yuvPlaneBytes(yuv: CameraYuvPlanes, plane: PooledBuffer, rowStride: Int, pixelStride: Int): ByteArray {
        val rows = if (plane === yuv.y) yuv.height else yuv.height / 2
        val width = if (plane === yuv.y) yuv.width else yuv.width / 2
        return bytes(plane, rowStride * (rows - 1) + pixelStride * (width - 1) + 1)
    }

    private fun fullPacket(settings: CaptureSettings): RawFramePacket {
        val w = 16
        val h = 12
        val depthStride = 40 // deliberately padded
        val confidenceStride = 24
        val depth = ByteArray(depthStride * (h - 1) + 2 * w) { (it * 13 + 7).toByte() }
        val confidence = ByteArray(confidenceStride * h) { (it * 11 + 200).toByte() }
        // Every depth sample is valid; confidence is varied but not used by I/O tests.
        for (row in 0 until h) for (col in 0 until w) {
            val i = row * depthStride + col * 2
            depth[i] = 0xD0.toByte()
            depth[i + 1] = 0x07 // 2 m
        }
        val cw = 8
        val ch = 6
        val y = ByteArray((w + 4) * (h - 1) + w) { it.toByte() }
        val u = ByteArray((cw + 3) * (ch - 1) + cw * 2) { (it * 3).toByte() }
        val v = ByteArray((cw + 7) * (ch - 1) + cw * 3) { (255 - it).toByte() }
        val uv = FloatArray(w * h * 2) { it + 0.25f }
        return RawFramePacket(
            packetId = 42, frameTimestampNanos = 11, depthTimestampNanos = 12,
            cameraTimestampNanos = 13, trackingState = TrackingStates.TRACKING,
            pose = FramePose(0.1f, -0.2f, 0.3f, 0.1f, -0.2f, 0.3f, 0.9f),
            depthIntrinsics = Intrinsics(151f, 149f, 7.25f, 6.5f, w, h),
            cpuIntrinsics = Intrinsics(301f, 303f, 15f, 13f, w * 2, h * 2),
            depth = plane(depth), depthWidth = w, depthHeight = h,
            depthRowStride = depthStride, confidence = plane(confidence),
            confidenceRowStride = confidenceStride,
            cameraYuv = CameraYuvPlanes(
                plane(y), plane(u), plane(v), w, h,
                w + 4, cw + 3, cw + 7, 1, 2, 3),
            depthToCameraPixels = uv, settings = settings,
        )
    }

    @Test
    fun confidenceYuvAndUvSurviveACompleteRecordingWithoutOverflow() {
        val settings = CaptureSettings(
            modeLabel = "full-payload", voxelSizeMeters = 0.017f,
            minDepthMeters = 0.35f, maxDepthMeters = 4.2f, maxWeight = 7f,
            hardVoxelCap = 12345, depthStepPixels = 3, minConfidence = 77,
            incidenceEnabled = false, minIncidenceCos = 0.31f,
            edgePolicy = DepthEdgePolicy.DROP, edgeWeight = 0.23f,
            integrationMode = IntegrationMode.VOXEL_CENTER,
        )
        val original = fullPacket(settings)
        val file = File.createTempFile("structura-full-payload", ".str1")
        try {
            RecordingWriter(file.absolutePath).use { writer ->
                writer.writeSettings(settings)
                writer.append(original)
            }
            val data = RecordingReader.read(file.absolutePath)
            assertEquals(1, data.packets.size)
            val actual = data.packets.single()
            assertEquals(original.contentHash(), actual.contentHash())
            // Do not rely on contentHash alone: its UV hash intentionally samples.
            assertArrayEquals(
                bytes(original.confidence!!, original.confidenceUsedBytes),
                bytes(actual.confidence!!, actual.confidenceUsedBytes))
            val expectedYuv = original.cameraYuv!!
            val actualYuv = actual.cameraYuv!!
            assertEquals(expectedYuv.uRowStride, actualYuv.uRowStride)
            assertEquals(expectedYuv.vRowStride, actualYuv.vRowStride)
            assertEquals(expectedYuv.uPixelStride, actualYuv.uPixelStride)
            assertEquals(expectedYuv.vPixelStride, actualYuv.vPixelStride)
            assertArrayEquals(
                yuvPlaneBytes(expectedYuv, expectedYuv.y, expectedYuv.yRowStride, expectedYuv.yPixelStride),
                yuvPlaneBytes(actualYuv, actualYuv.y, actualYuv.yRowStride, actualYuv.yPixelStride))
            assertArrayEquals(
                yuvPlaneBytes(expectedYuv, expectedYuv.u, expectedYuv.uRowStride, expectedYuv.uPixelStride),
                yuvPlaneBytes(actualYuv, actualYuv.u, actualYuv.uRowStride, actualYuv.uPixelStride))
            assertArrayEquals(
                yuvPlaneBytes(expectedYuv, expectedYuv.v, expectedYuv.vRowStride, expectedYuv.vPixelStride),
                yuvPlaneBytes(actualYuv, actualYuv.v, actualYuv.vRowStride, actualYuv.vPixelStride))
            assertArrayEquals(original.depthToCameraPixels, actual.depthToCameraPixels, 0f)
            val saved = data.settings
            assertEquals(settings.voxelSizeMeters, saved.voxelSizeMeters, 0f)
            assertEquals(settings.minDepthMeters, saved.minDepthMeters, 0f)
            assertEquals(settings.maxDepthMeters, saved.maxDepthMeters, 0f)
            assertEquals(settings.maxWeight, saved.maxWeight, 0f)
            assertEquals(settings.hardVoxelCap, saved.hardVoxelCap)
            assertEquals(settings.depthStepPixels, saved.depthStepPixels)
            assertEquals(settings.minConfidence, saved.minConfidence)
            assertEquals(settings.incidenceEnabled, saved.incidenceEnabled)
            assertEquals(settings.minIncidenceCos, saved.minIncidenceCos, 0f)
            assertEquals(settings.edgePolicy, saved.edgePolicy)
            assertEquals(settings.edgeWeight, saved.edgeWeight, 0f)
            assertEquals(settings.integrationMode, saved.integrationMode)
        } finally {
            file.delete()
            File(file.parent, file.name + ".meta.json").delete()
        }
    }

    @Test
    fun appendFailureLeavesOnlySalvageAndNoFinalRecording() {
        val file = File.createTempFile("structura-failed-writer", ".str1")
        val partial = File(file.parent, file.name + ".partial")
        var failWrites = false
        val ticks = java.util.concurrent.atomic.AtomicLong()
        try {
            // Appends land in a buffered stream, so a raw write failure no
            // longer surfaces mid-frame — it surfaces at the next durable
            // flush. A 1 ms interval with a ticking clock forces a flush on
            // EVERY append, restoring the original "append throws" contract.
            val writer = RecordingWriter(
                file.absolutePath,
                streamFactory = { target ->
                    val delegate = FileOutputStream(target)
                    object : OutputStream() {
                        override fun write(b: Int) {
                            if (failWrites) throw IOException("injected append failure")
                            delegate.write(b)
                        }

                        override fun write(b: ByteArray, off: Int, len: Int) {
                            if (failWrites) throw IOException("injected append failure")
                            delegate.write(b, off, len)
                        }

                        override fun flush() = delegate.flush()
                        override fun close() = delegate.close()
                    }
                },
                syncIntervalMs = 1L,
                clockMs = { ticks.incrementAndGet() },
            )
            writer.writeSettings(CaptureSettings())
            failWrites = true // header/settings succeed; only the append fails
            assertThrows(IOException::class.java) { writer.append(fullPacket(CaptureSettings())) }
            assertThrows(RecordingException::class.java) { writer.close() }
            assertFalse("a stale/final recording must not survive", file.exists())
            assertTrue("the incomplete stream remains as salvage", partial.exists())
            assertTrue(writer.stats.appendFailures.get() > 0)
            assertFalse(writer.stats.complete)
        } finally {
            file.delete()
            partial.delete()
            File(file.parent, file.name + ".meta.json").delete()
        }
    }

    @Test
    fun streamFailureSurfacingAtCloseStillLeavesOnlySalvage() {
        // The quiet variant of the failure path: with the DEFAULT interval a
        // fast test never flushes mid-recording, so the injected write failure
        // surfaces at close() instead — the durable-before-rename sync. The
        // contract is unchanged where it matters: no final recording, salvage
        // retained, stats honestly incomplete.
        val file = File.createTempFile("structura-late-failure", ".str1")
        val partial = File(file.parent, file.name + ".partial")
        var failWrites = false
        try {
            val writer = RecordingWriter(file.absolutePath, streamFactory = { target ->
                val delegate = FileOutputStream(target)
                object : OutputStream() {
                    override fun write(b: Int) {
                        if (failWrites) throw IOException("injected failure")
                        delegate.write(b)
                    }

                    override fun write(b: ByteArray, off: Int, len: Int) {
                        if (failWrites) throw IOException("injected failure")
                        delegate.write(b, off, len)
                    }

                    override fun flush() = delegate.flush()
                    override fun close() = delegate.close()
                }
            })
            writer.writeSettings(CaptureSettings())
            failWrites = true
            writer.append(fullPacket(CaptureSettings())) // buffered, no error yet
            assertThrows(RecordingException::class.java) { writer.close() }
            assertFalse(file.exists())
            assertTrue(partial.exists())
            assertFalse(writer.stats.complete)
            assertTrue(writer.stats.closeFailures.get() > 0)
        } finally {
            file.delete()
            partial.delete()
            File(file.parent, file.name + ".meta.json").delete()
        }
    }

    @Test
    fun closeWithoutSettingsCannotProduceAFinalRecording() {
        val file = File.createTempFile("structura-missing-settings", ".str1")
        val partial = File(file.parent, file.name + ".partial")
        try {
            val writer = RecordingWriter(file.absolutePath)
            assertThrows(RecordingException::class.java) { writer.close() }
            assertFalse(file.exists())
            assertTrue(partial.exists())
        } finally {
            file.delete()
            partial.delete()
            File(file.parent, file.name + ".meta.json").delete()
        }
    }

    @Test
    fun legacyV1SettingsRetainTheirLayoutAndUseTheLegacyEdgeWeightDefault() {
        val file = File.createTempFile("structura-legacy-v1", ".str1")
        try {
            val mode = "legacy-v1".toByteArray(Charsets.UTF_8)
            // V1 ends after integrationMode and has no edgeWeight field.
            val fields = ByteBuffer.allocate(mode.size + 39).order(ByteOrder.LITTLE_ENDIAN)
            fields.putInt(mode.size)
            fields.put(mode)
            fields.putFloat(0.04f)
            fields.putFloat(0.25f)
            fields.putFloat(8f)
            fields.putFloat(11f)
            fields.putInt(4321)
            fields.putInt(4)
            fields.putInt(91)
            fields.put(0)
            fields.putFloat(0.27f)
            fields.put(1)
            fields.put(1)
            val bytes = ByteBuffer.allocate(16 + fields.position()).order(ByteOrder.LITTLE_ENDIAN)
            bytes.putInt(Recording.MAGIC)
            bytes.putInt(Recording.LEGACY_VERSION)
            bytes.putInt(fields.position())
            bytes.put(fields.array())
            bytes.putInt(Recording.FOOTER)
            file.writeBytes(bytes.array())

            val data = RecordingReader.read(file.absolutePath)
            assertTrue(data.packets.isEmpty())
            assertFalse(data.truncated)
            assertEquals("legacy-v1", data.settings.modeLabel)
            assertEquals(0.04f, data.settings.voxelSizeMeters, 0f)
            assertEquals(4321, data.settings.hardVoxelCap)
            assertEquals(DepthEdgePolicy.DROP, data.settings.edgePolicy)
            assertEquals(IntegrationMode.VOXEL_CENTER, data.settings.integrationMode)
            // V1 cannot preserve a nondefault edgeWeight; its legacy default is explicit.
            assertEquals(0.5f, data.settings.edgeWeight, 0f)
        } finally {
            file.delete()
        }
    }

    @Test
    fun cleanEmptyRecordingEndsAtItsFooter() {
        val file = File.createTempFile("structura-empty-recording", ".str1")
        try {
            RecordingWriter(file.absolutePath).use { it.writeSettings(CaptureSettings()) }
            RecordingReader.open(file.absolutePath).use { source ->
                assertEquals(null, source.next())
                assertEquals(0, source.framesRead)
                assertFalse(source.truncated)
            }
        } finally {
            file.delete()
            File(file.parent, file.name + ".meta.json").delete()
        }
    }

    @Test
    fun trailingBytesAfterFooterAreRejectedInEveryMode() {
        val file = File.createTempFile("structura-trailing-footer", ".str1")
        try {
            RecordingWriter(file.absolutePath).use { it.writeSettings(CaptureSettings()) }
            FileOutputStream(file, true).use { it.write(0x5A) }
            assertThrows(RecordingException::class.java) { RecordingReader.read(file.absolutePath) }
            assertThrows(RecordingException::class.java) {
                RecordingReader.readRecovering(file.absolutePath)
            }
        } finally {
            file.delete()
            File(file.parent, file.name + ".meta.json").delete()
        }
    }
}
