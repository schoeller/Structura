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
        liveSnapshotFrames = settings.liveSnapshotFrames,
        distanceWeightEnabled = settings.distanceWeightEnabled,
        distanceWeightStartMeters = settings.distanceWeightStartMeters,
        distanceWeightEndMeters = settings.distanceWeightEndMeters,
        distanceWeightFloor = settings.distanceWeightFloor,
        integrationMode = IntegrationMode.VOXEL_CENTER,
    )
  }
}

/**
 * Pure builder for the settings a `start` request applies — named preset +
 * explicit per-field Dart overrides + the [FlatWallsSettings] experiment.
 * voxelSize/minDepth/maxDepth arrive UNTRUSTED from Dart, and the `require`s
 * are the validation: a bad number throws [IllegalArgumentException] HERE
 * with the message the plugin answers as the typed `invalid-settings` error —
 * BEFORE any capture state is touched, so a rejected start can neither crash
 * the platform thread mid-start nor tear down the live capture. The three
 * caller-supplied numbers get explicit finite checks first ([CaptureSettings]
 * accepts +Infinity as "positive" — an infinite voxel is exactly the kind of
 * number that must never reach the native integration). [distanceWeight]
 * (null = argument absent — older Dart callers) overrides the preset's
 * [CaptureSettings.distanceWeightEnabled] for this scan — the weight ships
 * ON, so `false` is the switch that restores the historical full-weight
 * integration. Pure and JVM-tested ([StartSettingsTest]); the plugin's
 * `start` calls this first.
 */
internal object StartSettings {
  fun build(
    mode: String,
    voxelSize: Float?,
    minDepth: Float?,
    maxDepth: Float?,
    flatWalls: Boolean?,
    distanceWeight: Boolean?,
  ): CaptureSettings {
    if (voxelSize != null && !voxelSize.isFinite()) {
      throw IllegalArgumentException("voxelSize must be a finite number")
    }
    if (minDepth != null && !minDepth.isFinite()) {
      throw IllegalArgumentException("minDepth must be a finite number")
    }
    if (maxDepth != null && !maxDepth.isFinite()) {
      throw IllegalArgumentException("maxDepth must be a finite number")
    }
    val preset = CaptureSettings.forMode(mode)
    return FlatWallsSettings.apply(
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
            liveSnapshotFrames = preset.liveSnapshotFrames,
            distanceWeightEnabled = distanceWeight ?: preset.distanceWeightEnabled,
            distanceWeightStartMeters = preset.distanceWeightStartMeters,
            distanceWeightEndMeters = preset.distanceWeightEndMeters,
            distanceWeightFloor = preset.distanceWeightFloor,
            integrationMode = preset.integrationMode,
        ))
  }
}

/**
 * Pure holder for the `setLiveSurfacePreview` switch — the whole-camera-view
 * surface preview ([ArDepthRenderer.drawWorldPoints]). Default TRUE: the
 * feature is on unless the user switches it off. [resetForNewStart] is what
 * the plugin's `start` runs (a new capture never inherits a stale flag; the
 * Dart side re-sends the persisted choice right after start returns, so the
 * default shows only for the instants in between). @Volatile: written on the
 * platform thread, read by the GL thread every frame. JVM-tested
 * ([LiveSurfacePreviewTest]) — the plugin itself needs an Activity.
 */
internal class LiveSurfacePreviewFlag {
  @Volatile private var value = true

  /** The GL thread's per-frame read: draw the world-point pass? */
  val enabled: Boolean get() = value

  /** The `setLiveSurfacePreview` channel method's write side. */
  fun set(enabled: Boolean) {
    value = enabled
  }

  /** A new start re-arms the default: ON unless Dart re-sends otherwise. */
  fun resetForNewStart() {
    value = true
  }

  companion object {
    /** Channel method name — the Dart side must spell it identically. */
    const val METHOD = "setLiveSurfacePreview"

    /** The boolean argument key of [METHOD]. */
    const val ARG_ENABLED = "enabled"

    /**
     * Strict parse of the method's single argument: anything but a Boolean
     * is null — the plugin answers `invalid-argument` and leaves the flag
     * unchanged (a malformed toggle must not flip the preview).
     */
    fun parseArgument(raw: Any?): Boolean? = raw as? Boolean
  }
}

/**
 * The pure builder behind the plugin's throttled progress event — extracted
 * verbatim from [StructuraCapturePlugin.onProgress] so the LIVE VECTORIZE
 * additions and their flag-OFF behaviour are JVM-testable: with
 * [liveExtras] null the map is byte-for-byte the historical progress event
 * (same keys, types and insertion order — StandardMessageCodec encodes maps
 * by iteration order); with it non-null the five live keys ride along.
 */
