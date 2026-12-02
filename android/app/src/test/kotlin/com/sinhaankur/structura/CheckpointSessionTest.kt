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

    @Test
    fun resumeIsTrueOnlyForARunningCheckpointSession() {
        val liveness = StructuraCapturePlugin.CheckpointLiveness()
        assertFalse("nothing before start/checkpoint", liveness.canContinue(true))
        liveness.onNewSession()
        assertFalse("a plain recording session is not a checkpoint session",
            liveness.canContinue(true))

        liveness.onCheckpointRequested()
        assertTrue(liveness.canContinue(true))
        assertFalse("a PAUSED checkpoint session is not continuable right now",
            liveness.canContinue(false))
    }

    @Test
    fun finishAndCancelCloseTheGateEvenWhileTheSessionStillRuns() {
        val liveness = StructuraCapturePlugin.CheckpointLiveness()
        liveness.onCheckpointRequested()
        liveness.onSessionClosed() // finish accepted, or cancel
        assertFalse(liveness.canContinue(true))
    }

    @Test
    fun aFreshStartIsNeverAContinuationOfAnOldCheckpoint() {
        val liveness = StructuraCapturePlugin.CheckpointLiveness()
        liveness.onCheckpointRequested()
        liveness.onSessionClosed()
        liveness.onNewSession()
        assertFalse(liveness.canContinue(true))
    }
}
