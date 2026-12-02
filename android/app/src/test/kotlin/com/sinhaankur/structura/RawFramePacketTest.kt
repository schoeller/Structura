package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference

/**
 * Milestone 1 tests: immutable session-scoped packets + the owned buffer pool.
 *
 * The contract: an ACCEPTED packet's bytes can never be mutated by later
 * acquisition, no matter how long the worker lags — and the pool can never
 * hand one buffer to two packets (double-release is rejected, and the GL
 * thread's acquire fails to null when the pool is exhausted, BEFORE copying).
 */
class RawFramePacketTest {

    private val settings = CaptureSettings(modeLabel = "test")

    private fun buffer(pool: FrameBufferPool?, bytes: Int): PooledBuffer =
        if (pool == null) PooledBuffer.allocate(bytes)
        else requireNotNull(pool.acquire(bytes)) { "test packet requires $bytes pooled bytes" }

    /** Build a packet with OWNED buffers and a known payload. */
    private fun packet(
        depthFill: Byte = 0x11,
        pool: FrameBufferPool? = null,
        w: Int = 32, h: Int = 24,
    ): RawFramePacket {
        val depthBytes = w * 2 * h
        val depth = buffer(pool, depthBytes)
        for (i in 0 until depthBytes) depth.buffer.put((i * 7 + depthFill.toInt()).toByte())
        depth.buffer.flip()
        val confBytes = w * h
        val conf = buffer(pool, confBytes)
        for (i in 0 until confBytes) conf.buffer.put((200 - i).toByte())
        conf.buffer.flip()
        val yBytes = w * h
        val y = buffer(pool, yBytes)
        for (i in 0 until yBytes) y.buffer.put((i * 3).toByte())
        y.buffer.flip()
        val uvBytes = w * h / 2
        val u = buffer(pool, uvBytes)
        u.buffer.put(ByteArray(uvBytes) { 128.toByte() }); u.buffer.flip()
        val v = buffer(pool, uvBytes)
        v.buffer.put(ByteArray(uvBytes) { 60.toByte() }); v.buffer.flip()
        return RawFramePacket(
            packetId = 1,
            frameTimestampNanos = 100,
            depthTimestampNanos = 200,
            cameraTimestampNanos = 300,
            trackingState = TrackingStates.TRACKING,
            pose = FramePose(0f, 0f, 0f, 0f, 0f, 0f, 1f),
            depthIntrinsics = Intrinsics(100f, 100f, w / 2f, h / 2f, w, h),
            cpuIntrinsics = null,
            depth = depth,
            depthWidth = w,
            depthHeight = h,
            depthRowStride = w * 2,
            confidence = conf,
            confidenceRowStride = w,
            cameraYuv = CameraYuvPlanes(y, u, v, w, h, w, w, w, 1, 1, 1),
            depthToCameraPixels = FloatArray(w * h * 2) { it * 0.25f },
            settings = settings,
        )
    }

    // ── delayed-worker + content-hash immutability ──────────────────────────

    @Test
    fun acceptedFramesNeverMutateWhileADelayedWorkerReadsThem() {
        // Five buffers stay checked out by the accepted packet. Churn uses the
        // OTHER five slots in this SAME pool, releasing and reacquiring them.
        val pool = FrameBufferPool(maxBuffers = 10)
        val packet = packet(pool = pool)
        val initialHash = packet.contentHash()
        // standalone depth CRC, computed at submit time
        val depthCrcAtSubmit = run {
            var crc = 0L
            val view = packet.depth.buffer.duplicate().order(java.nio.ByteOrder.LITTLE_ENDIAN)
            view.position(0); view.limit(packet.depthUsedBytes)
            while (view.hasRemaining()) crc = crc32Byte(crc, view.get().toInt() and 0xFF)
            crc
        }

        // Hold the worker until AFTER the same-pool recycling churn below.
        val allowWorkerRead = CountDownLatch(1)
        val workerRead = AtomicLong(-1)
        val workerDone = CountDownLatch(1)
        Thread {
            allowWorkerRead.await(5, TimeUnit.SECONDS)
            var crc = 0L
            val view = packet.depth.buffer.duplicate().order(java.nio.ByteOrder.LITTLE_ENDIAN)
            view.position(0)
            view.limit(packet.depthUsedBytes)
            while (view.hasRemaining()) crc = crc32Byte(crc, view.get().toInt() and 0xFF)
            workerRead.set(crc)
            workerDone.countDown()
        }.start()

        val stop = AtomicBoolean(false)
        val churnedPackets = AtomicLong()
        val churnFailure = AtomicReference<Throwable>()
        val churn = Thread {
            var fill = 0
            try {
                while (!stop.get()) {
                    val p = packet(depthFill = fill.toByte(), pool = pool)
                    fill = (fill + 37) and 0xFF
                    check(p.releaseInto(pool)) { "churn packet must return every pooled buffer" }
                    churnedPackets.incrementAndGet()
                }
            } catch (t: Throwable) {
                churnFailure.set(t)
                stop.set(true)
            }
        }
        churn.start()

        // Continuously hash the accepted packet while pooled buffers recycle.
        var stable = true
        val deadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(300)
        while (System.nanoTime() < deadline) {
            if (packet.contentHash() != initialHash) stable = false
        }
        stop.set(true)
        churn.join()
        allowWorkerRead.countDown()
        assertTrue("worker finished", workerDone.await(5, TimeUnit.SECONDS))
        assertNull("same-pool churn failed", churnFailure.get())
        assertTrue("churn actually recycled packets", churnedPackets.get() > 0)
        assertEquals("accepted five + churn five; no non-pooled fallback", 10, pool.totalAllocated)
        assertEquals("only the accepted packet remains in flight", 5, pool.inFlight)
        assertTrue("content hash stayed stable under same-pool recycling", stable)
        assertEquals(
            "delayed worker read exactly the submitted bytes",
            depthCrcAtSubmit, workerRead.get(),
        )
        assertTrue(packet.releaseInto(pool))
        assertEquals(0, pool.inFlight)
    }

