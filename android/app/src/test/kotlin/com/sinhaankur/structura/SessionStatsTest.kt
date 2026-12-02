package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Pure JVM tests for the ARCore-free [SessionStats] accumulation contract:
 * per-frame interval classification at the interval's END, one transition per
 * TRACKING→lost episode, pause exclusion, the clamping invariants
 * (0 ≤ depthMs ≤ trackingMs ≤ durationMs), and the exact "sessionStats"
 * JSON key names shipped in the scan's finish diagnostics.
 */
class SessionStatsTest {

    private fun ms(value: Long): Long = value * 1_000_000L

    @Test
    fun trackingFramesAccumulateDurationAndTrackingTime() {
        val s = SessionStats()
        s.onFrame(tracking = true, depthSeen = false, nowNanos = 0L) // anchor
        s.onFrame(tracking = true, depthSeen = false, nowNanos = ms(10))
        s.onFrame(tracking = true, depthSeen = false, nowNanos = ms(25))

        assertEquals(25L, s.durationMs)
        assertEquals(25L, s.trackingMs)
        assertEquals("no fresh depth frame yet", 0L, s.depthMs)
        assertEquals(0L, s.trackingLostTransitions)
    }

    @Test
    fun trackingLostThenRegainedYieldsExactlyOneTransition() {
        val s = SessionStats()
        s.onFrame(true, false, 0L)
        s.onFrame(true, false, ms(10))
        s.onFrame(false, false, ms(20)) // TRACKING → lost: the one transition
        s.onFrame(false, false, ms(30)) // still lost: never a second transition
        s.onFrame(true, false, ms(40))
        s.onFrame(true, false, ms(50))

        assertEquals(1L, s.trackingLostTransitions)
        assertEquals("duration includes the lost span", 50L, s.durationMs)
        assertEquals("only tracked intervals bill trackingMs", 30L, s.trackingMs)
    }

    @Test
    fun startingLostThenFoundNeverCountsATransition() {
        val s = SessionStats()
        s.onFrame(false, false, 0L)
        s.onFrame(false, false, ms(10))
        s.onFrame(true, false, ms(20))

        assertEquals(0L, s.trackingLostTransitions)
        assertEquals(20L, s.durationMs)
        assertEquals(10L, s.trackingMs)
    }

    @Test
    fun depthTimeStartsAfterTheFirstFreshFrameAndStopsWhenTrackingIsLost() {
        val s = SessionStats()
        s.onFrame(true, false, 0L)
        s.onFrame(true, false, ms(10))  // tracking, but no fresh depth yet
        s.onFrame(true, true, ms(20))   // first fresh depth seen at this END
        s.onFreshDepthFrame()
        s.onFrame(true, true, ms(30))   // full interval with depth available
        s.onFrame(false, true, ms(40))  // non-tracking gap: depth paused
        s.onFrame(false, true, ms(50))
        s.onFrame(true, true, ms(60))   // depth resumes with tracking
        s.onFreshDepthFrame()

        assertEquals(60L, s.durationMs)
        assertEquals(40L, s.trackingMs)
        assertEquals("the 20–30 and 50–60 intervals bill depthMs", 20L, s.depthMs)
        assertEquals(1L, s.trackingLostTransitions)
        assertEquals(2L, s.freshDepthFrames)
    }

    @Test
    fun pausedTimeIsExcludedFromEveryTotal() {
        val s = SessionStats()
        s.onFrame(true, true, 0L)
        s.onFreshDepthFrame()
        s.onFrame(true, true, ms(10))
        s.onPause()
        s.onFrame(true, true, ms(500))  // stray frame during the pause: not billed
        s.onResume(ms(1_000))           // the 990 ms paused span is skipped whole
        s.onFrame(true, true, ms(1_010))

        assertEquals(20L, s.durationMs)
        assertEquals(20L, s.trackingMs)
        assertEquals(20L, s.depthMs)
        assertEquals("a user pause is not a tracking loss", 0L, s.trackingLostTransitions)
    }

    @Test
    fun finishDuringAPauseKeepsThePrePauseTotals() {
        val s = SessionStats()
        s.onFrame(true, true, 0L)
        s.onFreshDepthFrame()
        s.onFrame(true, true, ms(40))
        s.onPause()
        s.onResume(ms(90_000)) // user returns much later; no frame processed yet

        // Diagnostics read here: only the active time before the pause may be
        // billed — never negative, never the paused gap.
        assertEquals(40L, s.durationMs)
        assertEquals(40L, s.trackingMs)
        assertEquals(40L, s.depthMs)
    }

    @Test
    fun reversedSampleOrderClampsToZeroAndKeepsTheInvariants() {
        val s = SessionStats()
        s.onFrame(true, true, ms(100))
        s.onFreshDepthFrame()
        s.onFrame(true, true, ms(40)) // clock hiccup: negative delta must clamp

        assertEquals(0L, s.durationMs)
        assertEquals(0L, s.trackingMs)
        assertEquals(0L, s.depthMs)
        assertTrue(s.trackingMs <= s.durationMs)
        assertTrue(s.depthMs <= s.trackingMs)
    }

    @Test
    fun wholeMillisecondsAreTruncatedWhichPreservesTheInvariants() {
        val s = SessionStats()
        s.onFrame(true, false, 0L)
        s.onFrame(true, false, ms(2) + 999_999L) // 2.999999 ms → 2
        s.onFrame(false, false, ms(5) + 500_000L) // 5.5 ms → 5

        assertTrue("truncation must not invert trackingMs <= durationMs",
            s.trackingMs <= s.durationMs)
        assertTrue(s.depthMs <= s.trackingMs)
        assertEquals(5L, s.durationMs)
        assertEquals(2L, s.trackingMs)
    }

    @Test
    fun jsonUsesTheExactContractKeyNamesAndValues() {
        val s = SessionStats()
        s.onFrame(true, false, 0L)
        s.onFreshDepthFrame()
        s.onFrame(false, false, ms(1_234) + 567_890L)

        // The single interval ENDS not-tracking, so it bills duration but no
        // tracking time — and the transition is counted at that same end.
        assertEquals(
            "{\"durationMs\":1234,\"trackingMs\":0," +
                "\"trackingLostTransitions\":1,\"depthMs\":0,\"freshDepthFrames\":1}",
            s.toJson())
    }

    @Test
    fun freshStatsSerializeAsAZeroedContractObject() {
        assertEquals(
            "{\"durationMs\":0,\"trackingMs\":0," +
                "\"trackingLostTransitions\":0,\"depthMs\":0,\"freshDepthFrames\":0}",
            SessionStats().toJson())
    }

    @Test
    fun resetZeroesEverythingAndAccumulationRestartsCleanly() {
        val s = SessionStats()
        s.onFrame(true, true, 0L)
        s.onFreshDepthFrame()
        s.onFrame(false, true, ms(5))
        s.reset()

        assertEquals(0L, s.durationMs)
        assertEquals(0L, s.trackingMs)
        assertEquals(0L, s.depthMs)
        assertEquals(0L, s.trackingLostTransitions)
        assertEquals(0L, s.freshDepthFrames)

        // Like a fresh instance, the first sample after reset only anchors.
        s.onFrame(true, true, ms(999))
        s.onFrame(true, true, ms(1_009))
        assertEquals(10L, s.durationMs)
        assertEquals(10L, s.trackingMs)
    }
}
