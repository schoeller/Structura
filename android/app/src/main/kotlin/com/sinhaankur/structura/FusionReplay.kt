package com.sinhaankur.structura

/**
 * Thrown when a recording's v6 header JSON carries a value the replay must
 * REFUSE (review finding F-2): a `voxelCap` of 0 or less, or an unknown
 * `confidenceMode`. The message is the SAME typed error the replay-argument
 * path refuses with — one value, two entry paths, one behaviour — and the
 * refusal happens before any frame integrates.
 */
class ReplayHeaderRefused(message: String) : IllegalArgumentException(message)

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
    val confidenceMode: ConfidenceMode? = null,
    val confidenceSoftExponent: Float? = null,
    val confidenceSoftFloor: Float? = null,
    val distanceWeightEnabled: Boolean? = null,
    val distanceWeightStartMeters: Float? = null,
    val distanceWeightEndMeters: Float? = null,
    val distanceWeightFloor: Float? = null,
    val rejectStalePoseDepthPairs: Boolean? = null,
    val liveSnapshotFrames: Int? = null,
    /** Replacement hard voxel cap (contract section 5, D-6): replaces the
     *  recording's fixed cap; must be above 0 (the plugin refuses others). */
    val voxelCap: Int? = null,
    /** Use the recorded corrected pose where the v6 pose-fix section is
     *  present (contract section 6); frames without a section keep their own
     *  pose. Absent → false unless the recording's header JSON says true. */
    val poseCorrection: Boolean? = null,
    /** Absent-explicit keys that the recording's v6 header supplied as the
     *  replay default ([withHeaderDefaults], review finding F-9). They ride
     *  in the merged fields, but they are reported ONLY under
     *  [headerDefaultsJson] — [toJson] skips them so `overrides` stays
     *  "what was passed". */
    private val headerDefaultKeys: Set<String> = emptySet(),
    /** JSON of exactly [headerDefaultKeys] with the header's values. */
    val headerDefaultsJson: String = "{}",
) {
    val any: Boolean
        get() = integrationMode != null || voxelSizeMeters != null ||
            minDepthMeters != null || maxDepthMeters != null || maxWeight != null ||
            minConfidence != null || incidenceEnabled != null || minIncidenceCos != null ||
            edgePolicy != null || edgeWeight != null || depthStepPixels != null ||
            edgeThresholdRelative != null || edgeThresholdMinMeters != null ||
            missingConfidenceWeight != null || confidenceMode != null ||
            confidenceSoftExponent != null || confidenceSoftFloor != null ||
            distanceWeightEnabled != null || distanceWeightStartMeters != null ||
            distanceWeightEndMeters != null || distanceWeightFloor != null ||
            rejectStalePoseDepthPairs != null || liveSnapshotFrames != null ||
            voxelCap != null || poseCorrection != null

    /**
     * The recording's header JSON (STR1 v6) supplies the DEFAULTS for the
     * three keys the contract reads back — `voxelCap`, `confidenceMode`,
     * `poseCorrection`; an explicit replay argument wins over the header, and
     * when neither is present the replay keeps the file's binary settings
     * (and no pose correction). Older files carry no header and are unaffected.
     */
    fun withHeaderDefaults(h: RecordingHeader?): ReplayOverrides {
        // F-2: a header value the argument path would refuse is refused here
        // too, with the same typed error, before any frame integrates.
        h?.replayRefusal?.let { throw ReplayHeaderRefused(it) }
        if (h == null) return this
        // F-9: a key the header supplies (no explicit argument) is a DEFAULT:
        // it rides in the merged field, is reported under headerDefaultsJson,
        // and is NOT listed in overrides toJson.
        val defaults = LinkedHashMap<String, String>()
        if (confidenceMode == null && h.confidenceMode != null) {
            defaults["confidenceMode"] = "\"${h.confidenceMode}\""
        }
        if (voxelCap == null && h.voxelCap != null) {
            defaults["voxelCap"] = "${h.voxelCap}"
        }
        if (poseCorrection == null && h.poseCorrection != null) {
            defaults["poseCorrection"] = "${h.poseCorrection}"
        }
        val defaultsJson = defaults.entries
            .joinToString(separator = ",", prefix = "{", postfix = "}") { (k, v) -> "\"$k\":$v" }
        return ReplayOverrides(
            integrationMode, voxelSizeMeters, minDepthMeters, maxDepthMeters,
            maxWeight, minConfidence, incidenceEnabled, minIncidenceCos,
            edgePolicy, edgeWeight, depthStepPixels, edgeThresholdRelative,
            edgeThresholdMinMeters, missingConfidenceWeight,
            confidenceMode ?: h.confidenceMode,
            confidenceSoftExponent, confidenceSoftFloor,
            distanceWeightEnabled, distanceWeightStartMeters,
            distanceWeightEndMeters, distanceWeightFloor,
            rejectStalePoseDepthPairs, liveSnapshotFrames,
            voxelCap ?: h.voxelCap,
            poseCorrection ?: h.poseCorrection,
            defaults.keys, defaultsJson,
        )
    }

    /** The recording's settings with every explicitly-set override applied. */
    fun applyTo(s: CaptureSettings): CaptureSettings = CaptureSettings(
        modeLabel = s.modeLabel,
        voxelSizeMeters = voxelSizeMeters ?: s.voxelSizeMeters,
        minDepthMeters = minDepthMeters ?: s.minDepthMeters,
        maxDepthMeters = maxDepthMeters ?: s.maxDepthMeters,
        maxWeight = maxWeight ?: s.maxWeight,
        hardVoxelCap = voxelCap ?: s.hardVoxelCap,
        depthStepPixels = depthStepPixels ?: s.depthStepPixels,
        minConfidence = minConfidence ?: s.minConfidence,
        incidenceEnabled = incidenceEnabled ?: s.incidenceEnabled,
        minIncidenceCos = minIncidenceCos ?: s.minIncidenceCos,
        edgePolicy = edgePolicy ?: s.edgePolicy,
        edgeWeight = edgeWeight ?: s.edgeWeight,
        edgeThresholdRelative = edgeThresholdRelative ?: s.edgeThresholdRelative,
        edgeThresholdMinMeters = edgeThresholdMinMeters ?: s.edgeThresholdMinMeters,
        missingConfidenceWeight = missingConfidenceWeight ?: s.missingConfidenceWeight,
        confidenceMode = confidenceMode ?: s.confidenceMode,
        confidenceSoftExponent = confidenceSoftExponent ?: s.confidenceSoftExponent,
        confidenceSoftFloor = confidenceSoftFloor ?: s.confidenceSoftFloor,
        distanceWeightEnabled = distanceWeightEnabled ?: s.distanceWeightEnabled,
        distanceWeightStartMeters = distanceWeightStartMeters ?: s.distanceWeightStartMeters,
        distanceWeightEndMeters = distanceWeightEndMeters ?: s.distanceWeightEndMeters,
        distanceWeightFloor = distanceWeightFloor ?: s.distanceWeightFloor,
        rejectStalePoseDepthPairs = rejectStalePoseDepthPairs ?: s.rejectStalePoseDepthPairs,
        integrationMode = integrationMode ?: s.integrationMode,
        liveSnapshotFrames = liveSnapshotFrames ?: s.liveSnapshotFrames,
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
        // F-9: skipped when the header supplied it as the default.
        if (confidenceMode != null && "confidenceMode" !in headerDefaultKeys) {
            put("confidenceMode", "\"$confidenceMode\"")
        }
        confidenceSoftExponent?.let { put("confidenceSoftExponent", "$it") }
        confidenceSoftFloor?.let { put("confidenceSoftFloor", "$it") }
        distanceWeightEnabled?.let { put("distanceWeightEnabled", "$it") }
        distanceWeightStartMeters?.let { put("distanceWeightStartMeters", "$it") }
        distanceWeightEndMeters?.let { put("distanceWeightEndMeters", "$it") }
        distanceWeightFloor?.let { put("distanceWeightFloor", "$it") }
        rejectStalePoseDepthPairs?.let { put("rejectStalePoseDepthPairs", "$it") }
        liveSnapshotFrames?.let { put("liveSnapshotFrames", "$it") }
        // F-9: a key the header supplied as the default is reported under
        // headerDefaults, not here — `overrides` lists only what was passed.
        if (voxelCap != null && "voxelCap" !in headerDefaultKeys) {
            put("voxelCap", "$voxelCap")
        }
        if (poseCorrection != null && "poseCorrection" !in headerDefaultKeys) {
            put("poseCorrection", "$poseCorrection")
        }
        b.append("}")
        return b.toString()
    }
}

