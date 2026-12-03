package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * The START-supersede recording contract (review fix 1): a
 * `start(record=true)` — on an IDLE engine or superseding a live capture —
 * must leave the NEW session's recording OPEN once the worker queue drains
 * (writer attached, `recordingRequested` true, no "complete" file).
 *
 * The regression it pins: the old start went through the cancel mechanics
 * even on an idle engine, and the GL thread's cancel consumption posted
 * `fusion.reset()` AFTER the `configure`/`beginRecording` the start had
 * already queued — the reset closed the brand-new writer, so the recording
 * was silently lost (an empty "complete" file) and the new generation's
 * first packets were dropped. The fixed plugin order never queues a teardown
 * after its own session's writer: idle starts queue configure/beginRecording
 * alone; superseding starts queue abortRecording/reset FIRST (from
 * `cancelCaptureInternals`, platform thread), then configure/beginRecording.
 *
 * Pure/worker-level: uses an inline queue so no android.os is loaded.
 */
class StartSupersedesRecordingTest {

    /** Deterministic inline worker: posts are drained explicitly, FIFO. */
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
        var recordingPath: String? = null

        val callback = object : ScanFusion.ExtractCallback {
            override fun onReady(result: FusionResult, recordingPath: String?) {
                ready++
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
            modeLabel = "start-supersede-test",
            voxelSizeMeters = 0.005f,
        ),
        queue = queue,
    )

    /** One frame of the self-test's analytic cube scene from its orbit of
     *  poses — the proven-extractable packet fixture. */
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

    /** A temp recording target plus every artifact a writer leaves around it. */
    private class RecordingTarget(val file: File) {
        val partial = File(file.absolutePath + Recording.PARTIAL_EXTENSION)
        val meta = File(file.parent, file.name + ".meta.json")

        fun cleanup() {
            file.delete()
            partial.delete()
            meta.delete()
        }

        companion object {
            fun create(prefix: String): RecordingTarget =
                RecordingTarget(File.createTempFile(prefix, ".str1"))
        }
    }

    // ── the confirmed defect: start(record=true) on an IDLE engine ──────────

    @Test
    fun idleStartWithRecordingLeavesTheRecordingOpenOnceTheQueueDrains() {
        val queue = InlineQueue()
        val fusion = newFusion(queue)
        val target = RecordingTarget.create("structura-start-supersede")
        try {
            // IDLE engine: the fixed plugin queues ONLY the session's own work
            // (no cancel, no reset — hasLiveCapture() is false).
            fusion.configure(fusion.settings)
            fusion.beginRecording(target.file.absolutePath)
            queue.drain()

            assertTrue("the writer is attached — the start did not close it",
                fusion.recordingStats() != null)
            assertTrue("recordingRequested survived the drained queue",
                fusion.isRecordingRequested)
            assertEquals(target.file.absolutePath, fusion.currentRecordingPath())
            assertFalse("the writer is still OPEN (no premature final file)",
                target.file.exists())
            assertTrue("the open recording lives in its .partial",
                target.partial.exists())

            // The new session's frames land in the still-open writer.
            assertTrue(fusion.submit(scenePacket(fusion, 1)))
            queue.drain()
            assertEquals("the frame was recorded, not dropped by a late reset",
                1, fusion.recordingStats()!!.framesWritten.get())
            assertFalse("still open after integrating", target.file.exists())

            // Only the eventual finish closes it — with the frame inside.
            val finish = Capture()
            fusion.finalizeCapture(finish.callback)
            queue.drain()
            assertEquals(1, finish.ready)
            assertEquals("finish links the healthy recording",
                target.file.absolutePath, finish.recordingPath)
            assertTrue(target.file.exists())
        } finally {
            target.cleanup()
        }
    }

    // ── the fixed supersede order: teardown BEFORE the new writer opens ─────

    @Test
    fun supersedingStartTearsDownTheOldSessionBeforeOpeningTheNewRecording() {
        val queue = InlineQueue()
        val fusion = newFusion(queue)
        fusion.configure(fusion.settings)
        queue.drain()
        val oldTarget = RecordingTarget.create("structura-superseded-old")
        val newTarget = RecordingTarget.create("structura-superseded-new")
        try {
            // A LIVE checkpointed capture with an open recording…
            fusion.beginRecording(oldTarget.file.absolutePath)
            queue.drain()
            assertTrue(fusion.submit(scenePacket(fusion, 1)))
            queue.drain()
            val checkpoint = Capture()
            fusion.checkpoint(checkpoint.callback)
            queue.drain()
            assertEquals(1, checkpoint.ready)
            assertTrue(fusion.recordingStats() != null)
            val oldGeneration = fusion.generation

            // …the NEW start (live capture) queues, in order:
            // cancelCaptureInternals → abortRecording + reset, THEN its own
            // configure + beginRecording. Nothing runs after the new writer.
            fusion.abortRecording()
            fusion.reset()
            fusion.configure(CaptureSettings(modeLabel = "superseding",
                voxelSizeMeters = 0.01f))
            fusion.beginRecording(newTarget.file.absolutePath)
            // A frame still in flight from the OLD generation is dropped.
            assertTrue(fusion.submit(scenePacket(fusion, 5)))
            queue.drain()

            // reset AND configure each bump the generation — both run before
            // any packet of the new session is accepted.
            assertEquals("the new session is a new generation",
                oldGeneration + 2, fusion.generation)
            assertEquals("the superseded grid is gone — no stale integration",
                0, fusion.counters.integrated.get())
            assertEquals("the stale old-generation frame was dropped", 1,
                fusion.counters.droppedQueueFull.get())
            assertFalse("the OLD recording never claimed its final name",
                oldTarget.file.exists())
            assertTrue("the OLD recording stays as flagged salvage",
                oldTarget.partial.exists())
            // The NEW recording is OPEN — the supersede did not kill it.
            assertEquals("the new session records to its own file",
                newTarget.file.absolutePath, fusion.currentRecordingPath())
            assertNotNull("the new writer is attached", fusion.recordingStats())
            assertTrue("recordingRequested is true for the new session",
                fusion.isRecordingRequested)
            assertFalse("the new writer is still open (no premature final file)",
                newTarget.file.exists())
        } finally {
            oldTarget.cleanup()
            newTarget.cleanup()
        }
    }

    // ── documents WHY the queue order matters (the old GL-posted reset) ─────

    @Test
    fun aResetPostedAfterBeginRecordingStillClosesWhatItFinds() {
        val queue = InlineQueue()
        val fusion = newFusion(queue)
        val target = RecordingTarget.create("structura-late-reset")
        try {
            fusion.configure(fusion.settings)
            fusion.beginRecording(target.file.absolutePath)
            queue.drain()
            assertTrue(fusion.recordingStats() != null)

            // The OLD bug's order: a reset landing AFTER the new writer opened
            // closes it — exactly what the fixed start must never queue after
            // its own beginRecording.
            fusion.reset()
            queue.drain()

            assertNull("a late reset closes the open recording it finds",
                fusion.recordingStats())
            // …and a healthy close renames the .partial to the FINAL name:
            // a "complete" file with zero frames — the silent-loss signature
            // of the old idle-start bug.
            assertTrue("the closed-off recording claims the final name",
                target.file.exists())
            assertFalse(target.partial.exists())
            assertFalse(fusion.isRecordingRequested)
        } finally {
            target.cleanup()
        }
    }
}