internal object ProgressEventBuilder {
  fun build(
      coverage: Double,
      frameCount: Int,
      vertexCount: Int,
      frameMsAvg: Float,
      frameMsMax: Float,
      counters: FusionCounters,
      stats: SessionStats,
      voxelFill: Double,
      voxelCapReached: Boolean,
      spatial: SpatialCoverage,
      cameraYawDeg: Double,
      // Mini-map payloads, defaulted empty for tests; the plugin always
      // passes the worker-published volatiles.
      walkPathXZ: DoubleArray = DoubleArray(0),
      gridExtentMeters: DoubleArray = DoubleArray(0),
      liveExtras: Map<String, Any>? = null,
  ): Map<String, Any?> {
    val c = counters
    val map = linkedMapOf<String, Any?>(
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
        "voxelFill" to voxelFill,
        "voxelCapReached" to voxelCapReached,
        // Spatial coverage — which directions around the scan have been
        // observed (scores RELATIVE to the scan itself, not % of the room)
        // plus where the camera points, so the HUD can draw gaps relative
        // to the user. Read from the worker-published volatile snapshots.
        "sectorCoverage" to spatial.sectors.map { it.toDouble() },
        "floorCoverage" to spatial.floor.toDouble(),
        "ceilingCoverage" to spatial.ceiling.toDouble(),
        "cameraYawDeg" to cameraYawDeg,
        // Live session-quality stats — read from the SAME SessionStats the
        // finish diagnostics serialize as "sessionStats", so the HUD and
        // the persisted report can never disagree.
        "sessionDurationMs" to stats.durationMs,
        "sessionTrackingMs" to stats.trackingMs,
        "trackingLostTransitions" to stats.trackingLostTransitions,
        "sessionDepthMs" to stats.depthMs,
        "freshDepthFrames" to stats.freshDepthFrames,
        // Mini-map data — the walked path (XZ pairs, world metres, origin at
        // the session start, 5 cm cadence) and the fused grid's bounds
        // (world metres). Empty arrays while there is nothing to draw.
        "walkPathXZ" to walkPathXZ.toList(),
        "gridExtentMeters" to gridExtentMeters.toList(),
    )
    if (liveExtras != null) map.putAll(liveExtras)
    return map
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

  /**
   * LIVE VECTORIZE (flag ON only) — invoked on the fusion worker every
   * [ScanFusion.liveSnapshotFrames] integrated frames with the decimated
   * snapshot and the latest planes. Hops to the main thread and sends ONE
   * progress event — the SAME map [onProgress] builds, plus the live keys:
   * the tracked-feature snapshot ([featurePoints]) and the camera pose from
   * the GL-thread scene snapshot ride along. Fire-and-forget at the snapshot
   * cadence: nothing is queued and nothing is dropped here; Dart skips stale
   * `liveSeq` values.
   */
  private val liveSnapshotSink: ScanFusion.LiveSnapshotListener =
      object : ScanFusion.LiveSnapshotListener {
    override fun onLiveSnapshot(
        liveSeq: Int,
        points: ByteArray,
        pointCount: Int,
        planes: List<Map<String, Double>>,
    ) {
      mainHandler.post {
        // The GL-thread immutable snapshots are read wholesale here: the
        // feature points (float32 XYZ triples) and the camera pose carried
        // beside the planes they were published with.
        val features = featurePoints
        val featureCount = features.size / 3
        val scene = liveScene
        emitProgress(
            lastCoverage, fusion.avgIntegrateMs, fusion.maxIntegrateMs,
            LiveVectorizeCodec.liveExtras(
                liveSeq, points, pointCount, planes,
                featureCount = featureCount,
                featureBytes = FeaturePointCloud.xyzFloat32Bytes(features),
                cameraPosition = scene.cameraPosition?.toList(),
                cameraForward = scene.cameraForward?.toList()))
      }
    }
  }

  val fusion = ScanFusion().apply {
    setProgressListener(this@StructuraCapturePlugin)
    setLiveSnapshotListener(liveSnapshotSink)
    // The GL thread publishes tracked planes here; the fusion worker reads
    // them through the provider seam when it builds a live event.
    livePlanesProvider = { this@StructuraCapturePlugin.livePlanes }
  }

  // ── LIVE VECTORIZE state (flag-gated; all defaults keep the flag OFF) ────

  /**
   * The `liveVectorize` start argument (default false). When false NOTHING
   * changes: no live keys are ever added to any event, the worker never
   * builds live payloads, and the GL thread never collects planes — the
   * event stream is byte-for-byte identical to today's.
   */
  @Volatile var liveVectorize: Boolean = false
    private set

  /**
   * The GL-thread's latest LIVE scene snapshot: the currently TRACKING ARCore
   * planes and the camera pose at the SAME instant, collected on the GL
   * thread (which alone may touch the session) once per snapshot cadence and
   * read by the fusion worker (planes, via [ScanFusion.livePlanesProvider])
   * and the main thread (camera, when it builds a live event). Replaced
   * WHOLESALE — never mutated in place — so a volatile read always sees one
   * coherent snapshot. Cleared by [start] so a new scan never inherits the
   * previous session's planes or camera.
   */
  @Volatile var liveScene: LiveSceneSnapshot = LiveSceneSnapshot(emptyList())
    private set

  /** The planes of the latest [liveScene] — the worker-facing projection. */
  val livePlanes: List<LivePlane> get() = liveScene.planes

  /** GL thread (only): publish a fresh live scene snapshot, wholesale. */
  fun publishLiveScene(snapshot: LiveSceneSnapshot) {
    liveScene = snapshot
  }

  /**
   * The latest ROBUST tracked-feature-point snapshot (the ARCore point-cloud
   * parity of ARKit's rawFeaturePoints): float32 XYZ world-space triples,
   * robust mean per tracked id (≥5 samples, 2σ outlier rejection, ≤100 FIFO
   * samples per id, ≤8192 exported points — see [FeaturePointCloud]).
   * Published WHOLESALE by the GL thread; count = size / 3. Cleared by
   * [start] and by the renderer's session open/close.
   */
  @Volatile var featurePoints: FloatArray = FloatArray(0)
    private set

  /** GL thread (only): publish a fresh feature-point snapshot, wholesale. */
  fun publishFeaturePoints(xyz: FloatArray) {
    featurePoints = xyz
  }

  // ── LIVE VECTORIZE overlay (Phase 3 GOAL A) ──────────────────────────────

  /**
   * The latest provisional-object overlay snapshot, published by Dart through
   * the `setLiveOverlay` channel method. ONE @Volatile field, replaced
   * WHOLESALE on the platform thread — the GL thread
   * ([ArDepthRenderer.drawLiveOverlay]) reads it every frame and re-uploads
   * only when the reference changes; a read always sees one coherent
   * immutable snapshot. Null = nothing to draw (also the state after every
   * clear: session close, cancel, new start, pause).
   */
  @Volatile var liveOverlay: LiveOverlayObjects? = null
    private set

  // ── world-point preview (whole camera view; default ON) ──────────────────

  /**
   * The world-point preview flag (`setLiveSurfacePreview`): default TRUE,
   * reset by every `start`, written by the Details-panel switch through the
   * channel. The GL thread reads it each frame before the overlay pass.
   */
  private val liveSurfacePreviewFlag = LiveSurfacePreviewFlag()

  /** The GL thread's per-frame read: draw the whole-view point pass? */
  val liveSurfacePreview: Boolean get() = liveSurfacePreviewFlag.enabled

  /**
   * The point-occlusion flag (`setPointOcclusion`): default FALSE, reset by
   * every `start`, written by the Details-panel switch through the channel.
   * The GL thread reads it each frame (the world-point pass and the depth
   * copy) — with it false neither touches the occlusion texture.
   */
  private val pointOcclusionFlag = PointOcclusionFlag()

  /** The GL thread's per-frame read: fade points behind nearer live depth? */
  val pointOcclusion: Boolean get() = pointOcclusionFlag.enabled

  /**
   * The camera-image flag (`setShowCamera`): default FALSE — the capture view
   * starts as one neutral dark grey — reset by every `start`, written by the
   * Details-panel switch through the channel. The GL thread reads it each
   * frame in the background pass.
   */
  private val showCameraFlag = ShowCameraFlag()

  /** The GL thread's per-frame read: draw the camera image, or clear? */
  val showCamera: Boolean get() = showCameraFlag.enabled

  /**
   * `setLiveOverlay` — the Phase 3 channel contract: Dart hands the renderer
   * each provisional object's closed outline in the scan world frame, its
   * class code and its confidence-derived alpha. Validation is strict and
   * typed: any malformed payload answers `invalid-overlay` and leaves the
   * currently drawn overlay UNCHANGED. An empty payload (points empty or all
   * counts zero) is valid and clears. Publishing is wholesale and immediate —
   * the method returns success as soon as the snapshot is in place; the GL
   * thread picks it up on its next frame (well inside the accepted 1–2 s
   * overlay lag).
   */
  private fun setLiveOverlay(call: MethodCall, result: MethodChannel.Result) {
    val snapshot = try {
      LiveOverlayCodec.parse(
          points = call.argument<Any>("points") as? FloatArray,
          counts = call.argument<Any>("counts") as? IntArray,
          classCodes = call.argument<Any>("classCodes") as? IntArray,
          alphas = call.argument<Any>("alphas") as? FloatArray,
      )
    } catch (e: LiveOverlayCodec.InvalidOverlay) {
      result.error(LiveOverlayCodec.ERROR_INVALID, e.message, null)
      return
    }
    liveOverlay = snapshot
    result.success(null)
  }

  /**
   * Clear the overlay — called on every session close / cancel / new start /
   * pause (renderer close/pause/open paths and [start]) so a new or suspended
   * session never inherits provisional objects of the previous one.
   */
  fun clearLiveOverlay() {
    liveOverlay = null
  }

  /**
   * `setLiveSurfacePreview` — the Details-panel switch for the whole-camera-
   * view surface preview: draw the scanned snapshot as room-anchored points
   * over the camera image ([ArDepthRenderer.drawWorldPoints]). Strict and
   * typed like `setLiveOverlay`: a non-boolean argument answers
   * `invalid-argument` and leaves the flag UNCHANGED. The write is visible to
   * the GL thread's next frame (volatile) — no session churn, no events.
   */
  private fun setLiveSurfacePreview(call: MethodCall, result: MethodChannel.Result) {
    val enabled = LiveSurfacePreviewFlag.parseArgument(
        call.argument<Any>(LiveSurfacePreviewFlag.ARG_ENABLED))
    if (enabled == null) {
      result.error("invalid-argument",
          "${LiveSurfacePreviewFlag.METHOD} needs a boolean " +
              "'${LiveSurfacePreviewFlag.ARG_ENABLED}'.", null)
      return
    }
    liveSurfacePreviewFlag.set(enabled)
    result.success(null)
  }

  /**
   * `setPointOcclusion` — the Details-panel switch that fades scanned points
   * where the live depth shows a nearer real surface
   * ([ArDepthRenderer.drawWorldPoints]). Strict and typed like
   * `setLiveSurfacePreview`: a non-boolean argument answers `invalid-argument`
   * and leaves the flag UNCHANGED. The write is visible to the GL thread's
   * next frame (volatile) — no session churn, no events.
   */
  private fun setPointOcclusion(call: MethodCall, result: MethodChannel.Result) {
    val enabled = PointOcclusionFlag.parseArgument(
        call.argument<Any>(PointOcclusionFlag.ARG_ENABLED))
    if (enabled == null) {
      result.error("invalid-argument",
          "${PointOcclusionFlag.METHOD} needs a boolean " +
              "'${PointOcclusionFlag.ARG_ENABLED}'.", null)
      return
    }
    pointOcclusionFlag.set(enabled)
    result.success(null)
  }

  /**
   * `setShowCamera` — the Details-panel switch that shows or hides the live
   * camera image ([ArDepthRenderer.drawCameraBackground]; hidden shows ONE
   * neutral dark grey instead). Strict and typed like `setLiveSurfacePreview`:
   * a non-boolean argument answers `invalid-argument` and leaves the flag
   * UNCHANGED. The write is visible to the GL thread's next frame (volatile) —
   * no session churn, no events.
   */
  private fun setShowCamera(call: MethodCall, result: MethodChannel.Result) {
    val enabled = ShowCameraFlag.parseArgument(
        call.argument<Any>(ShowCameraFlag.ARG_ENABLED))
    if (enabled == null) {
      result.error("invalid-argument",
          "${ShowCameraFlag.METHOD} needs a boolean " +
              "'${ShowCameraFlag.ARG_ENABLED}'.", null)
      return
    }
    showCameraFlag.set(enabled)
    result.success(null)
  }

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

  /**
   * Who owns the current pause: set by `pause` and cleared ONLY by the
   * explicit user Resume (`resume` with `unpause: true` — see [ResumeGate]),
   * never by the argument-less probe. An explicit user pause must NEVER be
   * overridden by the Activity lifecycle (backgrounding pauses the session,
   * foregrounding must not auto-resume a session the user paused).
   */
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

  /** STR1 v6 second depth section: record the FULL depth image per frame
   *  (contract section 5, `recordFullDepth`, default false). The GL renderer
   *  reads this when it builds each packet. */
  @Volatile var recordFullDepth: Boolean = false
    private set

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
        val settingsError = start(
            mode,
            (call.argument<Any>("voxelSize") as? Number)?.toFloat(),
            (call.argument<Any>("minDepth") as? Number)?.toFloat(),
            (call.argument<Any>("maxDepth") as? Number)?.toFloat(),
            (call.argument<Any>("record") as? Boolean) ?: false,
            call.argument<String>("recordDir"),
            call.argument<Boolean>("flatWalls"),
            (call.argument<Any>("distanceWeight") as? Boolean),
            (call.argument<Any>("liveVectorize") as? Boolean) ?: false,
            (call.argument<Any>("recordFullDepth") as? Boolean) ?: false)
        // Untrusted start numbers are rejected BEFORE anything is torn down
        // or armed — typed, instead of a require-crash on this thread.
        if (settingsError != null) {
          result.error("invalid-settings", settingsError, null)
          return
        }
        result.success(null)
      }
      "pause" -> {
        pausedByUser = true
        glPauseRequested = true
        result.success(null)
      }
      "resume" -> {
        // Two jobs, separated by the optional `unpause` argument. WITHOUT it
        // the call is a pure PROBE of the Dart "Continue scanning" gate —
        // true only when a live checkpoint session exists AND the ARCore
        // session is actually open and running right now (a closed session
        // answers false, never a ghost continuation) — and it changes NO
        // state: Dart probes after every checkpoint, and a probe must not
        // un-pause a session the USER paused. Only the explicit user Resume
        // button sends `unpause: true`, and only that raises the unpause
        // request ([ResumeGate]).
        val decision = ResumeGate.decide(
            unpause = call.argument<Any>(ResumeGate.ARG_UNPAUSE) == true,
            hasSession = glSession != null,
            sessionRunning = glSessionRunning,
            lifecyclePaused = lifecyclePaused,
            continuable = checkpointLiveness.hasOpenSession() &&
                checkpointLiveness.canContinue(glSessionRunning),
        )
        if (decision.raiseUnpause) {
          glResumeRequested = true
          // The explicit user Resume is the ONLY writer that hands the pause
          // back: the lifecycle code reads this to decide who owns a pause.
          pausedByUser = false
        }
        result.success(decision.live)
      }
      "finish" -> finish(result)
      "checkpoint" -> checkpoint(result)
      "cancel" -> cancel(result)
      "setLiveOverlay" -> setLiveOverlay(call, result)
      "setLiveSurfacePreview" -> setLiveSurfacePreview(call, result)
      "setPointOcclusion" -> setPointOcclusion(call, result)
      "setShowCamera" -> setShowCamera(call, result)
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
   * [distanceWeight] (null = argument absent — older Dart callers) overrides
   * the far-depth weight's on/off for this scan ([StartSettings]): it ships
   * ON, so `false` integrates every pixel at full weight — exactly the
   * pre-weight behaviour. [liveVectorize] (Phase 2, default false) arms the
   * live plane-fit stream:
   * every [ScanFusion.liveSnapshotFrames] integrated frames the plugin sends
   * ONE progress event carrying the decimated snapshot points and the
   * currently tracked planes (see [ProgressEventBuilder]/[LiveVectorizeCodec]);
   * false keeps the event stream byte-for-byte identical to today's.
   *
   * Returns null on success, or the validation message for the typed
   * `invalid-settings` error — untrusted start numbers fail HERE, before any
   * capture state (flags, live capture, worker session) is touched.
   */
  private fun start(
    mode: String,
    voxelSize: Float?,
    minDepth: Float?,
    maxDepth: Float?,
    record: Boolean,
    recordDir: String?,
    flatWalls: Boolean? = null,
    distanceWeight: Boolean? = null,
    liveVectorize: Boolean = false,
    recordFullDepth: Boolean = false,
  ): String? {
    // VALIDATION FIRST: a bad voxelSize/minDepth/maxDepth must answer typed
    // and touch NOTHING — the old order tore down the live capture (and let
    // CaptureSettings' require throw on this thread) before validating.
    val settings = try {
      StartSettings.build(mode, voxelSize, minDepth, maxDepth, flatWalls, distanceWeight)
    } catch (e: IllegalArgumentException) {
      return e.message ?: "Invalid capture settings."
    }
    // STR1 v6 second depth section (contract section 5): default false, and a
    // new scan never inherits the previous session's choice.
    this.recordFullDepth = recordFullDepth
    // LIVE VECTORIZE arm/disarm FIRST: a new scan never inherits the previous
    // session's flag or planes. With the flag false NOTHING below (or in the
    // fusion/renderer) behaves differently — no live keys are ever sent.
    this.liveVectorize = liveVectorize
    fusion.liveVectorize = liveVectorize
    liveScene = LiveSceneSnapshot(emptyList())
    // A new scan starts with a clean overlay: no provisional objects of the
    // previous session may survive into the new camera view.
    liveOverlay = null
    // …nor stale tracked-feature points (the GL thread's accumulator is reset
    // when it opens the session; clear the published snapshot here too so no
    // event of the new scan can carry the old scan's points).
    featurePoints = FloatArray(0)
    // …and the world-point preview re-arms at its default ON: the Dart side
    // re-sends the user's persisted choice right after this start returns.
    liveSurfacePreviewFlag.resetForNewStart()
    // …and the point occlusion re-arms at its default OFF, the same way.
    pointOcclusionFlag.resetForNewStart()
    // …and the camera image re-arms at its default HIDDEN, the same way.
    showCameraFlag.resetForNewStart()
    if (liveVectorize) {
      Log.i("StructuraCapture",
          "liveVectorize enabled — live plane fit snapshots every " +
              "${ScanFusion.liveSnapshotFrames} integrated frames " +
              "(≤${LiveVectorizeCodec.livePointBudget} points, " +
              "≤${LiveVectorizeCodec.maxLivePlanes} planes).")
    }
    // A fresh start SUPERSEDES a LIVE capture — but an IDLE engine (no open
    // session, nothing in flight — the common case) must NOT go through the
    // cancel mechanics: raising `cancelRequested` made the GL thread post a
    // fusion.reset() that landed on the worker FIFO AFTER the configure and
    // beginRecording queued below, so the reset closed the brand-new
    // recording (an empty "complete" file) and dropped the new generation's
    // first packets. An idle start queues its configure/beginRecording
    // directly (configure aborts any stale writer first). When something IS
    // live, [cancelCaptureInternals] performs the teardown — and its worker
    // reset is queued THERE, FIFO ahead of the configure/beginRecording, so
    // it can never touch the new session's recording.
    if (hasLiveCapture()) {
      cancelCaptureInternals()
    } else {
      // No session and nothing in flight: the start below re-arms the flag.
      glStartRequested = false
    }
    // The named preset is the single source of the numbers (room / object /
    // outdoor — see CaptureSettings.forMode); explicit Dart overrides win
    // per field on top of it. Every other field is inherited from the preset
    // verbatim — when a preset changes more than voxel/depth, live capture
    // must apply exactly what the preset says. (Built and validated above,
    // before any state was touched.)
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
    return null
  }

