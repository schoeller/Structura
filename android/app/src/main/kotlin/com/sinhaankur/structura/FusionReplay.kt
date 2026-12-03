package com.sinhaankur.structura

/**
 * ReplayOverrides — ablation settings applied at replay time WITHOUT touching
 * the recording. Applied to BOTH the grid and every packet's effective
 * settings (integration reads the effective settings, never the packet's
 * own field, which stays immutable provenance).
 */
class ReplayOverrides(
    val integrationMode: IntegrationMode? = null,
    val voxelSizeMeters: Float? = null,
    val minDepthMeters: Float? = null,
    val maxDepthMeters: Float? = null,
    val maxWeight: Float? = null,
    val minConfidence: Int? = null,
    val incidenceEnabled: Boolean? = null,
    val minIncidenceCos: Float? = null,
    val edgePolicy: DepthEdgePolicy? = null,
    val edgeWeight: Float? = null,
    val depthStepPixels: Int? = null,
    val edgeThresholdRelative: Float? = null,
    val edgeThresholdMinMeters: Float? = null,
    val missingConfidenceWeight: Float? = null,
    val rejectStalePoseDepthPairs: Boolean? = null,
) {
    val any: Boolean
        get() = integrationMode != null || voxelSizeMeters != null ||
            minDepthMeters != null || maxDepthMeters != null || maxWeight != null ||
            minConfidence != null || incidenceEnabled != null || minIncidenceCos != null ||
            edgePolicy != null || edgeWeight != null || depthStepPixels != null ||
            edgeThresholdRelative != null || edgeThresholdMinMeters != null ||
            missingConfidenceWeight != null || rejectStalePoseDepthPairs != null

    /** The recording's settings with every explicitly-set override applied. */
    fun applyTo(s: CaptureSettings): CaptureSettings = CaptureSettings(
        modeLabel = s.modeLabel,
        voxelSizeMeters = voxelSizeMeters ?: s.voxelSizeMeters,
        minDepthMeters = minDepthMeters ?: s.minDepthMeters,
        maxDepthMeters = maxDepthMeters ?: s.maxDepthMeters,
        maxWeight = maxWeight ?: s.maxWeight,
        hardVoxelCap = s.hardVoxelCap,
        depthStepPixels = depthStepPixels ?: s.depthStepPixels,
        minConfidence = minConfidence ?: s.minConfidence,
        incidenceEnabled = incidenceEnabled ?: s.incidenceEnabled,
        minIncidenceCos = minIncidenceCos ?: s.minIncidenceCos,
        edgePolicy = edgePolicy ?: s.edgePolicy,
        edgeWeight = edgeWeight ?: s.edgeWeight,
        edgeThresholdRelative = edgeThresholdRelative ?: s.edgeThresholdRelative,
        edgeThresholdMinMeters = edgeThresholdMinMeters ?: s.edgeThresholdMinMeters,
        missingConfidenceWeight = missingConfidenceWeight ?: s.missingConfidenceWeight,
        rejectStalePoseDepthPairs = rejectStalePoseDepthPairs ?: s.rejectStalePoseDepthPairs,
        integrationMode = integrationMode ?: s.integrationMode,
    )

    /** JSON of ONLY the explicitly-set overrides — recorded in every report. */
    fun toJson(): String {
        val b = StringBuilder("{")
        var first = true
        fun put(name: String, value: String) {
            if (!first) b.append(',')
            first = false
            b.append("\"$name\":$value")
        }
        integrationMode?.let { put("integrationMode", "\"$it\"") }
        voxelSizeMeters?.let { put("voxelMeters", "$it") }
        minDepthMeters?.let { put("minDepthMeters", "$it") }
        maxDepthMeters?.let { put("maxDepthMeters", "$it") }
        maxWeight?.let { put("maxWeight", "$it") }
        minConfidence?.let { put("minConfidence", "$it") }
        incidenceEnabled?.let { put("incidenceEnabled", "$it") }
        minIncidenceCos?.let { put("minIncidenceCos", "$it") }
        edgePolicy?.let { put("edgePolicy", "\"$it\"") }
        edgeWeight?.let { put("edgeWeight", "$it") }
        depthStepPixels?.let { put("depthStepPixels", "$it") }
        edgeThresholdRelative?.let { put("edgeThresholdRelative", "$it") }
        edgeThresholdMinMeters?.let { put("edgeThresholdMinMeters", "$it") }
        missingConfidenceWeight?.let { put("missingConfidenceWeight", "$it") }
        rejectStalePoseDepthPairs?.let { put("rejectStalePoseDepthPairs", "$it") }
        b.append("}")
        return b.toString()
    }
}