/**
 * Thrown when a replay-argument map carries a value of the wrong type or an
 * invalid value (review finding F-3). The plugin maps the message to
 * `result.error` — the arguments are never silently dropped: `as?` used to
 * turn a string `voxelCap` into "absent" (the replay ran UNCAPPED) and a
 * string `poseCorrection` into the default false (the opposite of the
 * caller's intent).
 */
class ReplayArgsException(message: String) : IllegalArgumentException(message)

/**
 * One pure parser for EVERY replay override (review finding F-3): the
 * `replayRecording` argument map (without `path`) as data. A value of the
 * wrong type is a typed [ReplayArgsException], never "absent"; an explicit
 * null counts as absent.
 *
 * Accepted types (StandardMethodCodec: Dart int → Int/Long, double → Double,
 * bool → Boolean, String → String):
 *  - whole-number keys (`minConfidence`, `depthStep`, `liveSnapshotFrames`,
 *    `voxelCap`): Int/Long, or a Double/Float that IS a whole number (1.9
 *    is refused — "must be a whole number");
 *  - numeric keys: any Number;
 *  - boolean keys: Boolean only (`"true"` and `1` are refused — "must be a
 *    bool");
 *  - enum keys (`integrationMode`, `edgePolicy`, `confidenceMode`): String
 *    only, and it must name a constant (unknown → the argument path's
 *    typed error).
 * `voxelCap` must additionally be above 0 (same error as before).
 */
