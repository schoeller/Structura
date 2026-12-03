package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Worker-queue refusal handling (review fix 5): after [ScanFusion.shutdown]
 * the queue no longer accepts work — a finish/checkpoint/diagnostics callback
 * posted into it used to never run, and the Dart side waited out the full
 * 60 s finish watchdog for an answer that would never come. Every
 * callback-bearing worker post now answers IMMEDIATELY with the typed
 * `worker-stopped` failure (or the error-marker JSON for diagnostics) when
 * the post is refused. Pure: no android.os, no worker thread needed.
 */
class WorkerStoppedCallbackTest {

    /** A queue that refuses every post — the state after HandlerThread quit. */
    private class StoppedQueue : ScanFusion.WorkerQueue {
        var refused: Runnable? = null
        override fun post(r: Runnable): Boolean {
            refused = r
            return false
        }
    }

    private fun stoppedFusion(): ScanFusion = ScanFusion(
        settings = CaptureSettings(
            modeLabel = "worker-stopped-test",
            voxelSizeMeters = 0.005f,
        ),
        queue = StoppedQueue(),
    )

    @Test
    fun finalizeCaptureAnswersWorkerStoppedSynchronously() {
        val fusion = stoppedFusion()
        var ready = 0
        var failures = 0
        var failedCode: String? = null
        var failedMessage: String? = null
        fusion.finalizeCapture(object : ScanFusion.ExtractCallback {
            override fun onReady(result: FusionResult, recordingPath: String?) {
                ready++
            }

            override fun onFailed(code: String, message: String) {
                failures++
                failedCode = code
                failedMessage = message
            }
        })
        assertEquals("the callback ran synchronously — no watchdog wait", 1, failures)
        assertEquals(0, ready)
        assertEquals(ScanFusion.WORKER_STOPPED, failedCode)
        assertTrue("the message says the engine was shut down",
            failedMessage!!.contains("shut down"))
    }

    @Test
    fun checkpointAnswersWorkerStoppedSynchronously() {
        val fusion = stoppedFusion()
        var ready = 0
        var failedCode: String? = null
        fusion.checkpoint(object : ScanFusion.ExtractCallback {
            override fun onReady(result: FusionResult, recordingPath: String?) {
                ready++
            }

            override fun onFailed(code: String, message: String) {
                failedCode = code
            }
        })
        assertEquals(0, ready)
        assertEquals(ScanFusion.WORKER_STOPPED, failedCode)
    }

    @Test
    fun diagnosticsStillAnswersWhenTheQueueRefuses() {
        val fusion = stoppedFusion()
        var answers = 0
        var json: String? = null
        fusion.diagnostics { report ->
            answers++
            json = report
        }
        assertEquals("exactly one answer, immediately", 1, answers)
        assertEquals("the answer is the typed error-marker JSON",
            "{\"error\":\"worker-stopped\"}", json)
    }

    @Test
    fun endRecordingStillAnswersWhenTheQueueRefuses() {
        val fusion = stoppedFusion()
        var answers = 0
        var path: String? = "sentinel"
        fusion.endRecording { closed ->
            answers++
            path = closed
        }
        assertEquals(1, answers)
        assertNull("null = no healthy recording", path)
    }

    @Test
    fun aLiveQueueStillRunsThePostedBody() {
        // Control: the same callbacks flow through an accepting queue, where
        // the body itself runs (here: an empty grid fails typed "no-frames" —
        // the WORKER's answer, not the queue-refusal answer).
        val accepting = object : ScanFusion.WorkerQueue {
            override fun post(r: Runnable): Boolean {
                r.run() // inline drain, like the JVM test queues
                return true
            }
        }
        val fusion = ScanFusion(
            settings = CaptureSettings(modeLabel = "worker-live-test",
                voxelSizeMeters = 0.005f),
            queue = accepting,
        )
        var bodyCode: String? = null
        fusion.finalizeCapture(object : ScanFusion.ExtractCallback {
            override fun onReady(result: FusionResult, recordingPath: String?) {}
            override fun onFailed(code: String, message: String) {
                bodyCode = code
            }
        })
        assertEquals("the body ran and answered with its OWN typed code",
            "no-frames", bodyCode)
        var answered = false
        fusion.diagnostics { _ -> answered = true }
        assertTrue(answered)
    }
}