    @Test
    fun packetHashCoversEveryOwnedBuffer() {
        val p = packet()
        var previous = p.contentHash()
        // Mutating any buffer's CONTENT (before release, test-only) must change the hash.
        val owned = listOf(
            "depth" to p.depth,
            "confidence" to p.confidence!!,
            "Y" to p.cameraYuv!!.y,
            "U" to p.cameraYuv!!.u,
            "V" to p.cameraYuv!!.v,
        )
        for ((name, buffer) in owned) {
            buffer.buffer.put(0, (buffer.buffer.get(0) + 1).toByte())
            val next = p.contentHash()
            assertTrue("$name content must be covered by packetHash", next != previous)
            previous = next
        }
        // Index 1 is deliberately not one of contentHash()'s 0, 512, 1024… samples.
        val uv = p.depthToCameraPixels!!
        uv[1] += 1f
        assertTrue("every UV float, not only every 512th, must be hashed", p.contentHash() != previous)
    }

    // ── pool protocol ────────────────────────────────────────────────────────

    @Test
    fun poolExhaustionReturnsNullSoTheCallerDropsBeforeCopying() {
        val pool = FrameBufferPool(maxBuffers = 2)
        val a = pool.acquire(100)
        val b = pool.acquire(100)
        assertNotNull(a); assertNotNull(b)
        assertNull("third acquire must fail — drop happens BEFORE any copy", pool.acquire(100))
        assertEquals(2, pool.inFlight)
        // in-flight packets are untouched by the failed acquire
        assertEquals(2, pool.totalAllocated)
    }

    @Test
    fun releasedBuffersAreReusedAndDoubleReleaseIsRejected() {
        val pool = FrameBufferPool(maxBuffers = 2)
        val a = pool.acquire(100)!!
        assertTrue(pool.release(a))
        assertFalse("double release must be rejected", pool.release(a))
        assertEquals(0, pool.inFlight)
        val b = pool.acquire(64)!!
        assertTrue("recycled buffer reused (capacity fits)", b === a)
    }

    @Test
    fun releaseIntoReturnsEveryOwnedBufferExactlyOnce() {
        val pool = FrameBufferPool(maxBuffers = 5)
        val p = packet(pool = pool)
        assertEquals(5, pool.inFlight) // depth + confidence + Y + U + V
        assertTrue(p.releaseInto(pool))
        assertEquals(0, pool.inFlight)
        assertFalse("second releaseInto must not double-return", p.releaseInto(pool))
        assertEquals(0, pool.inFlight)
    }

    @Test
    fun smallerCapacityRequestPrefersSmallestFittingFreeBuffer() {
        val pool = FrameBufferPool(maxBuffers = 3)
        val big = pool.acquire(1000)!!
        val small = pool.acquire(10)!!
        pool.release(big)
        pool.release(small)
        // 20 fits only the big buffer (10 < 20)…
        val got = pool.acquire(20)!!
        assertTrue("only fitting buffer wins", got === big)
        // …and a small request picks the smallest fitting one.
        val got2 = pool.acquire(5)!!
        assertTrue("smallest fitting buffer wins", got2 === small)
    }

    @Test
    fun packetRecordsItsTimestampsAndTrackingState() {
        val p = packet()
        assertEquals(100, p.frameTimestampNanos)
        assertEquals(200, p.depthTimestampNanos)
        assertEquals(300, p.cameraTimestampNanos)
        assertEquals(TrackingStates.TRACKING, p.trackingState)
        assertEquals("TRACKING", TrackingStates.name(p.trackingState))
    }
}
