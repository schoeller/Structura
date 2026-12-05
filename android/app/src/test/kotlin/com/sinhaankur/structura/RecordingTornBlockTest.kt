package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.io.OutputStream

/**
 * A write that fails after a frame block's header reached the stream leaves
 * a TORN block. The writer used to keep accepting frames, so every later
 * frame was appended behind the tear — where the salvage reader stops (or
 * misreads). After the failure the writer must refuse every later append
 * without writing a byte, and salvage must recover exactly the frames
 * before the tear.
 */
class RecordingTornBlockTest {

    /**
     * The real partial file behind a stream that fails ONE write like a
     * short write: the first bytes of the block header reach the file, then
     * the write throws. Every byte that reaches the file afterwards is
     * counted — the assertion of this test.
     */
    private class TearingStream(private val delegate: OutputStream) : OutputStream() {
        /** Arm the NEXT write to fail after its first 8 bytes. */
        var failNextWrite = false

        /** Bytes that reached the file. */
        var bytesOnFile = 0L
            private set

        /** Bytes that reached the file AFTER the failed write. */
        var bytesAfterFailure = 0L
            private set

        /** Writes attempted after the failed write. */
        var writesAfterFailure = 0
            private set

        private var failed = false

        override fun write(b: Int) = write(byteArrayOf(b.toByte()), 0, 1)

        override fun write(b: ByteArray, off: Int, len: Int) {
            if (failNextWrite) {
                failNextWrite = false
                failed = true
                val head = minOf(len, 8)
                delegate.write(b, off, head)
                bytesOnFile += head
                throw IOException("simulated write failure")
            }
            if (failed) writesAfterFailure++
            delegate.write(b, off, len)
            bytesOnFile += len
        }

        override fun close() = delegate.close()
    }

    private class TearingFactory : RecordingStreamFactory {
        val streams = ArrayList<TearingStream>()
        override fun open(file: File): OutputStream =
            TearingStream(FileOutputStream(file)).also { streams.add(it) }
    }

    /** Minimal one-frame packet (depth only — an I/O test needs no payload extras). */
    private fun packet(id: Long, settings: CaptureSettings): RawFramePacket {
        val w = 16
        val h = 12
        val depth = ByteArray(w * h * 2) { ((it * 7 + 3 + id).toInt() and 0xFF).toByte() }
        return RawFramePacket(
            packetId = id, frameTimestampNanos = id, depthTimestampNanos = id,
            cameraTimestampNanos = 0, trackingState = TrackingStates.TRACKING,
            pose = FramePose(0f, 0f, 0f, 0f, 0f, 0f, 1f),
            depthIntrinsics = Intrinsics(20f, 20f, 8f, 6f, w, h),
            cpuIntrinsics = null,
            depth = PooledBuffer.allocate(depth.size).apply {
                buffer.put(depth); buffer.flip()
            },
            depthWidth = w, depthHeight = h, depthRowStride = w * 2,
            confidence = null, confidenceRowStride = 0,
            cameraYuv = null, depthToCameraPixels = null, settings = settings,
        )
    }

    private fun cleanup(file: File) {
        File(file.parent, file.name + ".partial").delete()
        File(file.parent, file.name + ".meta.json").delete()
        file.delete()
    }

