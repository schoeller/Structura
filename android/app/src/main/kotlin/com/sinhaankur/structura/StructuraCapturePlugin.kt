package com.sinhaankur.structura

import android.app.Activity
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import com.google.ar.core.ArCoreApk
import com.google.ar.core.Config
import com.google.ar.core.Plane
import com.google.ar.core.Session
import com.google.ar.core.TrackingState
import com.google.ar.core.exceptions.UnavailableApkTooOldException
import com.google.ar.core.exceptions.UnavailableArcoreNotInstalledException
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID
import java.util.concurrent.CountDownLatch

/**
 * Typed capture states that travel beside [StructuraCapturePlugin.emitStatus]'s
 * human-readable line, so the Dart HUD chip never has to pattern-match strings
 * that may be reworded. `busy` marks non-fatal notices (worker behind / frame
 * dropped / buffer exhausted / preview) that must NOT move the chip away from
 * Recording — the Dart side ignores it for chip purposes.
 */
object CaptureState {
  const val STARTING = "starting"
  const val RECORDING = "recording"
  const val WAITING_FOR_DEPTH = "waitingForDepth"
  const val TRACKING_LOST = "trackingLost"
  const val PAUSED = "paused"
  const val ERROR = "error"
  const val BUSY = "busy"
}

/**
 * The pure decision behind the opt-in Dart `flatWalls` start argument: apply
 * the experimental flatter-walls integration to a mode's [CaptureSettings].
 * Room + true → VOXEL_CENTER (straighter walls, slower per frame — a measured
 * ablation, never a default); every other combination keeps the preset's
 * integration mode (RAY_BAND today), so the flag is a Room experiment and can
 * never silently change an Object/Outdoor capture. `null` (argument absent —
 * older Dart callers) behaves exactly like false. Pure and JVM-tested; the
 * plugin's `start` calls this on the settings it just built.
 */
object FlatWallsSettings {
  fun apply(mode: String, flatWalls: Boolean?, settings: CaptureSettings): CaptureSettings {
    if (flatWalls != true || mode != "room") return settings
    return CaptureSettings(
        modeLabel = settings.modeLabel,
        voxelSizeMeters = settings.voxelSizeMeters,
        minDepthMeters = settings.minDepthMeters,
        maxDepthMeters = settings.maxDepthMeters,
        maxWeight = settings.maxWeight,
        hardVoxelCap = settings.hardVoxelCap,
        depthStepPixels = settings.depthStepPixels,
        minConfidence = settings.minConfidence,
        incidenceEnabled = settings.incidenceEnabled,
        minIncidenceCos = settings.minIncidenceCos,
        edgePolicy = settings.edgePolicy,
        edgeWeight = settings.edgeWeight,
        edgeThresholdRelative = settings.edgeThresholdRelative,
        edgeThresholdMinMeters = settings.edgeThresholdMinMeters,
        missingConfidenceWeight = settings.missingConfidenceWeight,
        rejectStalePoseDepthPairs = settings.rejectStalePoseDepthPairs,
        integrationMode = IntegrationMode.VOXEL_CENTER,
    )
  }
}

/**
 * Android capture bridge — ARCore Depth API.
 *
 * Implements the `structura/capture` MethodChannel + `structura/capture/events`
 * EventChannel that lib/capture/capture_channel.dart talks to. Depth comes from
 * ARCore's [com.google.ar.core.Frame.acquireDepthImage16Bits]; [ArDepthRenderer]
 * (the `structura/ar_view` platform view) owns the render loop: camera
 * background, depth PiP, and per-frame depth copies fed to [ScanFusion], which
 * voxel-hashes world points. `finish` packs the fused cloud into an STC1 blob
 * (plus an empty STM1 mesh — meshing/marching cubes is the next build).
 *
 * Threading contract: ARCore session calls happen ONLY on the GL render thread.
 * Channel calls arrive on the platform thread and communicate through volatile
 * flags ([glStartRequested], [glCancelRequested], the finish/checkpoint
 * request in [finishSlot]) the renderer
 * consumes each frame; `finish` replies asynchronously (extraction can take
 * seconds — the platform thread is never blocked).
 */
