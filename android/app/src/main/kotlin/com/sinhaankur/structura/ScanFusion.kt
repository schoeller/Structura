package com.sinhaankur.structura

import android.os.Handler
import android.os.HandlerThread
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicInteger

/**
 * ScanFusion — the Android capture-side wrapper around the pure fusion core
 * ([TsdfGrid] + [SurfaceExtractor]).
 *
 * Responsibilities (ALL geometry lives in FusionCore/SurfaceExtractor, where it
 * is JVM-testable):
 *  - one dedicated worker thread; ARCore-independent [RawFramePacket]s are
 *    submitted from the GL thread and fused FIFO;
 *  - drop policy: when the worker is behind, packets are DROPPED (counted),
 *    never queued unbounded — and thanks to packet immutability a dropped or
 *    delayed frame can never corrupt an accepted one;
 *  - opt-in [RecordingWriter] hookup: every accepted packet is appended BEFORE
 *    integration, so a replay sees exactly what was fused;
 *  - Surface-Nets extraction + surface-only cloud packing at finish;
 *  - per-stage timings + counters for the diagnostics events.
 */
class ScanFusion(
    @Volatile var settings: CaptureSettings = CaptureSettings(),
    /** Shared across sessions; the GL thread acquires, the worker releases. */
    val pool: FrameBufferPool = FrameBufferPool(DEFAULT_POOL_BUFFERS),
    /** Worker-queue seam — production uses the dedicated HandlerThread. */
    private val queue: WorkerQueue = HandlerThreadQueue(),
) {

    interface ProgressListener {
        /** Called on the MAIN thread, throttled. Coverage is 0..1 against a budget.
         *  frameMsAvg/Max are per-frame fusion times (ms). */
        fun onProgress(coverage: Double, vertexCount: Int, frameMsAvg: Float, frameMsMax: Float)
    }

    /** Extraction result callback with typed failure reporting. */
    interface ExtractCallback {
        fun onReady(result: FusionResult, recordingPath: String?)
        fun onFailed(code: String, message: String)
    }

    /**
     * FIFO worker queue behind ALL grid-mutating work (integrate, record,
     * extract, reset). Production backs it with the dedicated HandlerThread;
     * JVM tests inject an inline queue so the whole session lifecycle
     * (configure → submit → checkpoint → finish) stays testable without
     * android.os.
     */
    interface WorkerQueue {
        /** Post FIFO work; false when the queue no longer accepts work. */
        fun post(r: Runnable): Boolean

        /** Release the backing thread (production only; a test queue is a no-op). */
        fun quit() {}
    }

    private class HandlerThreadQueue : WorkerQueue {
        private val thread = HandlerThread("structura-fusion").apply { start() }
        private val handler = Handler(thread.looper)
        override fun post(r: Runnable): Boolean = handler.post(r)
        override fun quit() { thread.quitSafely() }
    }

    @Volatile private var listener: ProgressListener? = null
    @Volatile private var snapshotListener: ((FloatArray, Int) -> Unit)? = null

    /**
     * LIVE VECTORIZE callback (flag ON only): invoked on the fusion worker at
     * the snapshot cadence with the decimated XYZ bytes and the latest planes.
     * The plugin hops to the main thread and sends one progress event.
     */
    interface LiveSnapshotListener {
        fun onLiveSnapshot(
            liveSeq: Int,
            points: ByteArray,
            pointCount: Int,
            planes: List<Map<String, Double>>,
        )
    }

    @Volatile private var liveListener: LiveSnapshotListener? = null

    fun setLiveSnapshotListener(l: LiveSnapshotListener?) {
        liveListener = l
    }

    private val pending = AtomicInteger(0)

    /**
     * Session counters live HERE (not inside the worker-swapped grids) so the
     * GL thread's acquire-time increments always land in the live session's
     * counters. Reset by [configure].
     */
    private val sessionCounters = FusionCounters()
    val counters: FusionCounters get() = sessionCounters

    /**
     * Real capture-session quality timings (duration/tracking/depth, lost
     * transitions — see [SessionStats]). The GL renderer samples once per
     * rendered frame; [configure]/[reset] — and the renderer's own session
     * reopen via [resetSessionStats] — zero the SAME shared instance instead
     * of swapping it: the GL thread's [SessionStats.onPause]/[onResume]/
     * [SessionStats.onFrame] and the worker's diagnostics reads all
     * synchronize on one lock, so a reset can never land on a stale instance
     * a concurrent GL call still holds. Serialized by the finish diagnostics
     * as the top-level `"sessionStats"` object of the diagnostics JSON.
     */
    @Volatile var sessionStats: SessionStats = SessionStats()
        private set

    /** Zero the session stats in place (also called when the renderer reopens
     *  the AR session for a new scan) — never a reference swap: every thread
     *  always operates on the same lock-protected instance. */
    fun resetSessionStats() { sessionStats.reset() }

    /** Worker-confined grid — recreated by [configure]. */
    private var grid: TsdfGrid = TsdfGrid(settings, sessionCounters)

    // Recording state: MUTATED on the worker (configure/beginRecording/
    // endRecording/abort bodies run there) but READ cross-thread
    // (`recordingStats()`/`currentRecordingPath()` from the platform thread,
    // the abort-request flags from the caller). All four are @Volatile so
    // every read sees the worker's latest publish; the writer object itself
    // is replaced wholesale, never mutated in place.
    @Volatile private var recording: RecordingWriter? = null
    @Volatile private var recordingPath: String? = null
    @Volatile private var lastRecordingStats: RecordingStats? = null
    @Volatile private var recordingFailed = false
    @Volatile private var recordingRequested = false

    /**
     * JVM-test seam for the start-supersede contract: whether a recording was
     * requested for the live session — true from [beginRecording] until a
     * teardown (configure/reset/abort) runs. A start that supersedes a
     * previous capture must leave this true for the NEW recording once the
     * worker queue drains.
     */
    internal val isRecordingRequested: Boolean get() = recordingRequested

    private val coverageBudget = 250_000
    private var framesSinceProgress = 0
    private var framesSinceSnapshot = 0

    // ── LIVE VECTORIZE (Phase 2, flag-gated) ─────────────────────────────────

    /**
     * LIVE VECTORIZE master switch, set by the plugin's `start` from the
     * `liveVectorize` argument (default false). When false NOTHING in the
     * snapshot/progress paths changes — the worker never builds live events
     * and no live keys are ever sent. Read on the worker, written on the
     * platform thread — volatile.
     */
    @Volatile var liveVectorize: Boolean = false

    /**
     * Planes snapshot provider: returns the GL thread's latest published list
     * of tracked ARCore planes ([LivePlane], immutable, replaced wholesale —
     * see [StructuraCapturePlugin.publishLiveScene]). The worker reads it
     * through this seam so [ScanFusion] stays ARCore-free; ARCore is NEVER
     * touched from the worker thread.
     */
    @Volatile var livePlanesProvider: () -> List<LivePlane> = { emptyList() }

    /**
     * Monotonic live-event sequence number, reset to 0 by [configure] and
     * [reset]. Worker-confined: every read and write happens inside the
     * worker FIFO (configure/reset bodies and [maybeEmitLiveSnapshot]), so
     * no volatile is needed. Dart uses it to skip stale live events.
     */
    private var liveSeq = 0

    // ── per-stage timings (worker-written, volatile-read) ───────────────────
    @Volatile var lastExtractMs = 0f
        private set
    @Volatile var lastPackMs = 0f
        private set
    @Volatile var avgIntegrateMs = 0f
        private set
    @Volatile var maxIntegrateMs = 0f
        private set

    /** Counters for the diagnostics events (atomics — readable from any thread). */
    fun setProgressListener(l: ProgressListener?) {
        listener = l
    }

    fun setSnapshotListener(l: ((FloatArray, Int) -> Unit)?) {
        snapshotListener = l
    }

    // ── session lifecycle ────────────────────────────────────────────────────

    /**
     * (Re)configure for a new session with the values the user explicitly
     * chose (Room/Object preset + explicit overrides). Clears the grid and the
     * counters; the native caller is expected to have LOGGED the applied values.
     */
    fun configure(settings: CaptureSettings) {
        this.settings = settings
        queue.post {
            // Configuring a new session abandons any old writer; never append
            // new-session packets to the previous session's recording.
            recording?.abort()
            recording = null
            recordingPath = null
            // ONE coherent new-session operation: new grid, new integration
            // stats, cleared extraction/packing timings, cleared counters —
            // and a new generation so stale queued work is dropped untouched.
            generation++
            sessionCounters.reset()
            resetSessionStats()
            grid = TsdfGrid(settings, sessionCounters)
            lastRecordingStats = null
            recordingFailed = false
            recordingRequested = false
            framesSinceProgress = 0
            framesSinceSnapshot = 0
            liveSeq = 0
            avgIntegrateMs = 0f
            maxIntegrateMs = 0f
            lastExtractMs = 0f
            lastPackMs = 0f
            lastVoxelFill = 0.0
            lastVoxelCapReached = false
            walkPath.clear()
            lastWalkPathXZ = DoubleArray(0)
            lastGridExtentMeters = DoubleArray(0)
            // The grid is empty again: publish an EMPTY snapshot to the
            // surface-preview listener, so the renderer drops the previous
            // scan's drawn points — a new `start` can keep the same ARCore
            // session (no renderer open/close to clear them). The LIVE
            // VECTORIZE listener is deliberately NOT told: an empty snapshot
            // is not a live event and must not touch `liveSeq`.
            snapshotListener?.let { it(FloatArray(0), 0) }
        }
    }

    /** Opt-in deterministic frame recording for this session. */
    fun beginRecording(path: String) {
        recordingRequested = true
        queue.post {
            recordingRequested = true
            try {
                endRecordingLocked()
                recordingFailed = false
                val w = RecordingWriter(path)
                try { w.writeSettings(settings) } catch (t: Throwable) {
                    w.abort()
                    throw t
                }
                recording = w
                recordingPath = path
                FusionLog.i(TAG, "recording to $path (mode=${settings.modeLabel})")
            } catch (t: Throwable) {
                recordingFailed = true
                FusionLog.e(TAG, "recording unavailable at $path: ${t.message}")
                recording = null
                recordingPath = null
            }
        }
    }

    fun currentRecordingPath(): String? = recordingPath

    private fun endRecordingLocked(): String? {
        val writer = recording
        val requested = recordingPath
        recording = null
        recordingPath = null
        if (writer == null) {
            lastRecordingStats = null
            return null
        }
        return try {
            writer.close()
            val healthy = writer.stats.complete && !recordingFailed &&
                requested != null && java.io.File(requested).isFile
            lastRecordingStats = writer.stats
            if (healthy) requested else null
        } catch (t: Throwable) {
            recordingFailed = true
            lastRecordingStats = writer.stats
            FusionLog.e(TAG, "recording close failed: ${t.message}")
            null
        }
    }

    fun endRecording(onClosed: ((String?) -> Unit)? = null) {
        // A refused post (worker stopped) must still answer: null = no healthy
        // recording — the same honest answer an unhealthy close gives.
        if (!queue.post { onClosed?.invoke(endRecordingLocked()) }) {
            onClosed?.invoke(null)
        }
    }

    /**
     * Close the recording AFTER all queued integration, THEN extract on the same
     * worker. Only a healthy recording is linked to a successful capture.
     * A refused post (worker stopped after [shutdown]) answers the callback
     * IMMEDIATELY with the typed [WORKER_STOPPED] failure instead of never
     * running it — the caller would otherwise wait out the finish watchdog.
     */
    fun finalizeCapture(cb: ExtractCallback) {
        val ran = queue.post {
            val healthyRecording = endRecordingLocked()
            if (recordingFailed || recordingRequested && healthyRecording == null) {
                cb.onFailed("recording-failed",
                    "Frame recording failed; the capture was not linked to incomplete evidence.")
                return@post
            }
            finalizeNow(cb, healthyRecording)
        }
        if (!ran) cb.onFailed(WORKER_STOPPED,
            "The fusion worker stopped before the finish could run — the capture engine was shut down.")
    }

    private fun finalizeNow(cb: ExtractCallback, recordingPath: String? = null) {
        val t0 = System.nanoTime()
        try {
            if (grid.voxels.isEmpty()) {
                cb.onFailed("no-frames", "No depth frames were integrated — nothing to extract.")
                return
            }
            val result = SurfaceExtractor.extractAll(grid)
            lastExtractMs = (System.nanoTime() - t0) / 1e6f
            if (result.mesh.triangleCount == 0) {
                cb.onFailed("extract-empty",
                    "Surface Nets produced no triangles from ${grid.voxels.size} voxels " +
                        "(${result.mesh.skippedCells} cells had unobserved corners).")
                return
            }
            cb.onReady(result, recordingPath)
        } catch (t: Throwable) {
            lastExtractMs = (System.nanoTime() - t0) / 1e6f
            FusionLog.e(TAG, "finalization failed: ${t.javaClass.simpleName}: ${t.message}")
            cb.onFailed("extract-failed", "${t.javaClass.simpleName}: ${t.message}")
        }
    }

    /**
     * CHECKPOINT — the "Continue scanning" finalization: extract and deliver
     * exactly like [finalizeCapture], but NOTHING is torn down. The voxel
     * grid, the recording, the counters and the generation all stay exactly
     * as they are, so frames submitted after the checkpoint keep integrating
     * into the SAME scan, and the eventual finish ([finalizeCapture]) or
     * cancel still closes everything exactly once. Runs on the worker FIFO
     * after any queued frames (the extraction itself only READS the grid).
     *
     * The recording is deliberately NOT closed here — it stays an open
     * `.partial` — so the checkpoint result carries no recordingPath: only
     * the closing finish can produce the healthy, strictly-replayable file.
     * Failures use the same typed codes as finish ("no-frames" /
     * "extract-empty" / "extract-failed") and leave the session alive: more
     * frames fix an empty grid.
     */
    fun checkpoint(cb: ExtractCallback) {
        // A refused post (worker stopped) fails typed and immediately — the
        // same contract as [finalizeCapture].
        if (!queue.post { finalizeNow(cb, recordingPath = null) }) {
            cb.onFailed(WORKER_STOPPED,
                "The fusion worker stopped before the checkpoint could run — the capture engine was shut down.")
        }
    }

    /**
     * Explicit recording ABORT (cancel/teardown): the `.partial` stays as
     * flagged salvage evidence — it is never renamed into a file that would
     * pass a strict (exact-oracle) replay read.
     */
    fun abortRecording() {
        recordingRequested = false
        recordingFailed = false
        queue.post {
            recording?.abort()
            recording = null
            recordingPath = null
            recordingRequested = false
            recordingFailed = false
        }
    }

    // ── session generations ──────────────────────────────────────────────────

    /**
     * Incremented by [configure] — every packet is stamped with the generation
     * it was submitted under, and the worker drops stale-generation packets so
     * a late frame from an ABANDONED scan can never leak into a new one.
     */
    @Volatile var generation: Int = 0
        private set

    // ── submission (GL thread) ───────────────────────────────────────────────

    /**
     * Hand one accepted packet to the worker. When the queue is full the packet
     * is dropped here — its buffers go straight back to the pool, nothing is
     * copied or mutated. Returns false when dropped. Also returns false (and
     * releases) when the worker thread has stopped and the post fails — a
     * failed post must never leak an in-flight packet or a queue slot.
     */
    fun submit(packet: RawFramePacket): Boolean {
        if (pending.get() >= MAX_PENDING) {
            counters.droppedQueueFull.incrementAndGet()
            packet.releaseInto(pool)
            return false
        }
        packet.generation = generation
        pending.incrementAndGet()
        packet.enqueuedAtNanos = System.nanoTime()
        val posted = queue.post { process(packet) }
        if (!posted) {
            // Worker thread quit (engine teardown racing a submission):
            // release the buffers and restore the queue counter.
            pending.decrementAndGet()
            packet.releaseInto(pool)
            counters.droppedQueueFull.incrementAndGet()
            return false
        }
        counters.submitted.incrementAndGet()
        return true
    }

    // ── worker ───────────────────────────────────────────────────────────────

    private fun process(packet: RawFramePacket) {
        if (packet.generation != generation) {
            // Stale work from an abandoned scan generation: discard untouched.
            counters.droppedQueueFull.incrementAndGet()
            packet.releaseInto(pool)
            pending.decrementAndGet()
            return
        }
        val latencyMs = (System.nanoTime() - packet.enqueuedAtNanos) / 1e6f
        counters.emaMs(counters.queueLatencyAvgMs, latencyMs)
        counters.queueLatencyMaxMs.accumulateAndGet(
            (latencyMs * 100).toLong(),
        ) { a, b -> maxOf(a, b) }
        try {
            // Recording FIRST, so a replay reproduces exactly what was fused.
            // Its cost is timed separately: it runs on the same worker as the
            // integration, so a slow disk is a direct cause of dropped frames.
            // After a failed append the writer refuses every later frame
            // (nothing is written behind a tear): the flag spares the rest
            // of the session one refused append — and one error line — per
            // frame.
            recording?.let {
                if (recordingFailed) return@let
                val recStart = System.nanoTime()
                try {
                    it.append(packet)
                } catch (t: Throwable) {
                    recordingFailed = true
                    FusionLog.e(TAG, "recording append failed: ${t.message}")
                } finally {
                    counters.emaMs(counters.recordMsAvg, (System.nanoTime() - recStart) / 1e6f)
                }
            }
            grid.integrate(packet)
            lastForwardXZ = SpatialCoverageMath.cameraForward(packet.pose)
            noteCameraPosition(packet.pose)
            val ms = grid.lastIntegrateMs
            avgIntegrateMs = if (avgIntegrateMs == 0f) ms else avgIntegrateMs + 0.2f * (ms - avgIntegrateMs)
            if (ms > maxIntegrateMs) maxIntegrateMs = ms
        } catch (t: Throwable) {
            // The worker must never kill the app: a bad frame is dropped, logged,
            // counted, and scanning continues.
            counters.failedFrames.incrementAndGet()
            FusionLog.e(TAG, "frame integration failed: ${t.javaClass.simpleName}: ${t.message}")
        } finally {
            packet.releaseInto(pool)
            pending.decrementAndGet()
        }
        maybeEmitProgress()
        maybeEmitSnapshot()
    }

    // ── spatial coverage (worker-written, main-thread-read) ──────────────────

    /**
     * Latest spatial coverage + camera yaw, recomputed every 36 integrated
     * frames by [maybeEmitProgress] (see [SpatialCoverageMath]). Both are
     * replaced WHOLESALE — never mutated in place — so a volatile read always
     * sees one coherent snapshot.
     */
    @Volatile var lastSpatialCoverage: SpatialCoverage = SpatialCoverage(FloatArray(8), 0f, 0f)
        private set
    @Volatile var lastCameraYawDeg: Double = 0.0
        private set

    /**
     * Hard-voxel-cap visibility, published by the worker in
     * [maybeEmitProgress]: [lastVoxelFill] is voxels / hardVoxelCap in 0..1
     * (capped at 1.0) and [lastVoxelCapReached] mirrors the grid's
     * cap-refusal state. Purely diagnostic — the grid's behaviour at the cap
     * is unchanged. The plugin's progress event surfaces both so a full grid
     * is VISIBLE instead of silently refusing new voxels.
     */
    @Volatile var lastVoxelFill: Double = 0.0
        private set
    @Volatile var lastVoxelCapReached: Boolean = false
        private set

    /**
     * Walked path for the scan screen's mini-map, published by the worker in
     * [maybeEmitProgress] via [WalkPath]: flat [x0, z0, x1, z1, …] world
     * metres. A point is kept when the camera moved more than
     * [WalkPath.stepMeters] from the last kept one; the world frame's origin
     * is the session start (ARCore's world origin), Y is up, so XZ is the
     * top-down plane. Replaced wholesale, so a volatile read always sees one
     * coherent snapshot. Empty until the first integrated frame.
     */
    @Volatile var lastWalkPathXZ: DoubleArray = DoubleArray(0)
        private set

    /**
     * Fused-grid bounds for the mini-map's scanned-area rectangle, published
     * by the worker in [maybeEmitProgress] from [TsdfGrid.extentMeters]:
     * flat [minX, minY, minZ, maxX, maxY, maxZ] world metres (the map draws
     * the XZ pair). Empty while the grid holds no voxels.
     */
    @Volatile var lastGridExtentMeters: DoubleArray = DoubleArray(0)
        private set

    /** Worker-confined path accumulator behind [lastWalkPathXZ]. */
    private val walkPath = WalkPath()

    /** Worker-only: maybe append the camera's ground position to the path. */
    private fun noteCameraPosition(pose: FramePose) {
        walkPath.note(pose.tx, pose.tz)
    }


    /** World-space forward of the most recently integrated packet's camera,
     *  captured in [process] right after integration (the packet's buffers are
     *  released before [maybeEmitProgress] runs, so the pose must be copied
     *  out there). Replaced wholesale. */
    @Volatile private var lastForwardXZ = floatArrayOf(0f, 0f, -1f)

    private fun maybeEmitProgress() {
        // The spatial-coverage pass is an O(voxels) sweep of the grid's voxel
        // map on this worker thread (HashMap iteration has no random access,
        // so capping visited entries with early exit would bias the sample
        // toward the map's head — the honest bound is FREQUENCY, not a
        // visited-entry cap). At the hard voxel cap one pass can take tens of
        // ms, so the cadence is deliberately slow: every 36th integrated
        // frame (~1.2 s at 30 fps of INTEGRATED frames) keeps the worst-case
        // worker cost under ~1 ms/frame amortized while the compass stays
        // live for a human steering the scan.
        if (++framesSinceProgress < 36) return
        framesSinceProgress = 0
        val n = grid.voxels.size
        // Voxel-cap fill level: published from the worker even when no
        // progress listener is attached (the plugin reads these volatiles on
        // the main thread whenever it does emit).
        lastVoxelFill = voxelFillRatio(n, grid.settings.hardVoxelCap)
        lastVoxelCapReached = grid.capReached
        // Mini-map data: the walked path snapshot (copied — the accumulator
        // keeps mutating) and the grid's world-metre bounds.
        lastWalkPathXZ = walkPath.snapshot()
        lastGridExtentMeters = grid.extentMeters() ?: DoubleArray(0)
        val l = listener ?: return
        // Spatial coverage is computed HERE on the worker (the grid is
        // thread-confined) from a cheap band sample — never Surface-Nets — and
        // published through the volatile fields the plugin's progress event
        // reads on the main thread.
        val coverage = SpatialCoverageMath.compute(
            SpatialCoverageMath.sampleBandSurfacePoints(grid, SpatialCoverageMath.MAX_SURFACE_SAMPLES))
        val fwd = lastForwardXZ
        lastSpatialCoverage = coverage
        lastCameraYawDeg = SpatialCoverageMath.cameraYawDeg(fwd[0], fwd[2])
        Handler(android.os.Looper.getMainLooper()).post {
            l.onProgress(
                (n.toDouble() / coverageBudget).coerceAtMost(1.0), n,
                avgIntegrateMs, maxIntegrateMs)
        }
    }

    private fun maybeEmitSnapshot() {
        if (++framesSinceSnapshot < settings.liveSnapshotFrames) return
        framesSinceSnapshot = 0
        val l = snapshotListener
        val live = liveVectorize && liveListener != null
        if (l == null && !live) return
        if (grid.voxels.isEmpty) return
        val (data, count) = SurfaceExtractor.snapshotSurface(grid, SNAPSHOT_SURFACE_BUDGET)
        if (count > 0) {
            if (l != null) {
                val payload = if (data.size == count * 6) data else data.copyOf(count * 6)
                l(payload, count)
            }
            if (live) maybeEmitLiveSnapshot(data, count)
        }
    }

    /**
     * LIVE VECTORIZE (flag ON only): ONE live progress event per snapshot,
     * built from the SAME decimated snapshot that feeds the inset — no second
     * snapshot pass. The points are re-decimated to [LiveVectorizeCodec.livePointBudget]
     * float32-LE XYZ triples; the planes are the GL thread's latest published
     * snapshot (never an ARCore call — those stay on the GL thread), at most
     * [LiveVectorizeCodec.maxLivePlanes] in a stable order.
     *
     * Drop policy — SEQUENCE NUMBERS, not acks: the event carries a
     * monotonically increasing `liveSeq` (reset on configure/reset) and
     * delivery is fire-and-forget; Dart skips stale sequence numbers. An
     * ack-round-trip (`liveEventInFlight` cleared by `ackLiveSnapshot`) was
     * rejected deliberately: it adds a platform-thread → worker write per
     * event and one delayed Dart ack would silently suppress every later
     * live update for the rest of the scan. Sequence numbers can never wedge.
     * Runs on the worker thread.
     */
    private fun maybeEmitLiveSnapshot(data: FloatArray, count: Int) {
        val l = liveListener ?: return
        if (data.size < count * 6) return // defensive: never encode a torn snapshot
        val points = LiveVectorizeCodec.decimateToXyzBytes(
            data, count, LiveVectorizeCodec.livePointBudget)
        val planes = LiveVectorizeCodec.sortAndCap(
            livePlanesProvider(), LiveVectorizeCodec.maxLivePlanes)
        liveSeq++
        l.onLiveSnapshot(
            liveSeq, points, LiveVectorizeCodec.keptFor(count, LiveVectorizeCodec.livePointBudget),
            LiveVectorizeCodec.planeMaps(planes))
    }

    // ── finish-path finalization ─────────────────────────────────────────────

    /**
     * Raw TSDF field as parallel (keys, sdf, weight) arrays; [onField] runs ON
     * THE WORKER THREAD, FIFO after any queued frames. Diagnostics/self-test
     * only — not part of the capture path.
     */
    fun sdfFieldSnapshot(onField: (LongArray, FloatArray, FloatArray) -> Unit) {
        queue.post {
            try {
                val voxels = grid.voxels
                val n = voxels.size
                val keys = LongArray(n)
                val sdfs = FloatArray(n)
                val weights = FloatArray(n)
                var i = 0
                for ((key, v) in voxels) {
                    keys[i] = key
                    sdfs[i] = v.sdf
                    weights[i] = v.weight
                    i++
                }
                onField(keys, sdfs, weights)
            } catch (t: Throwable) {
                FusionLog.e(TAG, "sdf snapshot failed: ${t.javaClass.simpleName}: ${t.message}")
            }
        }
    }

    /**
     * Consistent diagnostics snapshot, computed ON THE WORKER THREAD:
     * counters, depth statistics, voxel bounds/cap state, timings. The
     * callback contract is ONE answer, always: a refused post (worker
     * stopped) answers immediately with a typed error-marker JSON, so the
     * finish path that composes this string can still complete its reply
     * instead of hanging on the watchdog.
     */
    fun diagnostics(onReady: (String) -> Unit) {
        if (!queue.post { onReady(diagnosticsJsonLocked()) }) {
            onReady("{\"error\":\"$WORKER_STOPPED\"}")
        }
    }

    private fun diagnosticsJsonLocked(): String {
        val c = counters.snapshot()
        val d = grid.depthStats
        val b = grid.boundsIndices()
        val boundsJson = if (b == null) "null" else
            "[${b[0]},${b[1]},${b[2]},${b[3]},${b[4]},${b[5]}]"
        val countersJson = c.entries.joinToString(",") { "\"${it.key}\":${it.value}" }
        return "{\"settings\":${settings.toJson()}," +
            "\"counters\":{$countersJson}," +
            "\"depthStats\":${d.toJson()}," +
            "\"integrationStats\":${grid.integrationStats.toJson()}," +
            "\"voxels\":${grid.voxels.size}," +
            "\"voxelCapReached\":${grid.capReached}," +
            "\"voxelBounds\":$boundsJson," +
            "\"integrateMsLast\":${grid.lastIntegrateMs}," +
            "\"extractMsLast\":$lastExtractMs," +
            "\"packMsLast\":$lastPackMs," +
            "\"poolBuffers\":${pool.totalAllocated}," +
            "\"poolInFlight\":${pool.inFlight}," +
            "\"recordingFailed\":$recordingFailed," +
            "\"recordingRequested\":$recordingRequested," +
            "\"sessionStats\":${sessionStats.toJson()}," +
            "\"recording\":${(recording?.stats ?: lastRecordingStats)?.toJson() ?: "null"}}"
    }

    fun reset() {
        queue.post {
            generation++
            endRecordingLocked()
            recordingPath = null
            recordingRequested = false
            recordingFailed = false
            sessionCounters.reset()
            resetSessionStats()
            grid = TsdfGrid(settings, sessionCounters)
            framesSinceProgress = 0
            framesSinceSnapshot = 0
            liveSeq = 0
            avgIntegrateMs = 0f
            maxIntegrateMs = 0f
            lastExtractMs = 0f
            lastPackMs = 0f
            lastVoxelFill = 0.0
            lastVoxelCapReached = false
            walkPath.clear()
            lastWalkPathXZ = DoubleArray(0)
            lastGridExtentMeters = DoubleArray(0)
        }
    }

    /** Health/throughput of the opt-in recording (null when not recording). */
    fun recordingStats(): RecordingStats? = recording?.stats

    fun shutdown() {
        stopped = true
        queue.post { endRecordingLocked() }
        queue.quit()
    }

    @Volatile private var stopped = false

    companion object {
        private const val TAG = "ScanFusion"

        /**
         * Typed failure code for callback-bearing worker posts that the queue
         * REFUSES (after [shutdown] quit the thread): the callback runs
         * immediately instead of never — the Dart side fails fast instead of
         * waiting out the 60 s finish watchdog.
         */
        const val WORKER_STOPPED = "worker-stopped"

        /**
         * LIVE VECTORIZE snapshot cadence — the pre-existing inset snapshot
         * rate (every 30th INTEGRATED frame, ≈1 s at 30 fused fps), named by
         * the Phase 2 channel contract. The single source of truth is
         * [CaptureSettings.DEFAULT_LIVE_SNAPSHOT_FRAMES]; the per-session
         * cadence actually applied is `settings.liveSnapshotFrames`, which is
         * also what the STR1 recording stores for the replay (Phase 3).
         */
        const val liveSnapshotFrames = CaptureSettings.DEFAULT_LIVE_SNAPSHOT_FRAMES

        /**
         * Surface-sample budget of the shared preview snapshot (points) — the
         * decimation input [LiveVectorizeCodec] then thins to the live point
         * budget. Shared with [FusionReplay] so a replay builds snapshot
         * bytes IDENTICAL to the live inset/live-event path.
         */
        const val SNAPSHOT_SURFACE_BUDGET = 300_000

        /** Worker backlog limit — accepted frames beyond this are DROPPED (and
         *  counted), matching the real-time-first contract of the capture UI. */
        const val MAX_PENDING = 2

        /** Depth (2 B/px) + confidence (1 B/px) + YUV (≈1.5 B/px at 1080p) for a
         *  few frames in flight. The GL thread DROPS when this is exhausted. */
        const val DEFAULT_POOL_BUFFERS = 12

        /**
         * Voxel-cap fill ratio for the progress event: voxels / hardVoxelCap
         * clamped into 0..1. A non-positive cap maps to 0 (nothing can fill).
         * JVM-tested — [maybeEmitProgress] cannot run without android.os.
         */
        internal fun voxelFillRatio(voxelCount: Int, hardVoxelCap: Int): Double =
            if (hardVoxelCap <= 0) 0.0
            else (voxelCount.toDouble() / hardVoxelCap).coerceIn(0.0, 1.0)
    }
}