  /**
   * Is a capture actually alive right now — an ARCore session the GL thread
   * holds (running, paused, or mid-open) or an unsettled finish/checkpoint
   * whose extraction is still running on the worker? Only a live capture
   * needs the cancel mechanics on a superseding start; an idle engine must
   * start clean, without a cancel whose GL-side reset would land after the
   * new session's own queued configure/beginRecording.
   */
  private fun hasLiveCapture(): Boolean =
      glSession != null || glSessionRunning || finishSlot.unsettled() != null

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
    // The worker-side teardown is queued HERE — FIFO AHEAD of anything this
    // thread queues next (a superseding start's configure/beginRecording).
    // The GL thread used to post this reset when it consumed the cancel flag,
    // i.e. AFTER the new session's writer had already opened — closing the
    // recording the start had just created. Queued here, the reset can only
    // ever tear down the OLD session's state.
    fusion.reset()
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
   * The pure decision behind the `resume` channel method. The method serves
   * two callers that must not share side effects: Dart probes the
   * "Continue scanning" gate after every checkpoint (no argument), and the
   * user's Resume button un-pauses a session the user paused
   * (`unpause: true`). [decide] answers what the probe reports and whether
   * the call is allowed to raise the unpause request — a probe never is, so
   * a user pause survives any number of probes. The unpause request is
   * raised ONLY for an actually-paused session: a running session must not
   * be touched (a redundant resume would re-anchor the session stats), and
   * a lifecycle-paused session belongs to the Activity lifecycle, which
   * un-pauses it on foreground itself. Pure and JVM-tested
   * ([CheckpointSessionTest]) — the plugin itself needs an Activity.
   */
  object ResumeGate {
    /** The optional boolean argument key of the `resume` method. */
    const val ARG_UNPAUSE = "unpause"

