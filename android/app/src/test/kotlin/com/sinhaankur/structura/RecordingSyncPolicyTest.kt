package com.sinhaankur.structura

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.io.FileOutputStream
import java.io.OutputStream

/**
 * JVM tests for the recording DURABILITY policy: frames land in a buffered
 * stream and reach durable storage at most once every
 * [Recording.recordingSyncIntervalMs], plus ALWAYS at close — before the
 * atomic rename. The sync hook is injected, so the policy is counted exactly,
 * without flash hardware.
 */
class RecordingSyncPolicyTest {

    /** Counting sync hook + event log shared with the stream wrapper. */
    private class SyncProbe {
        val events = ArrayList<String>()
        val syncs get() = events.count { it == "sync" }

        fun hook() = RecordingSync { synchronized(events) { events.add("sync") } }

        /** Stream factory whose close() logs after the delegate's close. */
        fun streamFactory() = RecordingStreamFactory { target ->
            val delegate = FileOutputStream(target)
            object : OutputStream() {
                override fun write(b: Int) = delegate.write(b)
                override fun write(b: ByteArray, off: Int, len: Int) =
                    delegate.write(b, off, len)
                override fun flush() = delegate.flush()
                override fun close() {
                    synchronized(events) { events.add("stream-close") }
                    delegate.close()
                }
            }
        }
    }

    /** Minimal one-frame packet (depth only — I/O tests need no payload extras). */
    private fun packet(settings: CaptureSettings): RawFramePacket {
        val w = 16
        val h = 12
        val depth = ByteArray(w * h * 2) { (it * 7 + 3).toByte() }
        return RawFramePacket(
            packetId = 1, frameTimestampNanos = 1, depthTimestampNanos = 1,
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

    private fun newTempFile(name: String): File =
        File.createTempFile(name, ".str1")

    private fun cleanup(file: File) {
        File(file.parent, file.name + ".partial").delete()
        File(file.parent, file.name + ".meta.json").delete()
        file.delete()
    }

    @Test
    fun defaultSyncIntervalIs5000Ms() {
        assertEquals(5000L, Recording.recordingSyncIntervalMs)
    }

    @Test
    fun twentyFramesInsideTheInterval_syncExactlyOnce_atCloseOnly() {
        val file = newTempFile("structura-sync-close-only")
        val probe = SyncProbe()
        var nowMs = 0L
        try {
            val writer = RecordingWriter(
                file.absolutePath,
                streamFactory = probe.streamFactory(),
                syncHook = probe.hook(),
                clockMs = { nowMs },
            )
            writer.writeSettings(CaptureSettings())
            val p = packet(CaptureSettings())
            // 20 frames × 100 ms of fake clock = 2 s — far inside the 5 s
            // interval, and the real test runs in milliseconds.
            repeat(20) {
                writer.append(p)
                nowMs += 100
            }
            assertEquals("no durable sync may fire mid-recording before the interval",
                0, probe.syncs)
            writer.close()
            assertEquals("close() syncs exactly once", 1, probe.syncs)
            assertEquals("the sync happens BEFORE the stream closes and the rename",
                listOf("sync", "stream-close"), probe.events)
            assertTrue("the atomic rename produced the final file", file.isFile)
        } finally {
            cleanup(file)
        }
    }

    @Test
    fun periodicSyncsFireAtMostOncePerInterval() {
        val file = newTempFile("structura-sync-periodic")
        val probe = SyncProbe()
        var nowMs = 0L
        try {
            val writer = RecordingWriter(
                file.absolutePath,
                streamFactory = probe.streamFactory(),
                syncHook = probe.hook(),
                syncIntervalMs = 1000L,
                clockMs = { nowMs },
            )
            writer.writeSettings(CaptureSettings())
            val p = packet(CaptureSettings())
            // Append i happens at t = 600·i ms of fake clock: the elapsed time
            // since the last sync crosses the 1000 ms interval on every SECOND
            // frame (1200 ms elapsed), so 20 frames sync on appends
            // 2, 4, …, 20 — ten mid-recording syncs, never two within one
            // interval.
            repeat(20) {
                nowMs += 600
                writer.append(p)
            }
            assertEquals(10, probe.syncs)
            writer.close()
            assertEquals("plus the unconditional close sync", 11, probe.syncs)
            assertEquals("close sync still precedes the stream close",
                "stream-close", probe.events.last())
        } finally {
            cleanup(file)
        }
    }

    @Test
    fun str1BytesAreIdenticalRegardlessOfSyncPolicy() {
        val settings = CaptureSettings(modeLabel = "sync-policy", voxelSizeMeters = 0.02f)
        val p = packet(settings)

        fun write(
            name: String,
            syncHook: RecordingSync? = null,
            syncIntervalMs: Long = Recording.recordingSyncIntervalMs,
            clockMs: (() -> Long)? = null,
        ): ByteArray {
            val file = newTempFile(name)
            try {
                val writer = RecordingWriter(
                    file.absolutePath,
                    syncHook = syncHook,
                    syncIntervalMs = syncIntervalMs,
                    clockMs = clockMs ?: { 0L },
                )
                writer.writeSettings(settings)
                repeat(5) { writer.append(p) }
                writer.close()
                return file.readBytes()
            } finally {
                cleanup(file)
            }
        }

        // Quiet: default interval, static clock — the only sync is close's.
        val quiet = write("structura-sync-quiet")
        // Chatty: the clock jumps 10 s per read with a 5 s interval — a
        // durable sync on every append. The BYTES must not change.
        var fakeClock = 0L
        val chatty = write(
            "structura-sync-chatty",
            syncIntervalMs = 5000L,
            clockMs = { fakeClock += 10_000L; fakeClock },
        )
        assertArrayEquals("the sync policy never touches the STR1 bytes", quiet, chatty)

        // And the produced file is a complete, strictly readable recording.
        val reRead = File.createTempFile("structura-sync-reread", ".str1")
        try {
            reRead.writeBytes(quiet)
            RecordingReader.open(reRead.absolutePath).use { source ->
                repeat(5) { assertTrue(source.next() != null) }
                assertEquals(null, source.next())
                assertEquals(5, source.framesRead)
                assertTrue(!source.truncated)
            }
        } finally {
            cleanup(reRead)
        }
    }

    @Test
    fun bufferedStreamProducesReadableCompleteRecording() {
        val file = newTempFile("structura-sync-buffered")
        try {
            val settings = CaptureSettings(modeLabel = "buffered")
            val p = packet(settings)
            RecordingWriter(file.absolutePath).use { writer ->
                writer.writeSettings(settings)
                repeat(3) { writer.append(p) }
                assertEquals(3, writer.frameCount())
            }
            RecordingReader.open(file.absolutePath).use { source ->
                repeat(3) { assertTrue(source.next() != null) }
                assertEquals(null, source.next())
                assertEquals(3, source.framesRead)
                assertTrue(!source.truncated)
            }
        } finally {
            cleanup(file)
        }
    }
}