/**
 * The walked-path accumulator behind [ScanFusion.lastWalkPathXZ] — the
 * scan screen's mini-map input. Confined to the fusion worker: [note] runs
 * per integrated frame, [snapshot] copies for publication.
 *
 * Cadence: a point is kept only when the camera's ground position moved more
 * than [stepMeters] (5 cm, the Scan3D convention) from the last KEPT point —
 * standing still or micro-jittering adds nothing. Memory bound: at
 * [maxPoints] kept points the path is decimated wholesale (every other point
 * dropped, the newest always kept, so the line stays connected to the
 * camera) — a long scan's map only gets coarser, never unbounded.
 */
internal class WalkPath(
    val stepMeters: Double = 0.05,
    val maxPoints: Int = 1200,
) {
    private val pts = ArrayList<Double>(256)
    private var lastX = Double.NaN
    private var lastZ = Double.NaN

    /** Maybe keep the camera ground position ([x], [z], world metres). */
    fun note(x: Float, z: Float) {
        val xd = x.toDouble()
        val zd = z.toDouble()
        if (!lastX.isNaN()) {
            val dx = xd - lastX
            val dz = zd - lastZ
            if (dx * dx + dz * dz <= stepMeters * stepMeters) return
        }
        pts.add(xd)
        pts.add(zd)
        lastX = xd
        lastZ = zd
        if (pts.size >= maxPoints * 2) decimate()
    }

    /** Every other point dropped, the newest always kept. */
    private fun decimate() {
        val kept = ArrayList<Double>(pts.size / 2 + 2)
        var i = 0
        val last = pts.size - 2
        while (i < last) {
            kept.add(pts[i])
            kept.add(pts[i + 1])
            i += 4
        }
        kept.add(pts[last])
        kept.add(pts[last + 1])
        pts.clear()
        pts.addAll(kept)
    }

    fun clear() {
        pts.clear()
        lastX = Double.NaN
        lastZ = Double.NaN
    }

    /** Coherent copy for the volatile publication. */
    fun snapshot(): DoubleArray = pts.toDoubleArray()

    val pointCount: Int get() = pts.size / 2
}