class StructuraCapturePlugin(private val activity: Activity) :
    MethodChannel.MethodCallHandler, EventChannel.StreamHandler, ScanFusion.ProgressListener {

  private var eventSink: EventChannel.EventSink? = null
  private var frameCount = 0
  private val mainHandler = Handler(Looper.getMainLooper())

  val fusion = ScanFusion().apply { setProgressListener(this@StructuraCapturePlugin) }

  // ── session state machine — session touched only on the GL thread ────────
  @Volatile var glSession: Session? = null
  @Volatile var glStartRequested = false
    private set
  @Volatile private var glPauseRequested = false
  @Volatile private var glResumeRequested = false
  @Volatile private var cancelRequested = false
  /** Mirror of the GL thread's ARCore session running state (set by the
   *  renderer's gl* ACKS exactly at the verified open/pause/resume/close
   *  transitions — never by the consumer of a request). Read from the
   *  platform thread for the resume gate — volatile. */
  @Volatile var glSessionRunning = false
    private set

  /** Who owns the current pause: an explicit user pause must NEVER be
   *  overridden by the Activity lifecycle (backgrounding pauses the session,
   *  foregrounding must not auto-resume a session the user paused). */
  @Volatile private var pausedByUser = false

  /** The host Activity is backgrounded (onPause seen, onResume not yet). */
  @Volatile private var lifecyclePaused = false

  /**
   * Single-flight slot for finish AND checkpoint requests (see [FinishSlot]).
   */
  private val finishSlot = FinishSlot()

  /** Whether a live checkpointed session exists that the user could still
   *  continue — the honest gate behind the Dart `resume()` probe. */
  private val checkpointLiveness = CheckpointLiveness()

  fun register(messenger: io.flutter.plugin.common.BinaryMessenger) {
    MethodChannel(messenger, "structura/capture").setMethodCallHandler(this)
    EventChannel(messenger, "structura/capture/events").setStreamHandler(this)
    // The engine logs through the seam so JVM tests stay android-free.
    FusionLog.sink = FusionLog.Sink { priority, tag, msg ->
      when (priority) {
        FusionLog.ERROR -> Log.e(tag, msg)
        FusionLog.WARN -> Log.w(tag, msg)
        FusionLog.INFO -> Log.i(tag, msg)
        else -> Log.d(tag, msg)
      }
    }
  }

  override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
    when (call.method) {
      "querySupport" -> querySupport(result)
      "start" -> {
        val mode = call.argument<String>("mode")
        if (mode != "room" && mode != "object" && mode != "outdoor") {
          result.error("invalid-mode", "Capture mode must be 'room', 'object' or 'outdoor'.", null)
          return
        }
        start(
            mode,
            (call.argument<Any>("voxelSize") as? Number)?.toFloat(),
            (call.argument<Any>("minDepth") as? Number)?.toFloat(),
            (call.argument<Any>("maxDepth") as? Number)?.toFloat(),
            (call.argument<Any>("record") as? Boolean) ?: false,
            call.argument<String>("recordDir"),
            call.argument<Boolean>("flatWalls"))
        result.success(null)
      }
      "pause" -> {
        pausedByUser = true
        glPauseRequested = true
        result.success(null)
      }
      "resume" -> {
        // Two jobs, honestly separated: still resumes a PAUSED session
        // (unchanged pause/resume lifecycle), and answers the Dart
        // "Continue scanning" gate — true only when a live checkpoint session
        // exists AND the ARCore session is actually open and running right
        // now. A closed session answers false (never a ghost continuation).
        val live = glSession != null && checkpointLiveness.hasOpenSession() &&
            checkpointLiveness.canContinue(glSessionRunning)
        // The unpause request is raised ONLY for an actually-paused session:
        // a probe on a live running session must not touch it (a redundant
        // resume would re-anchor the session stats), and a lifecycle-paused
        // session belongs to the Activity lifecycle, which un-pauses it on
        // foreground itself.
        if (!live && glSession != null && !glSessionRunning && !lifecyclePaused) {
          glResumeRequested = true
        }
        pausedByUser = false
        result.success(live)
      }
      "finish" -> finish(result)
      "checkpoint" -> checkpoint(result)
      "cancel" -> cancel(result)
      "requestInstall" -> requestInstall(result)
      "runSelfTest" -> runSelfTest(result)
      "replayRecording" -> replayRecording(
          call.argument<String>("path") ?: "", call, result)
      else -> result.notImplemented()
    }
  }

  /**
   * Room/Object selection is EXPLICIT before capture starts, and the native
   * values actually applied are logged here (Logcat) and echoed to the HUD
   * (`startInfo` on the events stream). Explicit per-field overrides win;
   * anything absent falls back to the mode preset. [flatWalls] is the opt-in
   * experimental flatter-walls request — honoured for Room alone
   * ([FlatWallsSettings]); a true flag on another mode is logged and ignored.
   */
  private fun start(
    mode: String,
    voxelSize: Float?,
    minDepth: Float?,
    maxDepth: Float?,
    record: Boolean,
    recordDir: String?,
    flatWalls: Boolean? = null,
  ) {
    // A fresh start SUPERSEDES any live capture first — a still-open
    // checkpoint session, an in-flight finish/checkpoint and an open
    // recording are torn down with the exact cancel mechanics before the new
    // session is armed (the renderer consumes the cancel, closing the old
    // ARCore session, then opens the new one).
    cancelCaptureInternals()
    // The named preset is the single source of the numbers (room / object /
    // outdoor — see CaptureSettings.forMode); explicit Dart overrides win
    // per field on top of it. Every other field is inherited from the preset
    // verbatim — when a preset changes more than voxel/depth, live capture
    // must apply exactly what the preset says.
    val preset = CaptureSettings.forMode(mode)
    val settings = FlatWallsSettings.apply(
        mode, flatWalls,
        CaptureSettings(
            modeLabel = preset.modeLabel,
            voxelSizeMeters = voxelSize ?: preset.voxelSizeMeters,
            minDepthMeters = minDepth ?: preset.minDepthMeters,
            maxDepthMeters = maxDepth ?: preset.maxDepthMeters,
            maxWeight = preset.maxWeight,
            hardVoxelCap = preset.hardVoxelCap,
            depthStepPixels = preset.depthStepPixels,
            minConfidence = preset.minConfidence,
            incidenceEnabled = preset.incidenceEnabled,
            minIncidenceCos = preset.minIncidenceCos,
            edgePolicy = preset.edgePolicy,
            edgeWeight = preset.edgeWeight,
            edgeThresholdRelative = preset.edgeThresholdRelative,
            edgeThresholdMinMeters = preset.edgeThresholdMinMeters,
            missingConfidenceWeight = preset.missingConfidenceWeight,
            rejectStalePoseDepthPairs = preset.rejectStalePoseDepthPairs,
            integrationMode = preset.integrationMode,
        ))
    // The flag is a Room experiment: requested elsewhere it is ignored,
    // out loud — the HUD can never disagree with what was applied.
    if (flatWalls == true && mode != "room") {
      Log.i("StructuraCapture",
          "flatWalls ignored for mode '$mode' — the experimental flatter-walls " +
              "integration is honoured for Room only; keeping ${settings.integrationMode}.")
    }
    // The values ACTUALLY applied — logged verbatim, not what was requested.
    Log.i("StructuraCapture",
        "start applied: ${settings.toJson()} record=$record dir=$recordDir")
    mainHandler.post {
      eventSink?.success(
          mapOf(
              "coverage" to lastCoverage,
              "frameCount" to frameCount,
              "vertexCount" to lastVertexCount,
              "startInfo" to mapOf(
                  "mode" to settings.modeLabel,
                  "voxelSize" to settings.voxelSizeMeters.toDouble(),
                  "minDepth" to settings.minDepthMeters.toDouble(),
                  "maxDepth" to settings.maxDepthMeters.toDouble(),
                  "record" to record,
                  "recordDir" to (recordDir ?: ""),
                  "integrationMode" to settings.integrationMode.name,
                  "settingsJson" to settings.toJson(),
              ),
          ))
    }
    fusion.configure(settings)
    if (record && recordDir != null) {
      val dir = java.io.File(recordDir)
      dir.mkdirs()
      fusion.beginRecording(java.io.File(dir, "frames.str1").absolutePath)
    }
    frameCount = 0
    // A brand-new session is never a continuation of a checkpointed one — and
    // it is not (yet) an open session either: only the renderer's successful
    // open ack publishes that.
    checkpointLiveness.onNewSession()
    glStartRequested = true
  }

  /**
   * The shared cancel mechanics — used by `cancel` itself AND by `start`
   * (a new scan supersedes the live capture exactly like a discard).
   * Platform-thread only (start/cancel/finish are serialized there), so the
   * synchronous `glStartRequested = false` cannot race a newer start: one
   * issued AFTER this point simply re-arms the flag.
   */
  private fun cancelCaptureInternals() {
    val req = finishSlot.unsettled()
    // Never hold the slot lock while settling: the request callback also
    // clears the slot, so nesting these locks would invert the worker lock
    // order.
    req?.fail("cancelled", "Capture cancelled.")
    fusion.abortRecording() // .partial stays as flagged salvage, never "complete"
    // Whether or not a request was in flight, the session is on its way down:
    // nothing is left to continue.
    checkpointLiveness.onSessionClosed()
    // A pending (not yet consumed) start dies with the capture it belonged to.
    glStartRequested = false
    cancelRequested = true
  }

  // ── finish/checkpoint: single-flight, timeout, typed failures ────────────

  /**
   * ONE finish-or-checkpoint extraction at a time — the request is retained
   * for the WHOLE extraction/packing/finalization window: the GL thread only
   * PEEKS at it (never removes it), so a second `finish`/`checkpoint` while
   * finalization is running is a typed `finish-in-progress` error, not a
   * queued duplicate. The slot is cleared the moment the request settles
   * (success, typed failure, cancel or watchdog), which also keeps `cancel`
   * connected to the active request.
   */
  class FinishSlot {
    private val lock = Any()
    private var current: FinishRequest? = null

    /** Publishes [req] unless an unsettled request is already in flight. */
    fun publish(req: FinishRequest): Boolean = synchronized(lock) {
      val existing = current
      if (existing != null && !existing.isSettled) return false
      current = req
      true
    }

    /** Atomically claim the in-flight request once; it remains owned by the
     *  slot (visible to [unsettled]) until it settles. */
    fun takeForGl(): FinishRequest? = synchronized(lock) {
      current?.takeIf { it.tryClaim() }
    }

    /** The unsettled request, for `cancel` to supersede. */
    fun unsettled(): FinishRequest? = synchronized(lock) {
      current?.takeIf { !it.isSettled }
    }

    /** Clears [req] once it has settled (order-safe with [publish]). */
    fun clear(req: FinishRequest) = synchronized(lock) {
      if (current === req) current = null
    }
  }

  /**
   * Pure liveness state behind the `resume` gate: is there a checkpointed
   * capture session the user could still continue? JVM-tested — the plugin
   * itself needs an Activity to construct. `finish`/`cancel` close the
   * session (→ [onSessionClosed]); a fresh `start` opens a session that is
   * NOT a continuation (→ [onNewSession]); the renderer publishes the real
   * "ARCore session is open" state (→ [onSessionOpened] after a successful
   * open, [onSessionClosed] on EVERY close path — finish handshake, cancel,
   * dispose, failed open, resume-on-dead-session).
   */
  class CheckpointLiveness {
    /** A checkpoint was accepted and its session is still continuable. */
    @Volatile private var live = false

    /** Renderer-published "an ARCore session is open" — the honest gate that
     *  keeps a CLOSED capture from re-arming itself (a checkpoint or a resume
     *  probe on a dead session must never pretend otherwise). */
    @Volatile private var sessionOpen = false

    /** GL ack: openSession succeeded (Session.resume() returned) — a session
     *  actually exists from this point on. */
    fun onSessionOpened() { sessionOpen = true }

    /** The session closed — EVERY close path lands here (finish handshake,
     *  cancel, dispose/shutdown, session-failed-to-open, resume attempt on a
     *  dead session): nothing is left to continue and the gate is shut. */
    fun onSessionClosed() {
      live = false
      sessionOpen = false
    }

    /** A new (non-continuation) session was requested: neither a checkpoint
     *  continuation nor (yet) an open session. */
    fun onNewSession() {
      live = false
      sessionOpen = false
    }

    /**
     * A checkpoint was accepted: the session stays open for continuation,
     * regardless of how the checkpoint extraction itself settles. WITHOUT an
     * open session this is a no-op — a checkpoint on a closed capture is a
     * typed failure, never a ghost continuation.
     */
    fun onCheckpointRequested() { if (sessionOpen) live = true }

    /** True when a live checkpoint session exists, the ARCore session is
     *  still open, and it is currently running (not paused). */
    fun canContinue(sessionRunning: Boolean): Boolean =
        live && sessionOpen && sessionRunning

    /** Renderer-published "an ARCore session is open" — the gate behind the
     *  checkpoint/finish acceptance (a finish or checkpoint with no open
     *  session fails typed instead of extracting a ghost grid). */
    fun hasOpenSession(): Boolean = sessionOpen
  }

  /**
   * Wire one finish-or-checkpoint request: deliver to Dart on settle, guard
   * with the watchdog, and clear the single-flight slot on first settlement.
   * Returns false (and replies nothing further here) when the single-flight
   * slot rejected the request — the caller answers the typed
   * `finish-in-progress` error itself.
   */
  private fun wireAndPublish(
      req: FinishRequest,
      result: MethodChannel.Result,
      onAccepted: () -> Unit,
  ): Boolean {
    req.onComplete = { payload -> mainHandler.post { result.success(payload) } }
    req.onFail = { code, message ->
      mainHandler.post { result.error(code, message, null) }
    }
    val watchdog = Runnable { req.fail("finish-timeout",
        "Native fusion did not complete within ${FINISH_TIMEOUT_MS / 1000}s.") }
    req.onFirstSettle = {
      mainHandler.removeCallbacks(watchdog)
      finishSlot.clear(req)
    }
    // Publish only after callbacks are installed: an immediate empty extraction
    // must still reach Dart and remove the watchdog exactly once.
    if (!finishSlot.publish(req)) return false
    onAccepted()
    mainHandler.postDelayed(watchdog, FINISH_TIMEOUT_MS)
    return true
  }

  /**
   * Finish closes the whole capture: extract, close the recording, close the
   * ARCore session. See [checkpoint] for the keep-alive variant.
   */
  private fun finish(result: MethodChannel.Result) {
    // No open ARCore session — the capture is already over (finished,
    // cancelled or disposed): fail typed instead of re-extracting a ghost
    // grid from a dead capture. Dart maps 'no-frames' to captureEmpty.
    if (!checkpointLiveness.hasOpenSession()) {
      result.error("no-frames",
          "No open ARCore session — the capture is over; start a new scan.", null)
      return
    }
    val accepted = wireAndPublish(FinishRequest(), result) {
      // A settle-bound session is no longer a live checkpoint session: the
      // Continue gate goes dark the moment a finish is accepted …
      checkpointLiveness.onSessionClosed()
      // … and a start requested but not yet consumed dies with it (a start
      // issued after this acceptance re-arms the flag — platform thread is
      // serialized).
      glStartRequested = false
    }
    if (!accepted) {
      result.error("finish-in-progress",
          "A finish is already running — wait for it to settle.", null)
    }
  }

  /**
   * CHECKPOINT — extract and deliver the current scan exactly like [finish],
   * but the ARCore session, the recording and the voxel grid all stay alive:
   * new frames keep integrating into the SAME scan (ARCore sessions each own
   * their world frame, so this is the only honest way to offer "Continue
   * scanning"). The GL thread consumes the request like a finish but skips
   * the session close; the fusion runs the extraction WITHOUT the recording
   * close and without any grid/counter teardown, so the eventual finish or
   * cancel still closes everything exactly once.
   *
   * Shares the finish single-flight slot: a checkpoint while a finish (or
   * another checkpoint) is unsettled is the typed `finish-in-progress`
   * error, and a finish racing an unsettled checkpoint is rejected the same
   * way — Dart retries when the first one settles. `cancel` supersedes the
   * in-flight checkpoint exactly as it supersedes a finish.
   */
  private fun checkpoint(result: MethodChannel.Result) {
    // A checkpoint without an open ARCore session is a ghost continuation —
    // exactly the failure a checkpoint after a FAILED finish used to be (the
    // session is closed even when the extraction failed). Fail with the same
    // typed empty-capture code as finish and do NOT arm the liveness gate.
    if (!checkpointLiveness.hasOpenSession()) {
      result.error("no-frames",
          "No open ARCore session — the capture is over; start a new scan.", null)
      return
    }
    val accepted = wireAndPublish(FinishRequest(isCheckpoint = true), result) {
      // Live from acceptance — the session is kept open regardless of how
      // the extraction settles (a typed empty-grid failure still leaves a
      // scannable session that more frames can fill). CheckpointLiveness
      // itself refuses to arm without an open session, so a checkpoint can
      // never re-arm a closed capture.
      checkpointLiveness.onCheckpointRequested()
    }
    if (!accepted) {
      result.error("finish-in-progress",
          "A finish is already running — wait for it to settle.", null)
    }
  }

  /**
   * Cancel discards the session. A pending finish is FAILED with a typed
   * `cancelled` code (single-flight: cancel supersedes, it doesn't queue).
   * The recording is explicitly finalized as incomplete — cancel must never
   * leave a `.partial` silently claiming to be a session artifact.
   */
  private fun cancel(result: MethodChannel.Result) {
    cancelCaptureInternals()
    result.success(null)
  }

  /**
   * Deterministic replay of an opt-in STR1 recording through the SHARED
   * production fusion ([FusionReplay] → the same integration + finalization
   * as live capture). Optional ablation overrides are applied to the grid AND
   * every packet; the reply carries the recording settings (provenance), the
   * applied recipe (overrides), per-frame outcomes, and mesh/cloud SHA-256
   * digests.
   */
  private fun replayRecording(path: String, call: MethodCall, result: MethodChannel.Result) {
    if (path.isBlank()) {
      result.error("replay-failed", "No recording path given.", null)
      return
    }
    val overrides = ReplayOverrides(
        integrationMode = (call.argument<String>("integrationMode"))?.let { mode ->
          try {
            IntegrationMode.valueOf(mode)
          } catch (e: IllegalArgumentException) {
            result.error("replay-failed", "unknown integrationMode: $mode", null)
            return
          }
        },
        voxelSizeMeters = (call.argument<Any>("voxelSize") as? Number)?.toFloat(),
        minDepthMeters = (call.argument<Any>("minDepth") as? Number)?.toFloat(),
        maxDepthMeters = (call.argument<Any>("maxDepth") as? Number)?.toFloat(),
        maxWeight = (call.argument<Any>("maxWeight") as? Number)?.toFloat(),
        minConfidence = (call.argument<Any>("minConfidence") as? Number)?.toInt(),
        incidenceEnabled = (call.argument<Any>("incidenceEnabled") as? Boolean),
        minIncidenceCos = (call.argument<Any>("minIncidenceCos") as? Number)?.toFloat(),
        edgePolicy = (call.argument<String>("edgePolicy"))?.let { policy ->
          try {
            DepthEdgePolicy.valueOf(policy)
          } catch (e: IllegalArgumentException) {
            result.error("replay-failed", "unknown edgePolicy: $policy", null)
            return
          }
        },
        edgeWeight = (call.argument<Any>("edgeWeight") as? Number)?.toFloat(),
        depthStepPixels = (call.argument<Any>("depthStep") as? Number)?.toInt(),
        edgeThresholdRelative = (call.argument<Any>("edgeThresholdRelative") as? Number)?.toFloat(),
        edgeThresholdMinMeters = (call.argument<Any>("edgeThresholdMinMeters") as? Number)?.toFloat(),
        missingConfidenceWeight = (call.argument<Any>("missingConfidenceWeight") as? Number)?.toFloat(),
        rejectStalePoseDepthPairs = (call.argument<Any>("rejectStalePoseDepthPairs") as? Boolean),
    )
    Thread {
      val reply: Map<String, Any> = try {
        val source = RecordingReader.open(path, RecordingReader.ReadMode.STRICT)
        val report: String
        val mesh: ByteArray
        val cloud: ByteArray
        source.use { src ->
          val outcome = FusionReplay.replaySequential(src, overrides)
          report = outcome.reportJson()
          val fr = outcome.result
          if (fr == null || outcome.failureCode != null) {
            // The replay ran but produced no surface — a legitimate, reportable
            // outcome for an ablation; return it as success with the report.
            mainHandler.post { result.success(linkedMapOf(
                "id" to ("replay-" + UUID.randomUUID().toString()),
                "quality" to "depthFromMotion",
                "gravityAligned" to true,
                "mesh" to StmCodec.encodeStm1(FloatArray(0)),
                "pointCloud" to StmCodec.encodeStc1(FloatArray(0)),
                "replay" to report,
            )) }
            return@Thread
          }
          mesh = StmCodec.encodeStm1(fr.mesh.positions, fr.mesh.normals, fr.mesh.indices, fr.mesh.colors)
          cloud = StmCodec.encodeStc1(fr.cloudPositions, fr.cloudColors)
        }
        mapOf(
            "id" to ("replay-" + UUID.randomUUID().toString()),
            "quality" to "depthFromMotion",
            "gravityAligned" to true,
            "mesh" to mesh,
            "pointCloud" to cloud,
            "replay" to report,
        )
      } catch (t: Throwable) {
        mainHandler.post {
          result.error("replay-failed", "${t.javaClass.simpleName}: ${t.message}", null)
        }
        return@Thread
      }
      mainHandler.post { result.success(reply) }
    }.start()
  }

  // ── support query (async availability — see querySupport docs) ───────────

  /**
   * Async availability check. `checkAvailability()` (sync) can answer
   * UNKNOWN_CHECKING on the first call in a fresh process while Google Play
   * resolves device support — `isSupported` is false there, so the sync call
   * misreports perfectly capable phones as unsupported. The async variant
   * waits out the transient state before the callback fires.
   */
  private fun querySupport(result: MethodChannel.Result) {
    ArCoreApk.getInstance().checkAvailabilityAsync(activity) { availability ->
      if (!availability.isSupported) {
        val reason = when (availability) {
          ArCoreApk.Availability.UNSUPPORTED_DEVICE_NOT_CAPABLE ->
            "This phone isn't ARCore-capable, so there's no depth API to scan with."
          else ->
            "ARCore support couldn't be confirmed yet — try again in a moment."
        }
        result.success(mapOf("supported" to false, "quality" to "unknown", "reason" to reason))
        return@checkAvailabilityAsync
      }
      // A Session is needed to know if the Depth API is available on this hardware.
      try {
        val s = Session(activity)
        val depthSupported = s.isDepthModeSupported(Config.DepthMode.AUTOMATIC)
        // ToF presence is not directly exposed; AUTOMATIC uses ToF where present and
        // falls back to depth-from-motion. ARCore doesn't let us distinguish the two
        // at query time, so the honest label is depth-from-motion until capture
        // refines it from depth-confidence data.
        s.close()
        if (depthSupported) {
          result.success(mapOf("supported" to true, "quality" to "depthFromMotion"))
        } else {
          result.success(mapOf(
            "supported" to false,
            "quality" to "unknown",
            "reason" to "ARCore works on this phone, but it isn't on Google's Depth API device list — no depth data to scan with.",
          ))
        }
      } catch (e: UnavailableArcoreNotInstalledException) {
        result.success(mapOf(
          "supported" to false,
          "quality" to "unknown",
          "reason" to "Google Play Services for AR isn't installed on this phone.",
          "canInstall" to true,
        ))
      } catch (e: UnavailableApkTooOldException) {
        result.success(mapOf(
          "supported" to false,
          "quality" to "unknown",
          "reason" to "Google Play Services for AR is too old — update it in the Play Store.",
          "canInstall" to true,
        ))
      } catch (e: Exception) {
        result.success(mapOf("supported" to false, "quality" to "unknown", "reason" to (e.message ?: "ARCore error")))
      }
    }
  }

  /**
   * Launch the Play Store page for Google Play Services for AR when it is
   * missing or outdated. Replies with the resulting status: "INSTALL_REQUESTED"
   * (Play was launched — re-query support when the user comes back) or
   * "INSTALLED" (ARCore was already current).
   */
  private fun requestInstall(result: MethodChannel.Result) {
    try {
      val status = ArCoreApk.getInstance().requestInstall(activity, true)
      result.success(status.name)
    } catch (e: Exception) {
      result.error("arcore-install", e.message ?: "Could not launch the ARCore install.", null)
    }
  }

  /**
   * Run the staged [ScanFusionSelfTest] and reply with
   * `{ report: String(json), device: String(json), durationMs: Long }` — or
   * `{ error, device }` if the engine threw. Two things matter here:
   *
   *  - the test BLOCKS up to 15 s on the fusion worker's extraction latch, so
   *    it runs on its own thread — the platform thread only delivers the reply;
   *  - device capability checks ride along, so the diagnostics screen can
   *    distinguish "fusion pipeline broken" from "device never could".
   */
  private fun runSelfTest(result: MethodChannel.Result) {
    // A finished/cancelled scan's fused grid stays in the worker engine until
    // the NEXT start configures a new one — at ≈118 B/voxel (boxed Long key +
    // HashMap entry + Voxel object; see the memory table in
    // ScanFusionSelfTest.kt) a capped object grid is ≈180 MB of Java heap, and
    // running the self-test on top of that pinned grid starves it. With no
    // open session the grid is idle dead weight: release it (worker FIFO — an
    // in-flight finish extraction still completes first) before the test
    // allocates its own grid. A live checkpointed session keeps its grid:
    // `hasOpenSession` gates this.
    if (!checkpointLiveness.hasOpenSession()) fusion.reset()
    ArCoreApk.getInstance().checkAvailabilityAsync(activity) { availability ->
      val device = JSONObject()
      try {
        device.put("model", "${Build.MANUFACTURER} ${Build.MODEL}".trim())
        device.put("android", "Android ${Build.VERSION.RELEASE} (API ${Build.VERSION.SDK_INT})")
        device.put("arcoreSupported", availability.isSupported)
        var depthSupported = false
        if (availability.isSupported) {
          // Diagnostics only — no live session exists off the capture screen,
          // and any failure here is itself the answer, not a crash.
          try {
            val s = Session(activity)
            depthSupported = s.isDepthModeSupported(Config.DepthMode.AUTOMATIC)
            s.close()
          } catch (_: Exception) {
          }
        }
        device.put("depthModeSupported", depthSupported)
      } catch (_: Exception) {
      }
      Thread {
        val reply: Map<String, Any> = try {
          val t0 = SystemClock.elapsedRealtime()
          val report = ScanFusionSelfTest.run()
          mapOf(
              "report" to report.toJson(),
              "device" to device.toString(),
              "durationMs" to (SystemClock.elapsedRealtime() - t0))
        } catch (t: Throwable) {
          // Throwable, not Exception: an Error (the original release crashed
          // with a StackOverflowError here) must surface as an error outcome,
          // never escape the thread and kill the app.
          mapOf("error" to "${t.javaClass.simpleName}: ${t.message}", "device" to device.toString())
        }
        mainHandler.post { result.success(reply) }
      }.start()
    }
  }

  // ── finish: fuse handshake with the GL thread ────────────────────────────

  class FinishRequest(val isCheckpoint: Boolean = false) {
    val latch = CountDownLatch(1)
    private var claimed = false
    /** GL may dispatch this request once; it remains visible until settled. */
    fun tryClaim(): Boolean = synchronized(this) {
        if (settled || claimed) false else { claimed = true; true }
    }
    @Volatile var meshBlob: ByteArray? = null
      private set
    @Volatile var cloudBlob: ByteArray? = null
      private set
    @Volatile var planesJson: String? = null
      private set
    @Volatile var loopJson: String? = null
      private set
    @Volatile var diagnosticsJson: String? = null
      private set
    @Volatile var recordingPath: String? = null
    @Volatile private var settled = false
    val isSettled: Boolean get() = settled
    var onComplete: ((Map<String, Any>) -> Unit)? = null
    var onFail: ((String, String) -> Unit)? = null
    var onFirstSettle: (() -> Unit)? = null

    fun complete(
      mesh: ByteArray,
      cloud: ByteArray,
      planes: String?,
      loop: String?,
      diagnostics: String? = null,
    ) {
      if (!beginSettle()) return
      meshBlob = mesh
      cloudBlob = cloud
      planesJson = planes
      loopJson = loop
      diagnosticsJson = diagnostics
      val out = linkedMapOf<String, Any>(
          "id" to UUID.randomUUID().toString(),
          "quality" to "depthFromMotion",
          "gravityAligned" to true,
          "mesh" to mesh,
      )
      cloudBlob?.let { out["pointCloud"] = it }
      planesJson?.let { out["planes"] = it }
      loopJson?.let { out["loop"] = it }
      diagnosticsJson?.let { out["diagnostics"] = it }
      recordingPath?.let { out["recordingPath"] = it }
      onComplete?.invoke(out)
      latch.countDown()
    }

    /** Typed failure: the Dart side maps [code] to a [CaptureFailure]-class error. */
    fun fail(code: String, message: String) {
      if (!beginSettle()) return
      onFail?.invoke(code, message)
      latch.countDown()
    }

    private fun beginSettle(): Boolean {
      val first = synchronized(this) {
        if (settled) false else { settled = true; true }
      }
      if (first) onFirstSettle?.invoke() // never invoke another lock's owner here
      return first
    }
  }

  // ── GL-thread accessors (renderer ↔ plugin handshake) ────────────────────

  /**
   * Screen-on control lives on the [MainActivity] window (FLAG_KEEP_SCREEN_ON —
   * no WakeLock permission). The acks below arrive on the GL thread; the
   * activity hops to the UI thread itself.
   */
  private fun keepScreenOn(on: Boolean) {
    (activity as? MainActivity)?.setKeepScreenOn(on)
  }

  /** Atomically claim once; the request remains owned here until settlement. */
  fun glTakeFinishRequest(): FinishRequest? = finishSlot.takeForGl()

  /**
   * Structural recognition layer: all fully-tracked ARCore planes as JSON.
   * ARCore's strongest indoor primitive — walls/floors/ceilings with metric
   * extents — and the base of the civil-engineering scene model. Collected on
   * the GL session thread before teardown.
   */
  fun collectPlanesJson(session: Session): String {
    val arr = JSONArray()
    for (p in session.getAllTrackables(Plane::class.java)) {
      if (p.trackingState != TrackingState.TRACKING) continue
      if (p.subsumedBy != null) continue // fully contained in another plane
      val o = JSONObject()
      o.put("type", p.type.name)
      val c = p.centerPose.translation
      o.put("cx", c[0].toDouble())
      o.put("cy", c[1].toDouble())
      o.put("cz", c[2].toDouble())
      // plane normal = pose Y axis
      val n = p.centerPose.rotateVector(floatArrayOf(0f, 1f, 0f))
      o.put("nx", n[0].toDouble())
      o.put("ny", n[1].toDouble())
      o.put("nz", n[2].toDouble())
      o.put("extentX", p.extentX.toDouble())
      o.put("extentZ", p.extentZ.toDouble())
      o.put("polygonVertices", p.polygon.remaining() / 2)
      // Real outline geometry (§6.4): the plane's boundary polygon, transformed
      // to WORLD coords here on the GL thread that owns the session. Plane-local
      // polygon coords are (x, z) pairs around centerPose; y is 0 in that frame.
      val poly = p.polygon
      val nv = poly.remaining() / 2
      if (nv >= 3) {
        val world = JSONArray()
        for (i in 0 until nv) {
          val wp = p.centerPose.transformPoint(floatArrayOf(poly.get(2 * i), 0f, poly.get(2 * i + 1)))
          world.put(wp[0].toDouble())
          world.put(wp[1].toDouble())
          world.put(wp[2].toDouble())
        }
        o.put("polygon", world)
      }
      arr.put(o)
    }
    Log.w("ScanFusion", "planes tracked: ${arr.length()}")
    return arr.toString()
  }

  val glCancelRequested: Boolean get() = cancelRequested

  /**
   * GL thread consumed the cancel request. Session state was already
   * published by [glAckSessionClosed] (closeSession runs first); a pending
   * start was already dropped synchronously by [cancelCaptureInternals] on
   * the platform thread — this ack deliberately does NOT clear
   * `glStartRequested`, so a start issued after the cancel survives it.
   */
  fun glAckCancel() {
    cancelRequested = false
  }

  /**
   * GL thread closed the session (finish handshake, cancel, dispose). The
   * Continue gate goes dark with it — and a start that was issued AFTER the
   * finish/cancel was consumed must SURVIVE this ack (the renderer consumes
   * start requests by opening sessions; see [glAckSessionOpened]). This is
   * the funnel for EVERY close path, so the screen-on flag is cleared here.
   */
  fun glAckSessionClosed() {
    glSessionRunning = false
    checkpointLiveness.onSessionClosed()
    keepScreenOn(false)
  }

  /**
   * GL thread confirms a freshly opened session is up and running — this is
   * also the ONLY place a start request is cleared by the GL thread: the
   * request is consumed by the very session it opened, so a close-ack can
   * never wipe a just-issued newer start. Start success: the screen stays on
   * for the whole open session — across checkpoints too (a checkpoint keeps
   * the session open, so nothing clears the flag until the real close).
   */
  fun glAckSessionOpened() {
    glStartRequested = false
    checkpointLiveness.onSessionOpened()
    glSessionRunning = true
    keepScreenOn(true)
  }

  /**
   * GL thread paused the session (user pause or app lifecycle). The session
   * still exists — the Continue gate returns once a resume is verified.
   */
  fun glAckSessionPaused() {
    glSessionRunning = false
  }

  /**
   * openSession failed: the start request is consumed HERE (otherwise the
   * per-frame `Session()` retry loop would spin forever) and the failure is
   * reported once. There is no session and nothing to continue.
   */
  fun glAckSessionOpenFailed() {
    glStartRequested = false
    checkpointLiveness.onSessionClosed()
    glSessionRunning = false
    keepScreenOn(false)
  }

  /**
   * Hands ONE pause/resume request to the renderer. Deliberately does NOT
   * touch [glSessionRunning]: the flag mirrors REALITY, so only the
   * renderer's verified acks ([glAckSessionPaused] / [glAckSessionOpened])
   * flip it — a resume consumed on a null/failed session reports closed
   * instead of pretending to run.
   */
  fun glConsumePauseResume(): Boolean? = when {
    glPauseRequested -> {
      glPauseRequested = false
      false
    }
    glResumeRequested -> {
      glResumeRequested = false
      true
    }
    else -> null
  }

  // ── host Activity lifecycle (MainActivity.onPause/onResume) ──────────────

  /**
   * The app was backgrounded: pause the AR session through the SAME
   * mechanism as a user pause — but only a RUNNING session needs it (an
   * already-paused one stays paused), and an explicit user pause is never
   * overridden.
   */
  fun onHostActivityPaused() {
    lifecyclePaused = true
    if (glSessionRunning && !pausedByUser) glPauseRequested = true
  }

  /**
   * The app was foregrounded: request resume ONLY when the lifecycle owns
   * the pause. A user pause stands (Done/Discard/cancel keep working).
   */
  fun onHostActivityResumed() {
    lifecyclePaused = false
    if (glSession != null && !glSessionRunning && !pausedByUser) {
      glResumeRequested = true
    }
  }

  // ── events ───────────────────────────────────────────────────────────────

  @Volatile private var lastCoverage = 0.0
  @Volatile private var lastVertexCount = 0

  /** Progress from the fusion worker (main thread, throttled by the worker).
   *  Carries the milestone-8 counters: acquired/fresh/submitted/integrated/
   *  dropped/failed, queue latency, voxel state, per-stage timings. */
  override fun onProgress(
      coverage: Double,
      vertexCount: Int,
      frameMsAvg: Float,
      frameMsMax: Float,
  ) {
    lastCoverage = coverage
    lastVertexCount = vertexCount
    frameCount++
    val c = fusion.counters
    val st = fusion.sessionStats
    eventSink?.success(
        mapOf(
            "coverage" to coverage,
            "frameCount" to frameCount,
            "vertexCount" to vertexCount,
            "frameMsAvg" to frameMsAvg.toDouble(),
            "frameMsMax" to frameMsMax.toDouble(),
            "acquired" to c.acquired.get(),
            "fresh" to c.fresh.get(),
            "staleSkipped" to c.staleSkipped.get(),
            "stalePairSkipped" to c.stalePairSkipped.get(),
            "submitted" to c.submitted.get(),
            "integrated" to c.integrated.get(),
            "droppedQueueFull" to c.droppedQueueFull.get(),
            "droppedNoBuffer" to c.droppedNoBuffer.get(),
            "failedFrames" to c.failedFrames.get(),
            "queueLatencyMs" to c.queueLatencyAvgMs.get() / 100.0,
            "acquireMs" to c.acquireMsAvg.get() / 100.0,
            "copyMs" to c.copyMsAvg.get() / 100.0,
            "recordMs" to c.recordMsAvg.get() / 100.0,
            "depthIntervalMs" to c.depthIntervalMsAvg.get() / 100.0,
            "voxels" to vertexCount,
            // Hard-voxel-cap visibility: fill level 0..1 and whether the cap
            // refused a NEW voxel. Read from the worker-published volatiles.
            "voxelFill" to fusion.lastVoxelFill,
            "voxelCapReached" to fusion.lastVoxelCapReached,
            // Spatial coverage — which directions around the scan have been
            // observed (scores RELATIVE to the scan itself, not % of the room)
            // plus where the camera points, so the HUD can draw gaps relative
            // to the user. Read from the worker-published volatile snapshots.
            "sectorCoverage" to fusion.lastSpatialCoverage.sectors.map { it.toDouble() },
            "floorCoverage" to fusion.lastSpatialCoverage.floor.toDouble(),
            "ceilingCoverage" to fusion.lastSpatialCoverage.ceiling.toDouble(),
            "cameraYawDeg" to fusion.lastCameraYawDeg,
            // Live session-quality stats — read from the SAME SessionStats the
            // finish diagnostics serialize as "sessionStats", so the HUD and
            // the persisted report can never disagree.
            "sessionDurationMs" to st.durationMs,
            "sessionTrackingMs" to st.trackingMs,
            "trackingLostTransitions" to st.trackingLostTransitions,
            "sessionDepthMs" to st.depthMs,
            "freshDepthFrames" to st.freshDepthFrames,
        )
    )
  }

  /**
   * The native values ACTUALLY applied by `start` (mode, voxel, depth range,
   * recording) — surfaced once, right after start, so the HUD shows the truth
   * about the session configuration instead of trusting the request.
   */
  fun onAppliedConfig(summary: String) {
    mainHandler.post {
      eventSink?.success(
          mapOf(
              "coverage" to lastCoverage,
              "frameCount" to frameCount,
              "vertexCount" to lastVertexCount,
              "appliedConfig" to summary,
          )
      )
    }
  }

  /**
   * Human-readable capture state (AR session/tracking/depth) for the HUD, plus
   * the typed [CaptureState] name the Dart chip prefers (null when a caller
   * has no typed state — the Dart side then falls back to the string).
   */
  fun emitStatus(status: String, state: String? = null) {
    mainHandler.post {
      eventSink?.success(
          mapOf(
              "coverage" to lastCoverage,
              "frameCount" to frameCount,
              "vertexCount" to lastVertexCount,
              "status" to status,
              "state" to state,
          )
      )
    }
  }

  /**
   * Loop closure detected (GL thread → main): the camera physically returned
   * to its start after a full orbit, and the tracker measured how far ARCore's
   * world thinks the two spots are apart — the seam offset the de-drift pass
   * can fuse. Told to the HUD once, live, and shipped in finish()'s payload.
   */
  fun onLoopClosed(driftMeters: Float, pathMeters: Float) {
    mainHandler.post {
      eventSink?.success(
          mapOf(
              "coverage" to lastCoverage,
              "frameCount" to frameCount,
              "vertexCount" to lastVertexCount,
              "loopClosed" to true,
              "driftMeters" to driftMeters.toDouble(),
              "pathMeters" to pathMeters.toDouble(),
          )
      )
    }
  }

  fun emitError(message: String) {
    Log.w("StructuraCapture", message)
    emitStatus(message, CaptureState.ERROR)
  }

  override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
    eventSink = events
  }

  override fun onCancel(arguments: Any?) {
    eventSink = null
  }

  // ── wire format ──────────────────────────────────────────────────────────

  companion object {
    /** Finish watchdog: a stuck GL worker must fail the request, not hang Dart. */
    const val FINISH_TIMEOUT_MS = 60_000L

    // STM1/STC1 encoders moved to [StmCodec] (same layout — see Recording.kt)
    // so the fusion engine, self-test and JVM tests share the production wire
    // format without loading Flutter classes.
  }
}