    /** What one `resume` call answers and whether it may un-pause. */
    class Decision(val live: Boolean, val raiseUnpause: Boolean)

    fun decide(
        unpause: Boolean,
        hasSession: Boolean,
        sessionRunning: Boolean,
        lifecyclePaused: Boolean,
        /** A live checkpoint session the user could continue. */
        continuable: Boolean,
    ): Decision {
      val live = hasSession && continuable
      val raiseUnpause = unpause && !live && hasSession && !sessionRunning &&
            !lifecyclePaused
      return Decision(live, raiseUnpause)
    }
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
    val watchdog = Runnable {
      // Failing the Dart request alone used to leave the ARCore session
      // open with the camera running behind a worker that never answers.
      // Only a watchdog that actually settled the request tears the
      // capture down — the request may have settled on the worker thread
      // while this runnable was already leaving the queue.
      if (req.fail("finish-timeout",
          "Native fusion did not complete within ${FINISH_TIMEOUT_MS / 1000}s.")) {
        // The same path as `cancel`: the GL thread closes the session on
        // its next frame (cancelRequested), and the recording abort and
        // worker reset queue behind the wedged work, to run if it ever
        // drains. Queued work that settles later finds its request already
        // settled and its session already closed — both are no-ops there.
        cancelCaptureInternals()
      }
    }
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
        distanceWeightEnabled = (call.argument<Any>("distanceWeightEnabled") as? Boolean),
        distanceWeightStartMeters = (call.argument<Any>("distanceWeightStartMeters") as? Number)?.toFloat(),
        distanceWeightEndMeters = (call.argument<Any>("distanceWeightEndMeters") as? Number)?.toFloat(),
        distanceWeightFloor = (call.argument<Any>("distanceWeightFloor") as? Number)?.toFloat(),
        rejectStalePoseDepthPairs = (call.argument<Any>("rejectStalePoseDepthPairs") as? Boolean),
        // Contract section 5, D-6: the replay-side confidence-mode and voxel-cap
        // overrides. An invalid value is REFUSED here with a typed error —
        // never guessed.
        confidenceMode = (call.argument<String>("confidenceMode"))?.let { mode ->
          try {
            ConfidenceMode.valueOf(mode)
          } catch (e: IllegalArgumentException) {
            result.error("replay-failed", "unknown confidenceMode: $mode (use HARD or SOFT)", null)
            return
          }
        },
        voxelCap = (call.argument<Any>("voxelCap") as? Number)?.toInt()?.let { cap ->
          if (cap <= 0) {
            result.error("replay-failed", "voxelCap must be an integer above 0: $cap", null)
            return
          }
          cap
        },
        poseCorrection = (call.argument<Any>("poseCorrection") as? Boolean),
    )
    Thread {
      val reply: Map<String, Any> = try {
        val source = RecordingReader.open(path, RecordingReader.ReadMode.STRICT)
        val report: String
        val mesh: ByteArray
        val cloud: ByteArray
        source.use { src ->
          // The recording's header JSON (v6) is the DEFAULT for the three
          // contract keys; an explicit replay argument (above) wins over it.
          // F-2: a header whose voxelCap/confidenceMode the argument path
          // would refuse is refused here with the SAME typed error, before
          // any frame integrates.
          val effectiveOverrides = try {
            overrides.withHeaderDefaults(src.header)
          } catch (e: ReplayHeaderRefused) {
            mainHandler.post { result.error("replay-failed", e.message, null) }
            return@Thread
          }
          val outcome = FusionReplay.replaySequential(src, effectiveOverrides)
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
        val depthSupported = try {
          s.isDepthModeSupported(Config.DepthMode.AUTOMATIC)
        } finally {
          // One-shot probe session: closed on EVERY path out of the query —
          // a throw here used to leak it.
          try { s.close() } catch (_: Throwable) {}
        }
        // ToF presence is not directly exposed; AUTOMATIC uses ToF where present and
        // falls back to depth-from-motion. ARCore doesn't let us distinguish the two
        // at query time, so the honest label is depth-from-motion until capture
        // refines it from depth-confidence data.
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
    @Volatile var featurePointCount: Int = 0
      private set
    @Volatile var featurePointsBlob: ByteArray? = null
      private set
    @Volatile var recordingPath: String? = null
    @Volatile private var settled = false
    val isSettled: Boolean get() = settled
    var onComplete: ((Map<String, Any>) -> Unit)? = null
    var onFail: ((String, String) -> Unit)? = null
    var onFirstSettle: (() -> Unit)? = null

    /**
     * [featurePointCount]/[featurePoints] carry the robust tracked-feature
     * snapshot the GL thread captured when it consumed the request (float32
     * LE XYZ bytes; the ARCore point-cloud parity of ARKit's rawFeaturePoints).
     * When there are none, both keys are ABSENT from the result map.
     */
    fun complete(
      mesh: ByteArray,
      cloud: ByteArray,
      planes: String?,
      loop: String?,
      diagnostics: String? = null,
      featurePointCount: Int = 0,
      featurePoints: ByteArray? = null,
    ) {
      if (!beginSettle()) return
      meshBlob = mesh
      cloudBlob = cloud
      planesJson = planes
      loopJson = loop
      diagnosticsJson = diagnostics
      this.featurePointCount = featurePointCount
      featurePointsBlob = featurePoints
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
      if (featurePoints != null && featurePointCount > 0) {
        out["featurePointCount"] = featurePointCount
        out["featurePoints"] = featurePoints
      }
      onComplete?.invoke(out)
      latch.countDown()
    }

    /**
     * Typed failure: the Dart side maps [code] to a [CaptureFailure]-class error.
     * Returns true when THIS call settled the request, false when it had
     * already settled (success, failure or watchdog) — the watchdog uses the
     * answer to tear the capture down only for a request it failed itself.
     */
    fun fail(code: String, message: String): Boolean {
      if (!beginSettle()) return false
      onFail?.invoke(code, message)
      latch.countDown()
      return true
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
    // Lifecycle race: the activity may have paused WHILE the open was in
    // flight — onHostActivityPaused saw no running session then and could
    // not request a pause. Honour the recorded lifecycle state HERE, at the
    // ack: the renderer consumes the pause on its next frame, so the camera
    // never keeps running with the app in the background. An explicit user
    // pause is recorded separately (pausedByUser) and wins.
    if (lifecyclePaused && !pausedByUser) glPauseRequested = true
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
   * overridden. [lifecyclePaused] is recorded REGARDLESS of the session's
   * state at this instant: a session whose open ack lands later honours it
   * (see [glAckSessionOpened]), so the camera cannot keep running with the
   * app in the background.
   */
  fun onHostActivityPaused() {
    lifecyclePaused = true
    if (glSessionRunning && !pausedByUser) glPauseRequested = true
  }

  /**
   * The app was foregrounded: request resume ONLY when the lifecycle owns
   * the pause. A user pause stands (Done/Discard/cancel keep working). A
   * lifecycle pause that was armed but never consumed while backgrounded
   * (the open-ack race) is dropped — it must not pause a session the user
   * can see again.
   */
  fun onHostActivityResumed() {
    lifecyclePaused = false
    if (!pausedByUser) glPauseRequested = false
    if (glSession != null && !glSessionRunning && !pausedByUser) {
      glResumeRequested = true
    }
  }

  // ── events ───────────────────────────────────────────────────────────────

  @Volatile private var lastCoverage = 0.0
  @Volatile private var lastVertexCount = 0

  /** Progress from the fusion worker (main thread, throttled by the worker).
   *  Carries the milestone-8 counters: acquired/fresh/submitted/integrated/
   *  dropped/failed, queue latency, voxel state, per-stage timings. The map
   *  itself is built by the pure [ProgressEventBuilder] — the historical
   *  keys in their historical order, then the `walkPathXZ`/`gridExtentMeters`
   *  mini-map keys appended; with the `liveVectorize` flag OFF no `live*`
   *  keys are ever added. */
  override fun onProgress(
      coverage: Double,
      vertexCount: Int,
      frameMsAvg: Float,
      frameMsMax: Float,
  ) {
    lastCoverage = coverage
    lastVertexCount = vertexCount
    emitProgress(coverage, frameMsAvg, frameMsMax, liveExtras = null)
  }

  /**
   * Build and send ONE progress event — the shared throttle path for the
   * regular 36-frame progress cadence ([onProgress]) and, flag ON only, the
   * live-snapshot cadence ([liveSnapshotSink]). [liveExtras] is null on the
   * regular path: no live keys are ever added there.
   */
  private fun emitProgress(
      coverage: Double,
      frameMsAvg: Float,
      frameMsMax: Float,
      liveExtras: Map<String, Any>?,
  ) {
    frameCount++
    eventSink?.success(ProgressEventBuilder.build(
        coverage, frameCount, lastVertexCount, frameMsAvg, frameMsMax,
        fusion.counters, fusion.sessionStats,
        fusion.lastVoxelFill, fusion.lastVoxelCapReached,
        fusion.lastSpatialCoverage, fusion.lastCameraYawDeg,
        fusion.lastWalkPathXZ, fusion.lastGridExtentMeters,
        liveExtras))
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