    @Test
    fun nothingIsWrittenBehindATornBlockAndSalvageKeepsTheFramesBeforeIt() {
        val file = File.createTempFile("structura-torn-block", ".str1")
        try {
            val settings = CaptureSettings(modeLabel = "torn-block")
            val factory = TearingFactory()
            var fakeClock = 0L
            // A sync on EVERY append: each frame block (header + payload +
            // CRC) is flushed to the file stream as one write, so the failure
            // lands exactly after the block header of the armed frame.
            val writer = RecordingWriter(
                file.absolutePath,
                streamFactory = factory,
                syncIntervalMs = 1L,
                clockMs = { fakeClock += 10_000L; fakeClock },
            )
            writer.writeSettings(settings)
            val stream = factory.streams.single()
            val beforeTear = 3
            for (id in 1L..beforeTear) writer.append(packet(id, settings))
            val bytesBeforeTear = stream.bytesOnFile
            assertEquals("frames before the tear are on the file", 3, writer.frameCount())

            // Frame 4: the header reaches the file, the write fails.
            stream.failNextWrite = true
            assertThrows(IOException::class.java) { writer.append(packet(4, settings)) }
            val bytesAtTear = stream.bytesOnFile
            assertTrue("the header of the torn block may be out — nothing more",
                bytesAtTear - bytesBeforeTear <= 8L)

            // Frames 5..8 are REFUSED: no write is even attempted.
            for (id in 5L..8L) {
                assertThrows(RecordingException::class.java) { writer.append(packet(id, settings)) }
            }
            assertEquals(0, stream.writesAfterFailure)
            assertEquals(bytesAtTear, stream.bytesOnFile)
            assertEquals("only the frames before the tear were written", 3, writer.frameCount())
            assertEquals("one real failure + four refusals", 5L, writer.stats.appendFailures.get())
            assertTrue(!writer.stats.complete)

            // close() still leaves the .partial file and the meta file, and
            // the buffered remainder of the torn block is NOT flushed behind
            // the tear.
            assertThrows(RecordingException::class.java) { writer.close() }
            assertEquals(0, stream.writesAfterFailure)
            assertEquals(bytesAtTear, stream.bytesOnFile)
            val partial = File(file.parent, file.name + Recording.PARTIAL_EXTENSION)
            assertTrue("the salvage artifact stays", partial.isFile)
            assertTrue("no complete file is produced", !file.exists())
            val meta = File(file.parent, file.name + ".meta.json").readText()
            assertTrue(meta.contains("\"complete\":false"))
            assertTrue(meta.contains("\"frames\":$beforeTear"))
            assertEquals(bytesAtTear, partial.length())

            // Salvage recovers EXACTLY the frames before the tear.
            val salvaged = RecordingReader.readRecovering(partial.absolutePath)
            assertEquals(beforeTear, salvaged.packets.size)
            assertTrue(salvaged.truncated)
            assertEquals(listOf(1L, 2L, 3L), salvaged.packets.map { it.packetId })
            assertEquals(settings.modeLabel, salvaged.settings.modeLabel)
        } finally {
            cleanup(file)
        }
    }

    @Test
    fun abortAfterATornBlockWritesNothingFurther() {
        val file = File.createTempFile("structura-torn-abort", ".str1")
        try {
            val settings = CaptureSettings(modeLabel = "torn-abort")
            val factory = TearingFactory()
            var fakeClock = 0L
            val writer = RecordingWriter(
                file.absolutePath,
                streamFactory = factory,
                syncIntervalMs = 1L,
                clockMs = { fakeClock += 10_000L; fakeClock },
            )
            writer.writeSettings(settings)
            writer.append(packet(1, settings))
            val stream = factory.streams.single()
            stream.failNextWrite = true
            assertThrows(IOException::class.java) { writer.append(packet(2, settings)) }
            val bytesAtTear = stream.bytesOnFile

            // A superseding start / cancel aborts the writer.
            writer.abort()
            assertEquals(0, stream.writesAfterFailure)
            assertEquals(bytesAtTear, stream.bytesOnFile)
            val partial = File(file.parent, file.name + Recording.PARTIAL_EXTENSION)
            val salvaged = RecordingReader.readRecovering(partial.absolutePath)
            assertEquals(1, salvaged.packets.size)
        } finally {
            cleanup(file)
        }
    }

    @Test
    fun aHealthyRecordingIsUnaffected() {
        val file = File.createTempFile("structura-untorn", ".str1")
        try {
            val settings = CaptureSettings(modeLabel = "untorn")
            val factory = TearingFactory()
            RecordingWriter(file.absolutePath, streamFactory = factory).use { w ->
                w.writeSettings(settings)
                repeat(3) { w.append(packet(it + 1L, settings)) }
            }
            val stream = factory.streams.single()
            assertEquals(0, stream.writesAfterFailure)
            assertTrue(file.isFile)
            val data = RecordingReader.read(file.absolutePath)
            assertEquals(3, data.packets.size)
            assertTrue(!data.truncated)
        } finally {
            cleanup(file)
        }
    }
}
