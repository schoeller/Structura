package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The pure finish/checkpoint single-flight and resume-gate state of
 * [StructuraCapturePlugin] — no Android/ARCore objects, so the plugin class
 * itself is never constructed (it needs an Activity); these are the exact
 * nested classes the plugin delegates to.
 */
class CheckpointSessionTest {

    private fun request(checkpoint: Boolean = false): StructuraCapturePlugin.FinishRequest =
        StructuraCapturePlugin.FinishRequest(isCheckpoint = checkpoint)

    // ── FinishSlot: the shared single-flight of finish and checkpoint ────────

    @Test
    fun aSecondFinishWhileOneIsUnsettledIsRejected() {
        val slot = StructuraCapturePlugin.FinishSlot()
        val first = request()
        assertTrue(slot.publish(first))
        assertFalse("the typed finish-in-progress path",
            slot.publish(request()))
        // …and a checkpoint racing the unsettled finish is rejected the same way.
        assertFalse(slot.publish(request(checkpoint = true)))
        first.fail("no-frames", "empty")
        assertTrue("settling the first request frees the slot", slot.publish(request()))
    }

    @Test
    fun aFinishRacingAnUnsettledCheckpointIsRejectedSymmetrically() {
        val slot = StructuraCapturePlugin.FinishSlot()
        val checkpoint = request(checkpoint = true)
        assertTrue(slot.publish(checkpoint))
        assertTrue("the checkpoint request keeps its flavour",
            checkpoint.isCheckpoint)
        assertFalse(slot.publish(request()))
        assertFalse(slot.publish(request(checkpoint = true)))
    }

    @Test
    fun glClaimsTheRequestOnceAndCancelSupersedesTheUnsettledOne() {
        val slot = StructuraCapturePlugin.FinishSlot()
        val req = request()
        val clearOnSettle = Runnable { slot.clear(req) }
        req.onFirstSettle = { clearOnSettle.run() }
        assertTrue(slot.publish(req))

        assertSame(req, slot.takeForGl())
        assertNull("claim-once: the GL thread never dispatches it twice",
            slot.takeForGl())
        // The request REMAINS visible to cancel until it settles.
        assertSame(req, slot.unsettled())
        req.fail("cancelled", "Capture cancelled.")
        assertNull("settling clears the slot", slot.unsettled())
        // A settled request never blocks a new one.
        assertTrue(slot.publish(request()))
    }

    @Test
    fun clearOnlyDropsItsOwnRequest() {
        val slot = StructuraCapturePlugin.FinishSlot()
        val first = request()
        assertTrue(slot.publish(first))
        first.fail("x", "settle the first")
        val second = request()
        assertTrue(slot.publish(second))
        slot.clear(first) // stale cleanup from the settled request
        assertSame("a stale clear must not evict the live request", second,
            slot.unsettled())
    }

    // ── CheckpointLiveness: the resume/Continue gate ─────────────────────────

    /** The corrected session lifecycle in miniature: the renderer confirms
     *  the open, only then can a checkpoint arm the gate. */
    @Test
    fun resumeIsTrueOnlyForARunningCheckpointSession() {
        val liveness = StructuraCapturePlugin.CheckpointLiveness()
        assertFalse("nothing before start/checkpoint", liveness.canContinue(true))
        liveness.onNewSession()
        assertFalse("a plain recording session is not a checkpoint session",
            liveness.canContinue(true))

        liveness.onSessionOpened() // renderer ack: Session.resume() succeeded
        assertFalse("open alone is not a checkpoint continuation",
            liveness.canContinue(true))
        liveness.onCheckpointRequested()
        assertTrue(liveness.canContinue(true))
        assertFalse("a PAUSED checkpoint session is not continuable right now",
            liveness.canContinue(false))
    }

    @Test
    fun finishAndCancelCloseTheGateEvenWhileTheSessionStillRuns() {
        val liveness = StructuraCapturePlugin.CheckpointLiveness()
        liveness.onSessionOpened()
        liveness.onCheckpointRequested()
        liveness.onSessionClosed() // finish accepted, or cancel
        assertFalse(liveness.canContinue(true))
        assertFalse("the closed session is also no longer open",
            liveness.hasOpenSession())
    }