fun parseReplayOverrides(args: Map<String, Any?>): ReplayOverrides {
    fun whole(key: String): Int? = when (val v = args[key]) {
        null -> null
        is Int -> v
        is Long -> if (v in Int.MIN_VALUE.toLong()..Int.MAX_VALUE.toLong()) v.toInt()
        else throw ReplayArgsException("$key must be a whole number: $v")
        is Double -> if (v == kotlin.math.floor(v) && v >= Int.MIN_VALUE && v <= Int.MAX_VALUE) v.toInt()
        else throw ReplayArgsException("$key must be a whole number: $v")
        is Float -> if (v == kotlin.math.floor(v) && v >= Int.MIN_VALUE && v <= Int.MAX_VALUE) v.toInt()
        else throw ReplayArgsException("$key must be a whole number: $v")
        else -> throw ReplayArgsException("$key must be a whole number: $v")
    }

    fun num(key: String): Float? = when (val v = args[key]) {
        null -> null
        is Number -> v.toFloat().also { f ->
            // NaN and ±Infinity are refused here, at the one choke point
            // every float override passes: downstream the typed requires
            // stop them only PARTLY — +Infinity slips past every `>=`/`>`
            // gate (maxWeight silently disables the weight cap; the edge
            // thresholds and the distance-weight band go degenerate) and
            // writes bare `Infinity` into the settings JSON (invalid JSON
            // in the report), while NaN is stopped only by a require whose
            // message names no key. A replay argument must be a real
            // physical value, never a non-finite float.
            if (!f.isFinite()) throw ReplayArgsException("$key must be a finite number: $v")
        }
        else -> throw ReplayArgsException("$key must be a number: $v")
    }

    fun bool(key: String): Boolean? = when (val v = args[key]) {
        null -> null
        is Boolean -> v
        else -> throw ReplayArgsException("$key must be a bool: $v")
    }

    fun str(key: String): String? = when (val v = args[key]) {
        null -> null
        is String -> v
        else -> throw ReplayArgsException("$key must be a string: $v")
    }

    fun <E : Enum<E>> enum(key: String, values: Array<E>, unknown: (String) -> String): E? {
        val v = str(key) ?: return null
        return values.firstOrNull { it.name == v } ?: throw ReplayArgsException(unknown(v))
    }

    val cap = whole("voxelCap")
    if (cap != null && cap <= 0) {
        throw ReplayArgsException("voxelCap must be an integer above 0: $cap")
    }
    return ReplayOverrides(
        integrationMode = enum("integrationMode", IntegrationMode.values()) {
            "unknown integrationMode: $it"
        },
        voxelSizeMeters = num("voxelSize"),
        minDepthMeters = num("minDepth"),
        maxDepthMeters = num("maxDepth"),
        maxWeight = num("maxWeight"),
        minConfidence = whole("minConfidence"),
        incidenceEnabled = bool("incidenceEnabled"),
        minIncidenceCos = num("minIncidenceCos"),
        edgePolicy = enum("edgePolicy", DepthEdgePolicy.values()) { "unknown edgePolicy: $it" },
        edgeWeight = num("edgeWeight"),
        depthStepPixels = whole("depthStep"),
        edgeThresholdRelative = num("edgeThresholdRelative"),
        edgeThresholdMinMeters = num("edgeThresholdMinMeters"),
        missingConfidenceWeight = num("missingConfidenceWeight"),
        confidenceMode = enum("confidenceMode", ConfidenceMode.values()) {
            "unknown confidenceMode: $it (use HARD or SOFT)"
        },
        confidenceSoftExponent = num("confidenceSoftExponent"),
        confidenceSoftFloor = num("confidenceSoftFloor"),
        distanceWeightEnabled = bool("distanceWeightEnabled"),
        distanceWeightStartMeters = num("distanceWeightStartMeters"),
        distanceWeightEndMeters = num("distanceWeightEndMeters"),
        distanceWeightFloor = num("distanceWeightFloor"),
        rejectStalePoseDepthPairs = bool("rejectStalePoseDepthPairs"),
        liveSnapshotFrames = whole("liveSnapshotFrames"),
        voxelCap = cap,
        poseCorrection = bool("poseCorrection"),
    )
}

