package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * The CHECKPOINT state machine of [ScanFusion], on the JVM: a checkpoint
 * extracts and delivers exactly like finish but keeps the grid, the counters,
 * the generation and the recording alive — and the eventual finish still
 * closes the recording exactly once with every frame fused across the
 * checkpoint. Uses an inline worker queue so no android.os is loaded.
 */
class ScanFusionCheckpointTest {

    /** Deterministic inline worker: posts are drained explicitly, FIFO,
     *  including work posted while draining. */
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

    /** Records one extraction outcome each way, like the real callbacks. */
    private class Capture {
        var ready = 0
        var failed = 0
        var code: String? = null
        var result: FusionResult? = null
        var recordingPath: String? = null

        val callback = object : ScanFusion.ExtractCallback {
            override fun onReady(result: FusionResult, recordingPath: String?) {
                ready++
                this@Capture.result = result
                this@Capture.recordingPath = recordingPath
            }

            override fun onFailed(code: String, message: String) {
                failed++
                this@Capture.code = code
            }
        }
    }

    private fun newFusion(queue: InlineQueue): ScanFusion = ScanFusion(
        settings = CaptureSettings(
            modeLabel = "checkpoint-test",
            voxelSizeMeters = 0.005f,
        ),
        queue = queue,
    )

    /** One frame of the self-test's analytic cube scene from its orbit of
     *  poses — the proven-extractable packet fixture (ReplayDeterminismTest
     *  uses the same recipe; a single flat wall has no corner coverage). */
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

    private fun submit(fusion: ScanFusion, queue: InlineQueue, count: Int, firstIndex: Int) {
        repeat(count) { i ->
            // Drain after every packet, like a real-time worker keeping up —
            // a burst without draining is (correctly) dropped by MAX_PENDING.
            assertTrue("packet $i accepted",
                fusion.submit(scenePacket(fusion, firstIndex + i)))
            queue.drain()
        }
    }

    @Test
    fun checkpointKeepsGenerationAndCountersAndAcceptsFurtherFrames() {
        val queue = InlineQueue()
        val fusion = newFusion(queue)
        fusion.configure(fusion.settings)
        queue.drain()
        val generation = fusion.generation
        assertEquals(1, generation) // configure bumped exactly once

        submit(fusion, queue, 5, firstIndex = 1)
        queue.drain()
        assertEquals(5, fusion.counters.submitted.get())
        assertEquals(5, fusion.counters.integrated.get())

        val checkpoint = Capture()
        fusion.checkpoint(checkpoint.callback)
        queue.drain()
        assertEquals("checkpoint delivered a mesh", 1, checkpoint.ready)
        assertEquals(0, checkpoint.failed)
        assertNotNull(checkpoint.result)
        assertTrue(checkpoint.result!!.triangleCount > 0)
        assertNull("no recording is open, so no path", checkpoint.recordingPath)

        // NOTHING was torn down: same generation, counters not reset.
        assertEquals("checkpoint must not bump the generation", generation, fusion.generation)
        assertEquals("checkpoint must not reset counters", 5, fusion.counters.integrated.get())

        // …and the live session keeps fusing into the SAME grid.
        submit(fusion, queue, 5, firstIndex = 100)
        queue.drain()
        assertEquals(10, fusion.counters.submitted.get())
        assertEquals("frames after the checkpoint integrate into the same scan",
            10, fusion.counters.integrated.get())
    }

    @Test
    fun finishAfterCheckpointYieldsTheSameFreshExtraction() {
        val queue = InlineQueue()
        val fusion = newFusion(queue)
        fusion.configure(fusion.settings)
        queue.drain()
        submit(fusion, queue, 4, firstIndex = 1)
        queue.drain()

        val checkpoint = Capture()
        fusion.checkpoint(checkpoint.callback)
        queue.drain()
        val finish = Capture()
        fusion.finalizeCapture(finish.callback)
        queue.drain()

        assertEquals(1, checkpoint.ready)
        assertEquals(1, finish.ready)
        assertNull(checkpoint.recordingPath)
        // Nothing was integrated in between: the finish re-extracts the SAME
        // grid deterministically — byte-identical mesh.
        assertEquals(
            checkpoint.result!!.meshSha256(),
            finish.result!!.meshSha256())
    }

    @Test
    fun checkpointLeavesTheRecordingOpenAndFinishClosesItExactlyOnce() {
        val queue = InlineQueue()
        val fusion = newFusion(queue)
        fusion.configure(fusion.settings)
        queue.drain()
        val file = File.createTempFile("structura-checkpoint-recording", ".str1")
        val partial = File(file.absolutePath + Recording.PARTIAL_EXTENSION)
        try {
            fusion.beginRecording(file.absolutePath)
            queue.drain()
            submit(fusion, queue, 3, firstIndex = 1)
            queue.drain()

            val checkpoint = Capture()
            fusion.checkpoint(checkpoint.callback)
            queue.drain()
            assertEquals(1, checkpoint.ready)
            assertNull("the recording is still an open .partial", checkpoint.recordingPath)
            assertFalse("checkpoint must not close the recording", file.exists())
            assertTrue("the open recording stays attached",
                fusion.recordingStats() != null)

            // Frames AFTER the checkpoint land in the still-open recording.
            submit(fusion, queue, 3, firstIndex = 100)
            queue.drain()

            val finish = Capture()
            fusion.finalizeCapture(finish.callback)
            queue.drain()
            assertEquals(1, finish.ready)
            assertEquals("finish links the healthy recording", file.absolutePath,
                finish.recordingPath)
            assertTrue("the recording was finalized exactly once", file.exists())
            assertFalse("the partial was renamed, not duplicated", partial.exists())
            assertNull("the writer is detached after finish", fusion.recordingStats())
            val data = RecordingReader.read(file.absolutePath)
            assertEquals("every frame across the checkpoint was recorded", 6,
                data.packets.size)
            assertFalse(data.truncated)
        } finally {
            file.delete()
            partial.delete()
            File(file.parent, file.name + ".meta.json").delete()
        }
    }

    @Test
    fun checkpointFailureKeepsTheSessionAliveForMoreFrames() {
        val queue = InlineQueue()
        val fusion = newFusion(queue)
        fusion.configure(fusion.settings)
        queue.drain()
        val generation = fusion.generation

        // Nothing integrated yet: the same typed empty-capture code as finish…
        val checkpoint = Capture()
        fusion.checkpoint(checkpoint.callback)
        queue.drain()
        assertEquals(0, checkpoint.ready)
        assertEquals(1, checkpoint.failed)
        assertEquals("no-frames", checkpoint.code)

        // …and the session is unharmed: frames still fuse, generation stable.
        submit(fusion, queue, 2, firstIndex = 1)
        queue.drain()
        assertEquals(2, fusion.counters.integrated.get())
        assertEquals(generation, fusion.generation)

        val again = Capture()
        fusion.checkpoint(again.callback)
        queue.drain()
        assertEquals("a filled grid now checkpoints cleanly", 1, again.ready)
    }
}