    @Test
    fun aFreshStartIsNeverAContinuationOfAnOldCheckpoint() {
        val liveness = StructuraCapturePlugin.CheckpointLiveness()
        liveness.onSessionOpened()
        liveness.onCheckpointRequested()
        liveness.onSessionClosed()
        liveness.onNewSession()
        assertFalse(liveness.canContinue(true))
    }

    // ── item 1: EVERY close path shuts the gate (resume() on a closed capture
    //    must answer false — never a ghost continuation) ─────────────────────

    @Test
    fun closingTheSessionShutsTheGateForEveryLaterProbe() {
        val liveness = StructuraCapturePlugin.CheckpointLiveness()
        liveness.onSessionOpened()
        liveness.onCheckpointRequested()
        assertTrue(liveness.canContinue(true))

        // dispose/shutdown or a session-failed-to-open path — the same ack
        // the finish handshake and cancel funnel through.
        liveness.onSessionClosed()
        assertFalse("no session, no continuation", liveness.canContinue(true))
        assertFalse(liveness.hasOpenSession())

        // A resume CONSUMED against the dead session reports closed again —
        // it must never re-open the gate.
        liveness.onSessionClosed()
        assertFalse(liveness.canContinue(true))
    }

    // ── item 2: a checkpoint on a CLOSED capture never arms the gate ────────

    @Test
    fun aCheckpointWithoutAnOpenSessionNeverArmsTheGate() {
        val liveness = StructuraCapturePlugin.CheckpointLiveness()
        // No renderer open ack: the "session" exists only in the caller's mind.
        liveness.onCheckpointRequested()
        assertFalse("a checkpoint on a dead capture is not armed",
            liveness.canContinue(true))

        // Even a LATER successful open does not retroactively arm it: the
        // armed state comes only from a checkpoint accepted while open.
        liveness.onSessionOpened()
        assertFalse("the stale checkpoint request stays unarmed",
            liveness.canContinue(true))
        liveness.onCheckpointRequested()
        assertTrue("a fresh checkpoint on the open session continues",
            liveness.canContinue(true))
    }

    @Test
    fun aCheckpointAfterAClosedSessionCannotReArmTheGhost() {
        // The FAILED-finish ghost: finish always closes the session (even when
        // its extraction fails); a later checkpoint must stay inert.
        val liveness = StructuraCapturePlugin.CheckpointLiveness()
        liveness.onSessionOpened()
        liveness.onSessionClosed() // finish (extraction FAILED) closed it
        liveness.onCheckpointRequested()
        assertFalse("no ghost continuation on a closed session",
            liveness.canContinue(true))
        assertFalse(liveness.hasOpenSession())
    }

    // ── item 6: a fresh start is not a continuation until the renderer
    //    confirms the new session is open ────────────────────────────────────

    @Test
    fun aNewSessionRequestShutsTheGateUntilTheRendererConfirmsTheOpen() {
        val liveness = StructuraCapturePlugin.CheckpointLiveness()
        liveness.onSessionOpened()
        liveness.onCheckpointRequested()
        assertTrue(liveness.canContinue(true))

        // `start` supersedes the live checkpoint session (cancel mechanics).
        liveness.onNewSession()
        assertFalse("the superseded checkpoint no longer continues",
            liveness.canContinue(true))
        assertFalse("and the new session is not open yet",
            liveness.hasOpenSession())

        // Only the renderer's verified open ack makes the (new) session
        // checkpointable again.
        liveness.onSessionOpened()
        assertFalse("open alone never continues an old checkpoint",
            liveness.canContinue(true))
    }

    // ── `resume`: probe versus explicit user Resume (ResumeGate) ───────────

    /** The plugin's `resume` body in miniature, driven through the pure
     *  [StructuraCapturePlugin.ResumeGate] decision the method delegates to.
     *  The plugin itself needs an Activity, so its fields are modelled here. */
    private class ResumeModel {
        var hasSession = true
        var sessionRunning = true
        var lifecyclePaused = false
        val liveness = StructuraCapturePlugin.CheckpointLiveness()
        var pausedByUser = false
        var resumeRequested = false