/**
 * One deterministic live-snapshot summary of a replay (Phase 3 GOAL B): the
 * sequence number and content digest of one snapshot the replay took at the
 * recording's live-snapshot cadence — the same (seq, point bytes) pairs live
 * capture emits through the `liveSeq`/`livePoints` event keys, summarized so
 * a golden test can pin that live and replay agree without comparing
 * megabytes.
 */
data class LiveSnapshotSummary(
    /** Monotonic per-replay sequence, 1-based — identical to live `liveSeq`. */
    val seq: Int,
    /** XYZ points the snapshot carried (after live decimation). */
    val pointCount: Int,
    /** SHA-256 hex of the snapshot's float32-LE XYZ point bytes. */
    val pointsSha256: String,
) {
    fun toJson(): String =
        """{"seq":$seq,"pointCount":$pointCount,"pointsSha256":"$pointsSha256"}"""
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
        /** F-9: the v6 header's values used as replay defaults — the keys
         *  absent-explicit at [ReplayOverrides.withHeaderDefaults] and
         *  present in the header. "{}" when no header defaulted anything. */
        val headerDefaultsJson: String = "{}",
        val voxels: Int,
        /** Total packet integration time, excluding extraction. */
        val integrationMs: Float,
        /** Surface extraction time only; zero when extraction was not attempted. */
        val extractMs: Float,
        val truncatedRecording: Boolean,
        /**
         * The live-snapshot sequence the replay emitted at the cadence the
         * recording stores ([CaptureSettings.liveSnapshotFrames], overridable):
         * deterministic (seq, pointCount, pointsSha256) per snapshot, in
         * emission order — the golden pin that live and replay agree.
         */
        val liveSnapshots: List<LiveSnapshotSummary> = emptyList(),
        /** Frames whose integration used a recorded corrected pose (the
         *  `poseCorrection` override on, section present — contract 6). */
        val poseCorrectedFrames: Int = 0,
        /** Depth pixels that passed the per-pixel gates (range, confidence,
         *  incidence, edge) across all integrated frames — the replay's
         *  denominator for the fused share. 0 when nothing integrated. */
        val validDepthPixels: Long = 0,
        /** Voxel-level updates applied (new + refined) — the engine's
         *  "observation" count. A pixel ray can observe SEVERAL band voxels,
         *  so this is NOT the valid-pixel count; the fused share in the
         *  phase 0 sweep reports both. */
        val observations: Long = 0,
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
            b.append(",\"liveSnapshotFrames\":${appliedSettings.liveSnapshotFrames}")
            b.append(",\"liveSnapshots\":[")
            liveSnapshots.forEachIndexed { i, s ->
                if (i > 0) b.append(',')
                b.append(s.toJson())
            }
            b.append("]")
            b.append(",\"recordingSettings\":${recordingSettings.toJson()}")
            b.append(",\"appliedSettings\":${appliedSettings.toJson()}")
            b.append(",\"overrides\":$overridesJson")
            b.append(",\"headerDefaults\":$headerDefaultsJson")
            b.append(",\"poseCorrectedFrames\":$poseCorrectedFrames")
            b.append(",\"validDepthPixels\":$validDepthPixels")
            b.append(",\"observations\":$observations")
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
        // Pose/depth pair gate state (mirrors the renderer's live gate).
        // The fresh-depth interval EMA (α = 0.2) is kept EXACTLY as live
        // keeps it: in the grid's [FusionCounters.depthIntervalMsAvg], as an
        // integer-truncated ×100 value updated through [FusionCounters.emaMs]
        // from the packets' own depth timestamps. An unquantized double here
        // gated boundary frames differently from live; 0 = not yet sampled =
        // gate open.
        val intervalEma = grid.counters.depthIntervalMsAvg
        var lastDepthTs = 0L
        // LIVE VECTORIZE (Phase 3 GOAL B): the replay emits the SAME live
        // snapshot sequence live capture would have produced at the recording
        // cadence — the counter/sequence live state mirrors [ScanFusion]'s
        // `framesSinceSnapshot`/`liveSeq` exactly (worker-confined locals).
        var framesSinceSnapshot = 0
        var liveSeq = 0
        val liveSnapshots = ArrayList<LiveSnapshotSummary>()
        // POSE CORRECTION (contract section 6): when the effective override is
        // on, a frame that carries a v6 pose-fix section integrates with the
        // RECORDED corrected pose; frames without a section keep their own
        // pose. The count of corrected frames is part of the diagnostics.
        val usePoseFix = overrides.poseCorrection == true
        var poseCorrectedFrames = 0
        for (p in packets) {
            frames++
            // Fresh-depth interval EMA FIRST — the live renderer updates the
            // same EMA (counters.emaMs on depthIntervalMsAvg) before it
            // evaluates the gate on the current frame, so replay measures
            // the interval the gate is allowed to assume identically: same
            // float interval, same ×100 truncating EMA, same ÷100 read-back.
            if (lastDepthTs != 0L && p.depthTimestampNanos > lastDepthTs) {
                val intervalMs = (p.depthTimestampNanos - lastDepthTs) / 1e6f
                grid.counters.emaMs(intervalEma, intervalMs)
            }
            if (p.depthTimestampNanos != 0L) lastDepthTs = p.depthTimestampNanos
            // The gate needs BOTH timestamps: a packet with frameTimestampNanos
            // == 0 carries no camera-frame timestamp (synthetic/legacy
            // recordings) and is never gated on it.
            if (applied.rejectStalePoseDepthPairs &&
                intervalEma.get() > 0L && p.frameTimestampNanos != 0L
            ) {
                val gapMs = Math.abs(p.frameTimestampNanos - p.depthTimestampNanos) / 1e6
                if (gapMs > 2.0 * (intervalEma.get() / 100.0)) {
                    grid.counters.stalePairSkipped.incrementAndGet()
                    onPacketConsumed(p)
                    continue
                }
            }
            val started = System.nanoTime()
            // The correction substitutes the pose only: the copy shares every
            // buffer with p, so releasing p (below) releases everything.
            val effective = if (usePoseFix) {
                p.poseFix?.let { fix ->
                    poseCorrectedFrames++
                    p.withPose(fix.correctedPose)
                } ?: p
            } else p
            try {
                // Provenance stays on p.settings; effective settings govern all
                // stateful grid operations, including key quantization and caps.
                grid.integrate(effective, applied)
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
            // The live worker advances the snapshot cadence in the same place —
            // the tail of [ScanFusion.process], once per integrated frame.
            if (++framesSinceSnapshot >= applied.liveSnapshotFrames) {
                framesSinceSnapshot = 0
                val summary = takeLiveSnapshot(grid)
                if (summary != null) {
                    liveSeq += 1
                    liveSnapshots.add(LiveSnapshotSummary(liveSeq, summary.first, summary.second))
                }
            }
        }
        val truncated = truncatedRecording()
        val staleSkipped = grid.counters.stalePairSkipped.get()
        if (grid.voxels.isEmpty()) {
            return Result(
                frames, integrated, failed, staleSkipped, null, "no-frames",
                "No depth frames were integrated — nothing to extract.",
                recordingSettings, applied, overrides.toJson(), overrides.headerDefaultsJson,
                0, integrationMs, 0f, truncated, liveSnapshots, poseCorrectedFrames,
                grid.depthStats.validPixels, grid.integrationStats.observations)
        }
        val extractionStarted = System.nanoTime()
        val fr = try {
            SurfaceExtractor.extractAll(grid)
        } catch (t: Throwable) {
            val extractMs = (System.nanoTime() - extractionStarted) / 1e6f
            return Result(
                frames, integrated, failed, staleSkipped, null, "extract-failed",
                "${t.javaClass.simpleName}: ${t.message}",
                recordingSettings, applied, overrides.toJson(), overrides.headerDefaultsJson,
                grid.voxels.size, integrationMs, extractMs, truncated, liveSnapshots,
                poseCorrectedFrames,
                grid.depthStats.validPixels, grid.integrationStats.observations)
        }
        val extractMs = (System.nanoTime() - extractionStarted) / 1e6f
        if (fr.mesh.triangleCount == 0) {
            return Result(
                frames, integrated, failed, staleSkipped, null, "extract-empty",
                "Surface Nets produced no triangles from ${grid.voxels.size} voxels " +
                    "(${fr.mesh.skippedCells} cells had unobserved corners).",
                recordingSettings, applied, overrides.toJson(), overrides.headerDefaultsJson,
                grid.voxels.size, integrationMs, extractMs, truncated, liveSnapshots,
                poseCorrectedFrames,
                grid.depthStats.validPixels, grid.integrationStats.observations)
        }
        return Result(
            frames, integrated, failed, staleSkipped, fr, null, null,
            recordingSettings, applied, overrides.toJson(), overrides.headerDefaultsJson,
            grid.voxels.size, integrationMs, extractMs, truncated, liveSnapshots,
            poseCorrectedFrames,
            grid.depthStats.validPixels, grid.integrationStats.observations)
    }

    /**
     * One live snapshot off the replayed grid — the SAME production path live
     * capture uses ([SurfaceExtractor.snapshotSurface] →
     * [LiveVectorizeCodec.decimateToXyzBytes]), with the same skip rules as
     * [ScanFusion.maybeEmitSnapshot]: an empty grid or a snapshot with no
     * surface points produces NO summary and does NOT advance the sequence.
     * Deterministic: a byte-identical grid yields byte-identical point bytes.
     */
    private fun takeLiveSnapshot(grid: TsdfGrid): Pair<Int, String>? {
        if (grid.voxels.isEmpty()) return null
        val (data, count) = SurfaceExtractor.snapshotSurface(grid, ScanFusion.SNAPSHOT_SURFACE_BUDGET)
        if (count <= 0) return null
        val bytes = LiveVectorizeCodec.decimateToXyzBytes(
            data, count, LiveVectorizeCodec.livePointBudget)
        return Pair(
            LiveVectorizeCodec.keptFor(count, LiveVectorizeCodec.livePointBudget),
            sha256Hex(bytes))
    }
}