/**
 * FusionReplay — the SHARED replay finalization path.
 *
 * Live capture finalizes through [ScanFusion.finalizeCapture]; replay finalizes
 * through [replaySequential], which calls the SAME [SurfaceExtractor.extractAll]
 * production operation and applies the SAME empty-input and failure semantics
 * (`no-frames`, `extract-empty`, `extract-failed`). Replay never re-implements
 * grid→extract→pack with its own rules.
 *
 * [replaySequential] is the DETERMINISTIC SEQUENTIAL GEOMETRY replay mode:
 * packets are integrated in recording order with no timing or backpressure
 * simulation, and its artifacts are byte-identical to an equal live run —
 * the property the replay tests pin. Any timing/backpressure simulation would
 * be a separate mode with no byte-identical guarantee and must not live here.
 */
object FusionReplay {

    class Result(
        val frames: Int,
        val integrated: Int,
        val failedFrames: Int,
        /** Packets refused by the pose/depth pair gate (replay mirror of the
         *  renderer's stale-pair skip; see [CaptureSettings]). */
        val stalePairSkipped: Long,
        /** Null when finalization produced nothing or failed (see code). */
        val result: FusionResult?,
        val failureCode: String?,
        val failureMessage: String?,
        /** Immutable provenance: the settings recorded in the STR1 file. */
        val recordingSettings: CaptureSettings,
        /** The effective settings (provenance + overrides) actually applied. */
        val appliedSettings: CaptureSettings,
        val overridesJson: String,
        val voxels: Int,
        /** Total packet integration time, excluding extraction. */
        val integrationMs: Float,
        /** Surface extraction time only; zero when extraction was not attempted. */
        val extractMs: Float,
        val truncatedRecording: Boolean,
    ) {
        val meshSha256: String? get() = result?.meshSha256()
        val cloudSha256: String? get() = result?.cloudSha256()

        fun reportJson(): String {
            val b = StringBuilder("{")
            b.append("\"frames\":$frames")
            b.append(",\"integrated\":$integrated")
            b.append(",\"failedFrames\":$failedFrames")
            b.append(",\"voxels\":$voxels")
            b.append(",\"vertices\":${result?.vertexCount ?: 0}")
            b.append(",\"triangles\":${result?.triangleCount ?: 0}")
            b.append(",\"points\":${result?.cloudCount ?: 0}")
            meshSha256?.let { b.append(",\"meshSha256\":\"$it\"") }
            cloudSha256?.let { b.append(",\"cloudSha256\":\"$it\"") }
            b.append(",\"integrationMs\":$integrationMs")
            b.append(",\"extractMs\":$extractMs")
            b.append(",\"truncatedRecording\":$truncatedRecording")
            b.append(",\"recordingSettings\":${recordingSettings.toJson()}")
            b.append(",\"appliedSettings\":${appliedSettings.toJson()}")
            b.append(",\"overrides\":$overridesJson")
            failureCode?.let { b.append(",\"failureCode\":\"$it\"") }
            failureMessage?.let {
                b.append(",\"failure\":\"${it.replace("\"", "'")}\"")
            }
            b.append("}")
            return b.toString()
        }
    }

    /**
     * Deterministic sequential replay over a packet [Sequence] (typically a
     * streaming [RecordingReader.open] source — one packet in memory at a
     * time). Every accepted-packet failure is counted and skipped, matching
     * the live worker's per-frame containment; finalization runs once at the
     * end through the shared production path.
     */
    fun replaySequential(
        packets: Sequence<RawFramePacket>,
        recordingSettings: CaptureSettings,
        overrides: ReplayOverrides = ReplayOverrides(),
        truncatedRecording: Boolean = false,
        onPacketConsumed: (RawFramePacket) -> Unit = {},
    ): Result = replaySequential(
        packets, recordingSettings, overrides, { truncatedRecording }, onPacketConsumed)

    /**
     * Stream directly from a recording without closing it. Truncation is read
     * after consumption, when a recovering source can actually know its state.
     */
    fun replaySequential(
        source: RecordingSource,
        overrides: ReplayOverrides = ReplayOverrides(),
        onPacketConsumed: (RawFramePacket) -> Unit = {},
    ): Result = replaySequential(
        generateSequence { source.next() }.takeWhile { it != null }.map { it!! },
        source.settings, overrides, { source.truncated }, onPacketConsumed)

    private fun replaySequential(
        packets: Sequence<RawFramePacket>,
        recordingSettings: CaptureSettings,
        overrides: ReplayOverrides,
        truncatedRecording: () -> Boolean,
        onPacketConsumed: (RawFramePacket) -> Unit,
    ): Result {
        val applied = overrides.applyTo(recordingSettings)
        val grid = TsdfGrid(applied)
        var frames = 0
        var integrated = 0
        var failed = 0
        var integrationMs = 0f
        // Pose/depth pair gate state (mirrors the renderer's live gate):
        // the fresh-depth interval EMA (α = 0.2, ms) is measured from the
        // packets' own depth timestamps; 0 = not yet sampled = gate open.
        var lastDepthTs = 0L
        var intervalEmaMs = 0.0
        for (p in packets) {
            frames++
            // Fresh-depth interval EMA FIRST — the live renderer updates the
            // same EMA (counters.emaMs on depthIntervalMsAvg) before it
            // evaluates the gate on the current frame, so replay measures
            // the interval the gate is allowed to assume identically.
            if (lastDepthTs != 0L && p.depthTimestampNanos > lastDepthTs) {
                val intervalMs = (p.depthTimestampNanos - lastDepthTs) / 1e6
                intervalEmaMs = if (intervalEmaMs == 0.0) intervalMs
                else intervalEmaMs * 0.8 + intervalMs * 0.2
            }
            if (p.depthTimestampNanos != 0L) lastDepthTs = p.depthTimestampNanos
            // The gate needs BOTH timestamps: a packet with frameTimestampNanos
            // == 0 carries no camera-frame timestamp (synthetic/legacy
            // recordings) and is never gated on it.
            if (applied.rejectStalePoseDepthPairs &&
                intervalEmaMs > 0.0 && p.frameTimestampNanos != 0L
            ) {
                val gapMs = Math.abs(p.frameTimestampNanos - p.depthTimestampNanos) / 1e6
                if (gapMs > 2.0 * intervalEmaMs) {
                    grid.counters.stalePairSkipped.incrementAndGet()
                    onPacketConsumed(p)
                    continue
                }
            }
            val started = System.nanoTime()
            try {
                // Provenance stays on p.settings; effective settings govern all
                // stateful grid operations, including key quantization and caps.
                grid.integrate(p, applied)
                integrated++
            } catch (t: Throwable) {
                failed++
                FusionLog.e(
                    "FusionReplay",
                    "frame $frames integration failed: ${t.javaClass.simpleName}: ${t.message}")
            } finally {
                integrationMs += (System.nanoTime() - started) / 1e6f
                onPacketConsumed(p) // release/drop before the next frame is read
            }
        }
        val truncated = truncatedRecording()
        val staleSkipped = grid.counters.stalePairSkipped.get()
        if (grid.voxels.isEmpty()) {
            return Result(
                frames, integrated, failed, staleSkipped, null, "no-frames",
                "No depth frames were integrated — nothing to extract.",
                recordingSettings, applied, overrides.toJson(),
                0, integrationMs, 0f, truncated)
        }
        val extractionStarted = System.nanoTime()
        val fr = try {
            SurfaceExtractor.extractAll(grid)
        } catch (t: Throwable) {
            val extractMs = (System.nanoTime() - extractionStarted) / 1e6f
            return Result(
                frames, integrated, failed, staleSkipped, null, "extract-failed",
                "${t.javaClass.simpleName}: ${t.message}",
                recordingSettings, applied, overrides.toJson(),
                grid.voxels.size, integrationMs, extractMs, truncated)
        }
        val extractMs = (System.nanoTime() - extractionStarted) / 1e6f
        if (fr.mesh.triangleCount == 0) {
            return Result(
                frames, integrated, failed, staleSkipped, null, "extract-empty",
                "Surface Nets produced no triangles from ${grid.voxels.size} voxels " +
                    "(${fr.mesh.skippedCells} cells had unobserved corners).",
                recordingSettings, applied, overrides.toJson(),
                grid.voxels.size, integrationMs, extractMs, truncated)
        }
        return Result(
            frames, integrated, failed, staleSkipped, fr, null, null,
            recordingSettings, applied, overrides.toJson(),
            grid.voxels.size, integrationMs, extractMs, truncated)
    }
}