        fun checkpoint() = liveness.onCheckpointRequested()

        /** The `pause` channel method. */
        fun userPause() {
            pausedByUser = true
            sessionRunning = false // the renderer's glAckSessionPaused
        }

        /** The `resume` channel method; returns what Dart receives. */
        fun resume(unpause: Boolean?): Boolean {
            val d = StructuraCapturePlugin.ResumeGate.decide(
                unpause = unpause == true,
                hasSession = hasSession,
                sessionRunning = sessionRunning,
                lifecyclePaused = lifecyclePaused,
                continuable = liveness.hasOpenSession() && liveness.canContinue(sessionRunning),
            )
            if (d.raiseUnpause) {
                resumeRequested = true
                pausedByUser = false
            }
            return d.live
        }
    }

    @Test
    fun aProbeNeverUnpausesAUserPausedSession() {
        val m = ResumeModel()
        m.liveness.onSessionOpened()
        m.checkpoint()
        assertTrue("a running checkpoint session continues", m.resume(unpause = null))

        m.userPause()
        // Dart probes after every checkpoint — any number of times.
        repeat(5) {
            assertFalse("a paused session is not continuable right now", m.resume(unpause = null))
        }
        assertFalse("the probe raised no unpause request", m.resumeRequested)
        assertTrue("…and did not hand the user's pause to the lifecycle", m.pausedByUser)
    }

    @Test
    fun aRealUserResumeStillUnpausesAfterProbesHaveRun() {
        val m = ResumeModel()
        m.liveness.onSessionOpened()
        m.checkpoint()
        m.userPause()
        repeat(5) { m.resume(unpause = null) }

        // The call itself still answers the gate honestly (paused → false)…
        assertFalse(m.resume(unpause = true))
        // …and raises the unpause request the probes never raised.
        assertTrue(m.resumeRequested)
        assertFalse("the lifecycle owns the pause again", m.pausedByUser)

        // …and once the renderer verified the resume, the gate is live again.
        m.sessionRunning = true
        assertTrue(m.resume(unpause = null))
    }

    @Test
    fun anExplicitUnpauseIsRefusedWhereAProbeIsRefusedToo() {
        // A RUNNING session: a redundant resume would re-anchor the stats.
        val running = ResumeModel().apply { liveness.onSessionOpened(); checkpoint() }
        assertTrue(running.resume(unpause = true))
        assertFalse(running.resumeRequested)

        // A lifecycle-paused session belongs to the Activity lifecycle.
        val backgrounded = ResumeModel().apply { liveness.onSessionOpened(); checkpoint() }
        backgrounded.lifecyclePaused = true
        backgrounded.sessionRunning = false
        assertFalse(backgrounded.resume(unpause = true))
        assertFalse("the lifecycle un-pauses it on foreground itself", backgrounded.resumeRequested)

        // A closed session: never a ghost continuation.
        val closed = ResumeModel().apply { liveness.onSessionOpened(); checkpoint() }
        closed.hasSession = false
        closed.liveness.onSessionClosed()
        assertFalse(closed.resume(unpause = true))
        assertFalse(closed.resume(unpause = null))
        assertFalse(closed.resumeRequested)

        // A non-boolean `unpause` argument is not an unpause request.
        assertFalse(StructuraCapturePlugin.ResumeGate.decide(
            unpause = false, hasSession = true, sessionRunning = false,
            lifecyclePaused = false, continuable = false).raiseUnpause)
        assertEquals("unpause", StructuraCapturePlugin.ResumeGate.ARG_UNPAUSE)
    }

    // ── FinishRequest.fail reports whether it settled the request ──────────

    @Test
    fun failReportsOnlyTheFirstSettlement() {
        val req = request()
        var failed = 0
        req.onFail = { _, _ -> failed++ }
        req.onFirstSettle = { failed += 10 }
        assertTrue("the first failure settles the request", req.fail("finish-timeout", "t"))
        assertTrue(req.isSettled)
        assertFalse("a second failure changes nothing", req.fail("cancelled", "c"))
        assertEquals(11, failed)
        assertEquals("the first failure released every waiter", 0L, req.latch.count)
    }
}
