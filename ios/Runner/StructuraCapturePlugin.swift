import Foundation
import Flutter
import ARKit
import simd
import UIKit

/// iOS capture bridge — ARKit LiDAR Scene Reconstruction.
///
/// Implements the `structura/capture` MethodChannel + `structura/capture/events`
/// EventChannel that lib/capture/capture_channel.dart talks to. Depth mesh comes
/// from `ARMeshAnchor`s (requires a LiDAR device); on finish() we fuse them into:
///   • an STM1 mesh blob — world-space positions + normals + per-vertex colors
///     sampled from the camera image,
///   • an STC1 point-cloud blob — world-space points from `sceneDepth`, colored,
///     with per-point confidence,
/// both decoded by the Dart `MeshCodec` and then cleaned by `ScanProcessor`.
///
/// Wiring: register in AppDelegate AFTER super.application(...) launches (the
/// window/root FlutterViewController only exist then):
///   if #available(iOS 13.4, *) {
///     StructuraCapturePlugin.register(with: registrar(forPlugin: "StructuraCapturePlugin")!)
///   }
@available(iOS 13.4, *)
final class StructuraCapturePlugin: NSObject, FlutterPlugin, ARSessionDelegate {

  private var eventSink: FlutterEventSink?
  private var session: ARSession?
  private var meshAnchors: [UUID: ARMeshAnchor] = [:]
  private var frameCount = 0

  /// The most recent `session(_:didUpdate:)` frame's `isTrackingNormally`
  /// verdict — the GEOMETRY gate the anchor callbacks (which carry no frame)
  /// consult: anchors received while tracking is `.limited` are refused, so
  /// the scan never contains geometry posed by tracking ARKit itself
  /// distrusts (Android parity — ArDepthRenderer.copyDepth refuses to copy
  /// depth unless `TrackingState.TRACKING`, for the same reason). ARSession
  /// delegate callbacks arrive serialized on the session's delegate queue,
  /// so the write in the frame callback and the reads here need no lock.
  private var lastFrameTrackingNormal = false

  /// Mirror of the ARSession's real running state: true from start/run until
  /// pause/interruption/teardown. Honest gate behind the Dart `resume()`
  /// probe (Android mirrors the same thing with its GL-thread acks).
  private var sessionRunning = false

  /// The host app was backgrounded (didEnterBackground seen, foreground not
  /// yet). ARKit interrupts the session by itself; `resume()` must answer
  /// false while this is set so "Continue scanning" never pretends a
  /// lifecycle-suspended session is live.
  private var lifecyclePaused = false

  /// A checkpoint was accepted and its session is still continuable: set by
  /// `checkpoint`, cleared by finish/cancel (and by a fresh start). The other
  /// half of the honest `resume()` answer.
  private var checkpointLive = false

  /// The USER pressed pause (the `pause` method). Mirrors the ordinary
  /// pause/resume lifecycle only; it is NOT the gate for the `resume()` answer
  /// (that is `checkpointLive`/`sessionRunning`/`lifecyclePaused`). Reset by
  /// start and by every close path (tearDownSession).
  private var userPaused = false

  /// Serial background queue for the finish/checkpoint result encoding: the
  /// mesh fusion + STM1 encode run off the main thread, and a SERIAL queue
  /// keeps two overlapping finish/checkpoint calls from interleaving (their
  /// results are delivered in call order). Everything a job reads is a
  /// value-type snapshot taken on the main thread first (see snapshotForResult).
  private let encodeQueue = DispatchQueue(label: "structura.capture.encode",
                                          qos: .userInitiated)

  /// Session-quality accumulator (durationMs/trackingMs/trackingLostTransitions/
  /// depthMs/freshDepthFrames — Android SessionStats parity). Serialized into
  /// the finish/checkpoint `diagnostics` JSON. See SessionStats.swift.
  private var sessionStats = SessionStats()

  // ── frame recording (Android RecordingWriter parity, see FrameRecorder.swift)
  /// The OPEN STR1 recording for this session; nil when recording is off,
  /// could not be opened, or was already closed/aborted. Main-thread only
  /// (ARSession delegate queue + Flutter method channel are both main).
  private var frameRecorder: FrameRecorder?
  /// True when a recorder was created for THIS start — the diagnostics
  /// `recording` key then carries the stats object instead of null
  /// (Android `recordingRequested` parity).
  private var recordingApplied = false
  /// Stats json captured when the recorder closed/aborted (an open recorder
  /// is read live in the diagnostics). Nil when this session never recorded.
  private var recordingStatsJson: String?
  /// The closed `frames.str1` path when a finish closed a HEALTHY recording
  /// (checkpoint deliberately never closes it, like Android).
  private var recordingFinalPath: String?
  /// Throttle gate: ARFrame.timestamp (nanos) of the last RECORDED frame —
  /// at most 10 recorded frames per second.
  private var lastRecordedTimestampNanos: Int64 = 0
  /// 1-based packet ids inside the recording (the Android reader treats a
  /// stored 0 as absent and substitutes the frame position).
  private var recordingFrameSeq = 0
  // ── `start` arguments of contract section 5 (points-are-the-scan) ─────────
  /// `fusionVoxelSize` (metres): the voxel size of the on-device fusion.
  /// Default 0.01. The existing `voxelSize` argument is the live-fit size and
  /// stays unused by the fusion.
  private var fusionVoxelSize: Double = 0.01
  /// `voxelCap`: the most voxels the fusion keeps; new voxels are refused
  /// beyond it. Default 12,000,000.
  private var voxelCap: Int = 12_000_000
  /// `poseCorrection` (default true): estimate the floor per frame and fuse
  /// with the pose corrected to it (I-3).
  private var poseCorrection = true
  /// `recordSmoothedDepth` (default false): when true the recording carries
  /// the smoothed scene depth as a second depth section per frame, and the
  /// session config requests `.smoothedSceneDepth` frame semantics.
  private var recordSmoothedDepth = false
  /// The fusion (I-2, contract section 1): the fuser of THIS session and the
  /// serial queue (OFF the main thread) its jobs run on — one bounded frame
  /// per job, nothing on the main thread waits for it except the drain a
  /// finish/checkpoint does before reading the fused cloud. Nil when the
  /// start argument `fusionVoxelSize` is ≤ 0 (fusion off — the result keeps
  /// the legacy last-frame cloud). Jobs capture the fuser INSTANCE they were
  /// made for, so a stale job of a superseded session can never fuse into
  /// the new session's fuser.
  private var voxelFuser: VoxelFuser?
  private let fusionQueue = DispatchQueue(label: "structura.fusion")

  // ── what `start` ACTUALLY applied (echoed to the HUD via startInfo) ───────
  /// The explicit capture scope. iOS honours the mode through its depth
  /// window and keyframe cadence; ARKit's scene-reconstruction resolution is
  /// fixed by the OS, so a requested voxel size is echoed but NOT applied.
  private var appliedMode = "room"
  private var appliedMinDepth: Float = 0.2
  private var appliedMaxDepth: Float = 8.0
  private var requestedVoxel: Double?

  // ── live vectorize + whole-camera-view (structura/ar_view) ────────────────
  /// The `start` argument `liveVectorize` (default FALSE): when true, the
  /// throttled progress events carry the live*/camera* snapshot keys (Android
  /// LiveVectorizeCodec.liveExtras parity). A flag-off session sends none of
  /// those keys, ever.
  private var liveVectorize = false
  /// Monotonic live snapshot sequence — the `liveSeq` event key. Reset by
  /// start (and teardown) so Dart's LiveSeqGate can drop stale events.
  private var liveSeq = 0
  /// Raw feature-point accumulator (Android FeaturePointCloud parity, see
  /// FeaturePoints.swift). Fed from ARFrame.rawFeaturePoints every frame;
  /// reset with the session.
  private let featurePoints = FeaturePoints()
  /// The latest live-overlay snapshot published by Dart through
  /// `setLiveOverlay`. @Volatile equivalent: a reference replaced WHOLESALE
  /// on the main thread (method-channel calls and the ARSession's default
  /// delegate queue both land there). Nil = nothing to draw (also the state
  /// after every clear: session close, cancel, new start, pause).
  private var liveOverlay: LiveOverlayObjects?
  /// The `setLiveSurfacePreview` flag: default TRUE, reset by every start,
  /// written by the Details-panel switch through the channel. When on, the
  /// accumulated scan is drawn as world-anchored points in the AR view.
  private var liveSurfacePreviewEnabled = true
  /// The `setShowCamera` flag: FALSE at EVERY start — the camera image is
  /// hidden by default; the AR view then draws one neutral dark grey
  /// (0x1C1C1E) with the measured surface still rendered on top of it.
  /// Written by the channel switch. Only the RENDERING changes: the session
  /// keeps delivering frames and anchors, so tracking never depends on what
  /// is drawn.
  private(set) var showCameraEnabled = false
  /// Serial background queue for the live surface preview's COLOUR pass:
  /// 20,000 points projected against the current frame's reduced sampler plus
  /// up to `liveKeyframeLookback` stored views is far over one frame's budget
  /// on main. The
  /// pass is pure (immutable ColorSampler / ReducedFrameSampler instances +
  /// value-type arrays) so it runs here, and only its RESULT hops back to
  /// main.
  private let liveColourQueue = DispatchQueue(label: "structura.capture.livecolour",
                                              qos: .userInitiated)
  /// Monotonic sequence of live colour jobs: only the LATEST job may apply
  /// its payload (a stale colour pass must never repaint over a newer
  /// snapshot), and a bump CANCELS every in-flight job (start / clear /
  /// preview-off).
  private var liveColourJobSeq = 0
  /// Weak registry of the live AR views (structura/ar_view). Views die with
  /// their Flutter widgets — a deallocated view leaves the table by itself.
  /// Mutated on the main thread only.
  private let arViews = NSHashTable<ArView>.weakObjects()
  /// Wire budget of the live snapshot in points (Android
  /// LiveVectorizeCodec.livePointBudget): thinned by taking every k-th
  /// point, k = ceil(total / budget).
  private let livePointBudget = 20_000
  /// How many of the NEWEST stored views one live colour pass may consult per
  /// point. The export reads the whole ring (`maxKeyframes`); the preview is
  /// rebuilt about 6×/s over up to [livePointBudget] points, so its cost is
  /// held at twice v0.15.12's (24 views) instead of growing with the ring. A
  /// surface that no recent view saw keeps its colour in the export only.
  private let liveKeyframeLookback = 48
  /// At most this many tracked planes ride one live event (Android
  /// LiveVectorizeCodec.maxLivePlanes).
  private let maxLivePlanes = 16

  /// Structural plane anchors (ARKit's wall/floor/ceiling primitives) — the
  /// source for the finish/checkpoint `planes` JSON (Android
  /// collectPlanesJson parity). Needs `planeDetection` on the config.
  private var planeAnchors: [UUID: ARPlaneAnchor] = [:]

  // ── spatial coverage (Android SpatialCoverage parity) ────────────────────
  /// Accumulated world-space surface sample (interleaved xyz), capped at
  /// SpatialCoverageMath.maxSurfaceSamples points; recomputed every ~36th
  /// contributing frame and shipped in the throttled events.
  private var coveragePoints: [Float] = []
  private var framesSinceCoverage = 0
  private var lastSpatial: SpatialCoverageResult?
  private var coverageMaxFloats: Int { SpatialCoverageMath.maxSurfaceSamples * 3 }
  private let coverageFrameInterval = 36

  /// Typed state strings that ride beside "status" in the capture event stream —
  /// the same vocabulary Android's `CaptureState` object sends. The Dart HUD
  /// (`captureStatusKindFromState`) recognises exactly these spellings and
  /// ignores anything else. iOS never emits `waitingForDepth`: with the LiDAR
  /// scene mesh there is no separate "waiting for depth" phase — `.normal`
  /// simply means recording.
  private enum CaptureState {
    static let starting = "starting"
    static let recording = "recording"
    static let waitingForDepth = "waitingForDepth"
    static let trackingLost = "trackingLost"
    static let limitedTracking = "limitedTracking"
    static let paused = "paused"
    static let error = "error"
  }

  /// The last typed state announced to the HUD: the per-frame event carries
  /// status/state only when this CHANGES (Android dedupes the same way).
  /// Reset in start() so a fresh scan re-announces.
  private var lastState: String?

  /// The most recent frame, kept so finish() can fuse a depth point cloud and, as
  /// a fallback, sample colors. Cleared on finish/cancel so we never pin buffers.
  private var lastFrame: ARFrame?

  /// A sparse ring of posed keyframes captured through the WHOLE scan, so vertex
  /// coloring can draw on views of the whole space — not just wherever the camera
  /// happened to point at finish(). Without this, only the last frame's field of
  /// view got real color and the rest of the export came out grey (the exact
  /// grey-scan problem we set out to fix). Bounded, sampled by travel distance
  /// or turn angle (`keyframeTurnDegrees`) so pans on the spot are covered too.
  private var keyframes: [ColorSampler] = []
  private var lastKeyframePosition: SIMD3<Float>?
  /// The camera's forward direction (−Z of its transform) at the last
  /// keyframe — the rotation half of the capture rule, always set together
  /// with `lastKeyframePosition`.
  private var lastKeyframeForward: SIMD3<Float>?
  /// Count cap of the keyframe ring. Each stored view owns a 640-wide colour
  /// grid and a copy of the frame's LiDAR depth map (about 0.66 MB together;
  /// v0.15.12 kept the full 1920×1440 planes, about 4 MB), so the ring holds
  /// at most about 95 MB — the budget the old ring of 24 full copies had, for
  /// six times the views. Bounded, not growing with the scan. When the ring is
  /// over the cap the MOST REDUNDANT view gives way
  /// (`evictMostRedundantKeyframe`), not the oldest: the FIFO ring of 24 held
  /// only the last 63 s of the owner's 164 s corridor take, and 12 % of that
  /// scan's saved vertices went out as fallback grey (`DECISIONS.md`, R33).
  private let maxKeyframes = 144
  /// How many agreeing views a vertex's colour is averaged over
  /// (`bestColor`): the count the colour simulation measured as best.
  private static let colourBlendViews = 4
  /// Set per mode in start(): room 0.35 m, object 0.2 m (finer detail),
  /// outdoor 0.5 m (bigger strides).
  private var keyframeSpacingMeters: Float = 0.35
  /// A keyframe is ALSO captured when the camera has turned at least this many
  /// degrees since the last one, even without translating: panning on the spot
  /// is how a room is first looked over, and a distance-only rule never
  /// photographs the surfaces a pan reveals (they stayed grey/white live).
  private let keyframeTurnDegrees: Float = 30

  /// The Flutter platform-view id of the AR camera view — must match the
  /// Dart side's UiKitView viewType exactly.
  static let arViewTypeId = "structura/ar_view"

  static func register(with registrar: FlutterPluginRegistrar) {
    let instance = StructuraCapturePlugin()
    let method = FlutterMethodChannel(name: "structura/capture",
                                      binaryMessenger: registrar.messenger())
    registrar.addMethodCallDelegate(instance, channel: method)
    let events = FlutterEventChannel(name: "structura/capture/events",
                                     binaryMessenger: registrar.messenger())
    events.setStreamHandler(instance)
    // The whole-camera-view platform view: ONE ARSCNView sharing THIS
    // instance's ARSession, so a single session drives both the scanning
    // pipeline and the camera picture (see ArViewFactory.swift).
    registrar.register(ArViewFactory(plugin: instance),
                                  withId: arViewTypeId)
    instance.observeLifecycle()
  }

  /// Track the app lifecycle so the `resume()` gate stays honest while the
  /// app is backgrounded (ARKit interrupts the session there; the observer
  /// just mirrors that in `lifecyclePaused`/`sessionRunning`). The instance
  /// is retained by the registrar for the app's lifetime; the observers are
  /// removed in deinit for tidiness.
  private func observeLifecycle() {
    let nc = NotificationCenter.default
    lifecycleObservers.append(nc.addObserver(
      forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
    ) { [weak self] _ in
      self?.lifecyclePaused = true
      self?.sessionRunning = false
    })
    lifecycleObservers.append(nc.addObserver(
      forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
    ) { [weak self] _ in
      self?.lifecyclePaused = false
    })
  }

  private var lifecycleObservers: [NSObjectProtocol] = []

  deinit {
    for o in lifecycleObservers { NotificationCenter.default.removeObserver(o) }
  }

  // MARK: - MethodChannel

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "querySupport":
      result(querySupport())
    case "start":
      start(arguments: call.arguments as? [String: Any])
      result(nil)
    case "pause":
      userPaused = true
      sessionRunning = false
      sessionStats.onPause()
      session?.pause()
      // A paused session never inherits provisional objects: clear the live
      // overlay (Android clearLiveOverlay on the pause path).
      clearLiveOverlay()
      emitStatus("Session paused — geometry kept. Resume to continue.",
                 state: CaptureState.paused)
      result(nil)
    case "resume":
      // Two jobs, honestly separated (Android parity): answers the Dart
      // "Continue scanning" gate — true ONLY when a live checkpoint session
      // exists AND the ARSession is actually running right now (a finished/
      // cancelled/lifecycle-suspended capture answers false) — and, ONLY when
      // the call carries `unpause: true` (the explicit Resume button),
      // re-runs a paused ARSession. A probe (no argument, sent after every
      // checkpoint) NEVER calls session.run: a session the USER paused stays
      // paused until they press Resume.
      let live = session != nil && checkpointLive && sessionRunning && !lifecyclePaused
      let unpause = (call.arguments as? [String: Any])?["unpause"] as? Bool
        ?? (call.arguments as? Bool) ?? false
      if unpause && !live && session != nil && !sessionRunning && !lifecyclePaused {
        if let cfg = makeConfig() { session?.run(cfg) }
        userPaused = false
        sessionRunning = true
        sessionStats.onResume(nowNanos: SessionStats.nowNanos())
        // ARKit needs a moment to re-localise after run(); the next didUpdate
        // frame re-announces the real tracking state.
        emitStatus("Resuming tracking…", state: CaptureState.starting)
      }
      result(live)
    case "finish":
      // Full finalize: build the result, then tear the session down. With no
      // live session (already finished/cancelled/never started) fail typed
      // instead of extracting a ghost result — Dart maps 'no-frames' to
      // CaptureFailureCode.captureEmpty (Android parity).
      guard session != nil else {
        result(FlutterError(code: "no-frames",
                            message: "No open ARKit session — the capture is over; start a new scan.",
                            details: nil))
        return
      }
      // Snapshot everything the result needs ON the main thread, then tear the
      // session down at once: a second finish/cancel during the background
      // encode sees no open session, and the encoder only ever reads its own
      // value-type snapshot. The recording closes FIRST (durable sync + rename
      // + meta json) so the diagnostics carry its FINAL stats — checkpoint
      // deliberately never closes it (Android parity).
      recordingFinalPath = closeRecordingLocked()
      let snapshot = snapshotForResult()
      tearDownSession()
      deliverResult(from: snapshot, result)
    case "checkpoint":
      // A recording-enabled save must never persist live counters or an
      // unlinked partial. Take Dart's existing checkpoint fallback: this answer
      // becomes MissingPluginException there, and its immediate finish call
      // closes the recorder BEFORE building the result. Recording-off sessions
      // retain the continuable checkpoint below; Android is untouched.
      if frameRecorder != nil {
        result(FlutterMethodNotImplemented)
        return
      }
      // Same RESULT keys as finish — but the ARSession, the accumulated
      // geometry/anchors and the keep-screen-on flag all stay alive so
      // scanning continues; a later finish (or cancel) closes everything.
      guard session != nil else {
        result(FlutterError(code: "no-frames",
                            message: "No open ARKit session — the capture is over; start a new scan.",
                            details: nil))
        return
      }
      let snapshot = snapshotForResult()
      checkpointLive = true
      deliverResult(from: snapshot, result)
    case "cancel":
      // Close WITHOUT a result: discard everything. An open recording aborts
      // (the .partial stays as flagged salvage, never "complete" — Android
      // abortRecording parity).
      if let rec = frameRecorder {
        rec.abort()
        recordingStatsJson = rec.stats.toJson()
      }
      frameRecorder = nil
      recordingFinalPath = nil
      tearDownSession()
      sessionStats.reset()
      coveragePoints.removeAll()
      framesSinceCoverage = 0
      lastSpatial = nil
      result(nil)
    case "setLiveOverlay":
      setLiveOverlay(call, result)
    case "setLiveSurfacePreview":
      setLiveSurfacePreview(call, result)
    case "setShowCamera":
      setShowCamera(call, result)
    case "requestAccess":
      // Permission prompts (iOS half of Android's permission_handler path):
      // {"kind": "camera"|"location"} → {"status": granted|denied|notDetermined}.
      DeviceAccess.requestAccess(arguments: call.arguments, result: result)
    case "openAppSettings":
      DeviceAccess.openAppSettings(result: result)
    case "runSelfTest":
      // Fusion self-test (Android ScanFusionSelfTest parity): {device, report,
      // durationMs} with JSON-string values. Runs its own ARSession — never
      // touches THIS session's state.
      DeviceAccess.runSelfTest(plugin: self, result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func querySupport() -> [String: Any] {
    let hasLidar = ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh)
    if hasLidar {
      return ["supported": true, "quality": "lidar"]
    }
    // No LiDAR: ARKit can still world-track but won't give a real depth mesh.
    return [
      "supported": false,
      "quality": "unknown",
      "reason": "This iPhone has no LiDAR scanner. Structura needs a Pro model (iPhone 12 Pro or later) for depth capture.",
    ]
  }

  private func makeConfig() -> ARWorldTrackingConfiguration? {
    let cfg = ARWorldTrackingConfiguration()
    // Prefer meshWithClassification — ARKit tags each face wall/floor/ceiling/
    // table/window/door/seat for FREE. That's the "well-defined, labelled" scan
    // (surfaced as named submeshes on export). Fall back to plain mesh if a device
    // supports reconstruction but not classification.
    if ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) {
      cfg.sceneReconstruction = .meshWithClassification
    } else if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
      cfg.sceneReconstruction = .mesh
    } else {
      return nil
    }
    cfg.environmentTexturing = .automatic
    // Plane detection: ARPlaneAnchors are the honest iOS structural primitive
    // (centre/extent/boundary/classification) behind the finish/checkpoint
    // `planes` JSON.
    cfg.planeDetection = [.horizontal, .vertical]
    // `.sceneDepth` — the semantics case and ARFrame.sceneDepth alike — is
    // iOS 14.0+; the class supports iOS 13.4, so guard it. On iOS 13.x the
    // session simply runs without depth semantics (no point cloud, mesh only).
    // Light estimation is ON always (contract section 5): `frame.lightEstimate`
    // is recorded with every frame that has one (contract 4a light section).
    cfg.isLightEstimationEnabled = true
    if #available(iOS 14.0, *) {
      if type(of: cfg).supportsFrameSemantics(.sceneDepth) {
        cfg.frameSemantics.insert(.sceneDepth) // per-pixel depth for the point cloud
      }
      // `recordSmoothedDepth` (contract section 5): also request the smoothed
      // scene depth so the recording can carry it as the second depth
      // section. Skipped when the device does not support the semantic.
      if recordSmoothedDepth, type(of: cfg).supportsFrameSemantics(.smoothedSceneDepth) {
        cfg.frameSemantics.insert(.smoothedSceneDepth)
      }
    }
    return cfg
  }

  /// Start a capture session with the caller's requested settings. iOS honours
  /// what it honestly can — the mode through the depth window + keyframe
  /// cadence — and reports exactly what it applied via the `startInfo` event:
  /// ARKit's scene-reconstruction resolution is fixed by the OS, so a
  /// requested `voxelSize` is echoed but NOT applied (voxelApplied=false in
  /// the diagnostics settings), and no depth-range beyond LiDAR's honest
  /// reach (~8 m window here) is ever claimed.
  private func start(arguments args: [String: Any]?) {
    // ── contract section 5 start arguments (parsed FIRST: `recordSmoothedDepth`
    // changes the session configuration makeConfig builds below) ──
    fusionVoxelSize = args?["fusionVoxelSize"] as? Double ?? 0.01
    voxelCap = args?["voxelCap"] as? Int ?? 12_000_000
    poseCorrection = args?["poseCorrection"] as? Bool ?? true
    recordSmoothedDepth = args?["recordSmoothedDepth"] as? Bool ?? false
    guard let cfg = makeConfig() else { return }

    // ── requested mode → applied presets (mirror Android forMode presets) ──
    switch args?["mode"] as? String {
    case "object": appliedMode = "object"
    case "outdoor": appliedMode = "outdoor"
    default: appliedMode = "room"
    }
    let presetMin: Float = appliedMode == "object" ? 0.15
        : (appliedMode == "outdoor" ? 0.5 : 0.2)
    let presetMax: Float = appliedMode == "object" ? 2.5 : 8.0
    appliedMinDepth = (args?["minDepth"] as? Double).map { Float($0) } ?? presetMin
    appliedMaxDepth = (args?["maxDepth"] as? Double).map { Float($0) } ?? presetMax
    // Clamp into LiDAR's honest window — the APPLIED values are what the
    // startInfo event and diagnostics settings report.
    appliedMinDepth = min(max(appliedMinDepth, 0.05), 8.0)
    appliedMaxDepth = min(max(appliedMaxDepth, appliedMinDepth + 0.1), 8.0)
    // ── fusion (I-2): on whenever `fusionVoxelSize` > 0 (the default 0.01
    // turns it on; ≤ 0 switches it off and the result keeps the legacy
    // last-frame cloud). The fuser's depth window is the APPLIED window
    // above — the same honest LiDAR reach the legacy cloud applies — so a
    // fused sample and a legacy sample obey one validity rule.
    if fusionVoxelSize > 0 {
      voxelFuser = VoxelFuser(config: VoxelFuser.Config(
        voxelSize: Float(fusionVoxelSize), voxelCap: voxelCap,
        minDepth: appliedMinDepth, maxDepth: appliedMaxDepth))
    } else {
      voxelFuser = nil
    }
    keyframeSpacingMeters = appliedMode == "object" ? 0.2
        : (appliedMode == "outdoor" ? 0.5 : 0.35)
    requestedVoxel = args?["voxelSize"] as? Double
    // Frame recording (Android parity): accepted when the directory can be
    // opened; the honest applied value lands in the startInfo event.
    let recordRequested = args?["record"] as? Bool ?? false
    let recordDir = args?["recordDir"] as? String

    // ── frame recording (Android beginRecording parity) ────────────────────
    // A superseded open recording aborts exactly like a cancel (the .partial
    // stays as flagged salvage). Recording is opt-in via `record` + `recordDir`;
    // when the directory or file cannot be opened the capture continues with
    // recording honestly reported as NOT applied.
    if let open = frameRecorder { open.abort() }
    frameRecorder = nil
    recordingApplied = false
    recordingStatsJson = nil
    recordingFinalPath = nil
    lastRecordedTimestampNanos = 0
    recordingFrameSeq = 0
    lastFusedTimestampNanos = 0
    if recordRequested, let dir = recordDir {
      do {
        try FileManager.default.createDirectory(atPath: dir,
                                                withIntermediateDirectories: true)
        if let rec = FrameRecorder(directory: dir, settings: makeRecordingSettings(),
                                   headerJson: recordingHeaderJson()) {
          frameRecorder = rec
          recordingApplied = true
        }
      } catch {
        // Directory creation failed — recording unavailable, capture unaffected.
      }
    }

    // ── fresh session state ────────────────────────────────────────────────
    let session = ARSession()
    session.delegate = self
    session.run(cfg, options: [.resetSceneReconstruction, .removeExistingAnchors])
    self.session = session
    // The old session's floor state must not survive into this one (see
    // resetFloorState: a new ARSession is a new world origin).
    resetFloorState()
    frameCount = 0
    meshAnchors.removeAll()
    planeAnchors.removeAll()
    // A fresh session begins with no frame verdict yet: an anchor callback
    // that precedes the first frame must not inherit the last session's
    // gate (a stale true would admit unposed geometry).
    lastFrameTrackingNormal = false
    keyframes.removeAll()
    lastKeyframePosition = nil
    lastKeyframeForward = nil
    lastFrame = nil
    lastState = nil
    sessionStats.reset()
    coveragePoints.removeAll()
    framesSinceCoverage = 0
    lastSpatial = nil
    checkpointLive = false
    userPaused = false
    sessionRunning = true

    // ── live vectorize + whole-camera-view state (fresh scan) ──────────────
    // The experimental live-fit flag: ON only when the caller asked for it —
    // a flag-off session never sends any live* key (unchanged behaviour).
    liveVectorize = args?["liveVectorize"] as? Bool ?? false
    liveSeq = 0
    featurePoints.reset()
    liveSurfacePreviewEnabled = true
    // Camera image: HIDDEN at every start (the contract default). Dart may
    // re-apply the user's choice through `setShowCamera` right after start.
    showCameraEnabled = false
    clearLiveOverlay()
    // Attach the SAME session to every live AR view — one session drives
    // both the scanning pipeline and the camera picture — and reset their
    // previews (a new scan starts from an empty world).
    cancelLiveColourJobs()
    forEachArView { $0.attachSession(session) }
    forEachArView { $0.clearSurfacePoints() }
    forEachArView { $0.setShowCamera(false) }

    // Keep the screen on while a capture is live (Android does this via the
    // activity's FLAG_KEEP_SCREEN_ON). Restored on EVERY close path:
    // tearDownSession (finish + cancel).
    UIApplication.shared.isIdleTimerDisabled = true

    emitStartInfo(recordRequested: recordRequested, recordDir: recordDir)
  }

  /// The values ACTUALLY applied at start — surfaced once, right after start,
  /// so the HUD shows the truth about the session configuration instead of
  /// trusting the request (Android parity: the `startInfo` + `appliedConfig`
  /// event right after start).
  private func emitStartInfo(recordRequested: Bool, recordDir: String?) {
    var info: [String: Any] = [
      "mode": appliedMode,
      "minDepth": Double(appliedMinDepth),
      "maxDepth": Double(appliedMaxDepth),
      // The honest applied value: true only when the recording actually opened.
      "record": recordingApplied,
      "recordRequested": recordRequested,
      "recordDir": recordDir ?? "",
      "settingsJson": settingsJson(),
    ]
    if let v = requestedVoxel { info["voxelSize"] = v } // requested, NOT applied
    var event = metricsEvent()
    event["startInfo"] = info
    event["appliedConfig"] =
        "Capture config: \(appliedMode) · "
        + String(format: "min %.2f m · max %.2f m (LiDAR window)", appliedMinDepth, appliedMaxDepth)
        + " · ARKit scene-reconstruction mesh (resolution fixed by iOS)"
        + (requestedVoxel.map { String(format: " · requested voxel %.0f mm (not applied)", $0 * 1000) } ?? "")
        + (recordingApplied
            ? " · recording frames to \(recordDir ?? "")"
            : (recordRequested ? " · recording requested (unavailable — could not open the recording file)" : ""))
    eventSink?(event)
  }

  /// The applied capture settings as a JSON object — the same key names
  /// Android's CaptureSettings.toJson uses for the shared concepts
  /// (mode/voxelMeters/minDepthMeters/maxDepthMeters) — plus the contract
  /// section 5 arguments this session applied.
  private func settingsJson() -> String {
    var s = "{\"mode\":\"\(appliedMode)\""
    if let v = requestedVoxel { s += ",\"voxelMeters\":\(v),\"voxelApplied\":false" }
    s += ",\"minDepthMeters\":\(appliedMinDepth)"
    s += ",\"maxDepthMeters\":\(appliedMaxDepth)"
    s += ",\"fusionVoxelMeters\":\(fusionVoxelSize)"
    s += ",\"voxelCap\":\(voxelCap)"
    s += ",\"poseCorrection\":\(poseCorrection ? "true" : "false")"
    s += ",\"recordSmoothedDepth\":\(recordSmoothedDepth ? "true" : "false")"
    s += ",\"depthSource\":\"arkitSceneReconstruction\"}"
    return s
  }

  /// The STR1 header JSON object (contract 4b) — the effective capture
  /// settings of THIS session, written right after the binary settings block.
  /// A reader ignores keys it does not know. Plain concatenation is safe:
  /// no key value contains a quote or backslash.
  private func recordingHeaderJson() -> String {
    return "{\"fusion\":\"voxel-mean\"" +
        ",\"voxelSize\":\(fusionVoxelSize)" +
        ",\"voxelCap\":\(voxelCap)" +
        // The rule as text (contract 4b): this round applies NO confidence
        // weight — positions are a plain mean, confidence only recorded.
        ",\"confidenceWeight\":\"none (plain mean; confidence recorded, not applied as a weight)\"" +
        ",\"poseCorrection\":\(poseCorrection ? "true" : "false")" +
        ",\"smoothedDepth\":\(recordSmoothedDepth ? "true" : "false")" +
        ",\"imageMinIntervalMs\":100}"
  }

  // MARK: - ARSessionDelegate

  func session(_ session: ARSession, didUpdate frame: ARFrame) {
    frameCount += 1

    // ── live vectorize: raw feature points (Android FeaturePointCloud parity)
    // Accumulate per-identifier histories from ARKit's rawFeaturePoints —
    // flag ON only, so a flag-off session does no extra work at all — AND
    // .normal-tracking only (Android parity: the feature cloud is fed
    // `if (tracking)` in ArDepthRenderer). A .limited frame's feature points
    // carry world poses ARKit itself distrusts; accumulating them would put
    // drifted points into the live fit's high-trust input.
    if liveVectorize, isTrackingNormally(frame.camera),
       let cloud = frame.rawFeaturePoints {
      featurePoints.add(identifiers: cloud.identifiers, points: cloud.points)
    }

    // ── frame recording (Android RecordingWriter.append parity) ─────────────
    // At most 10 recorded frames per second. Frames while tracking is NOT
    // .normal are SKIPPED (chosen: their pose would be meaningless — the
    // recording stores TRACKING-only frames). A recording failure never
    // breaks capture: it is counted inside the recorder (appendFailures)
    // and the scan continues.
    if let rec = frameRecorder {
      recordFrameForRecording(rec, frame)
    }

    // ── fusion (I-2): the fused cloud the result delivers as the scan —
    // at most 10 fused frames per second (its own throttle, independent of
    // the recording's), .normal-tracking only, depth-carrying frames only.
    // see fuseFrame / enqueueFusionJob below.
    fuseFrame(frame)

    // ── session stats (Android SessionStats.onFrame parity) ─────────────────
    // depthSeen here means "this frame carried LiDAR depth" — the iOS stand-in
    // for Android's fresh-depth signal: such a frame (while tracked) is the
    // geometry contribution the point cloud + mesh anchors feed on.
    let tracking = isTrackingNormally(frame.camera)
    // The anchor callbacks below carry no frame argument: they consult THIS
    // verdict as their geometry gate (see lastFrameTrackingNormal).
    if tracking && !lastFrameTrackingNormal {
      // False→true: tracking just recovered from a .limited stretch. Anchors
      // ADDED during that stretch were refused (the gated didAdd), and a
      // settled patch ARKit never sends another didUpdate for would stay a
      // permanent hole — re-add every anchor the frame holds now (the same
      // two types the anchor callbacks accept; removals stay unconditional).
      for a in frame.anchors {
        if let m = a as? ARMeshAnchor { meshAnchors[m.identifier] = m }
        if let p = a as? ARPlaneAnchor { planeAnchors[p.identifier] = p }
      }
    }
    lastFrameTrackingNormal = tracking
    // ARFrame.sceneDepth/smoothedSceneDepth are iOS 14.0+; on iOS 13.4–13.x
    // treat the frame as "no depth this frame" (stats degrade gracefully).
    var depthSeen = false
    if #available(iOS 14.0, *) {
      depthSeen = (frame.sceneDepth ?? frame.smoothedSceneDepth) != nil
    }
    sessionStats.onFrame(tracking: tracking, geometrySeen: depthSeen,
                         nowNanos: SessionStats.nowNanos())
    if tracking && depthSeen { sessionStats.onFreshFrame() }

    // Keyframe ring: whenever the camera has travelled far enough — or TURNED
    // far enough on the spot — since the last keyframe, snapshot a ColorSampler
    // for this pose. Sampled by DISTANCE and TURN ANGLE (not time) so a slow,
    // thorough scan and a quick one both get even coverage: panning on the spot
    // reveals surfaces a distance-only rule never photographs. This is what
    // lets finish() color the whole space, not just the final view. The spacing
    // is mode-dependent (object scans stride finer).
    // Keyframes are REFUSED while tracking is not .normal (Android parity —
    // no recorded geometry carries a limited pose): a keyframe pins BOTH a
    // world pose and a colour image; under .limited the pose is drifted, and
    // finish()'s colour pass would paint that drift onto well-posed points.
    let camPos = SIMD3<Float>(frame.camera.transform.columns.3.x,
                              frame.camera.transform.columns.3.y,
                              frame.camera.transform.columns.3.z)
    let fwd4 = frame.camera.transform * SIMD4<Float>(0, 0, -1, 0)
    let camFwd = SIMD3<Float>(fwd4.x, fwd4.y, fwd4.z)
    if tracking, shouldCaptureKeyframe(at: camPos, forward: camFwd) {
      captureKeyframe(frame: frame, at: camPos, forward: camFwd)
    }

    // Spatial coverage: recompute every ~36th frame over the accumulated
    // surface sample (Android paces the same maths every 36th integrated
    // frame). Bounded work: the sample is strided and capped.
    updateSpatialCoverageIfNeeded(frame: frame)

    // throttle events ~6×/sec
    if frameCount % 10 != 0 { return }
    self.lastFrame = frame
    var event = metricsEvent()
    appendSpatialCoverage(to: &event, frame: frame)
    // Typed HUD state, ONLY while a capture is live (`self.session` is the
    // plugin's active flag — the `session` parameter shadows the property) and
    // ONLY when it changed since the last announcement.
    if self.session != nil {
      let (state, status) = trackingStatus(for: frame)
      if state != lastState {
        lastState = state
        event["status"] = status
        event["state"] = state
      }
    }
    // ── whole-camera-view preview + live snapshot (structura/ar_view) ──────
    // The surface preview redraws every 10th frame REGARDLESS of the
    // liveVectorize flag (when enabled); the live* keys ride this same event
    // only when start ran with liveVectorize AND tracking is normal — the
    // existing keys above are never changed by any of this.
    var liveSnapshot: (floats: [Float], normals: [Float], count: Int)?
    if liveSurfacePreviewEnabled && tracking {
      // Android parity (ArDepthRenderer: `if (tracking) drawWorldPoints`):
      // the preview freezes while tracking is not .normal. The snapshot's
      // positions are anchor-clean already (the anchor gate above), but the
      // FRESH COLOUR pass projects through THIS frame's camera — a .limited
      // pose would colour well-posed points from the wrong pixels.
      liveSnapshot = makeLivePointsSnapshot()
      if let s = liveSnapshot, s.count > 0 {
        // The positions snapshot is applied through the colour pass, computed
        // off the main thread (see the method). A cheap colour sample of THIS
        // frame comes FIRST: every point the current frame sees is coloured as
        // it appears (built on main while ARKit still owns the buffers; the
        // previous job's copy dies with that job). Stored keyframes only serve
        // points the current frame cannot see.
        let freshColour = ReducedFrameSampler(frame: frame)
        pushColouredSurfacePoints(positions: s.floats, normals: s.normals,
                                  count: s.count, freshColour: freshColour)
      } else {
        cancelLiveColourJobs()
        forEachArView { $0.clearSurfacePoints() }
      }
    }
    if liveVectorize && sessionRunning && isTrackingNormally(frame.camera) {
      appendLiveExtras(to: &event, frame: frame, pointsSnapshot: liveSnapshot)
    }
    eventSink?(event)
  }

  // MARK: - Spatial coverage

  /// Every ~36th frame, stride-sample up to a few hundred mesh-anchor vertices
  /// (world space) into the capped coverage buffer, then recompute the sector/
  /// floor/ceiling scores. The camera yaw is NOT tied to this pass — it is
  /// read from the live frame on every throttled event (see appendSpatialCoverage).
  private func updateSpatialCoverageIfNeeded(frame: ARFrame) {
    framesSinceCoverage += 1
    guard framesSinceCoverage >= coverageFrameInterval else { return }
    framesSinceCoverage = 0
    guard !meshAnchors.isEmpty, coveragePoints.count < coverageMaxFloats else { return }

    var samples: [Float] = []
    var total = 0
    for a in meshAnchors.values { total += a.geometry.vertices.count }
    guard total > 0 else { return }
    let stride = max(1, total / 400) // ≤ ~400 new points per pass
    samples.reserveCapacity(min(400, coverageMaxFloats - coveragePoints.count) * 3)
    for a in meshAnchors.values {
      let vBuf = a.geometry.vertices
      let vPtr = vBuf.buffer.contents().advanced(by: vBuf.offset)
      var i = 0
      while i < vBuf.count {
        let v = vPtr.advanced(by: i * vBuf.stride)
          .assumingMemoryBound(to: (Float, Float, Float).self).pointee
        let world = a.transform * SIMD4<Float>(v.0, v.1, v.2, 1)
        samples.append(world.x); samples.append(world.y); samples.append(world.z)
        i += stride
      }
      if coveragePoints.count + samples.count >= coverageMaxFloats { break }
    }
    coveragePoints.append(contentsOf: samples)
    if coveragePoints.count > coverageMaxFloats {
      coveragePoints.removeFirst(coveragePoints.count - coverageMaxFloats)
    }
    if !coveragePoints.isEmpty {
      lastSpatial = SpatialCoverageMath.compute(coveragePoints)
    }
  }

  /// Attach the spatial-coverage keys to a throttled event (sector scores only
  /// when a coverage pass has already run; yaw from the LIVE camera frame).
  private func appendSpatialCoverage(to event: inout [String: Any], frame: ARFrame) {
    if let s = lastSpatial {
      event["sectorCoverage"] = s.sectors.map { Double($0) }
      event["floorCoverage"] = Double(s.floor)
      event["ceilingCoverage"] = Double(s.ceiling)
    }
    // Camera yaw: the camera's forward in world space (−Z of its transform —
    // the same convention Android's SpatialCoverageMath.cameraForward uses).
    let fwd = frame.camera.transform * SIMD4<Float>(0, 0, -1, 0)
    event["cameraYawDeg"] = SpatialCoverageMath.cameraYawDeg(forwardX: fwd.x, forwardZ: fwd.z)
  }

  /// True when the camera has moved at least `keyframeSpacingMeters` from the
  /// last keyframe (or there is none yet), OR turned at least
  /// `keyframeTurnDegrees` since it — a pan on the spot photographs surfaces a
  /// distance-only rule would miss.
  private func shouldCaptureKeyframe(at pos: SIMD3<Float>,
                                     forward: SIMD3<Float>) -> Bool {
    guard let last = lastKeyframePosition else { return true }
    if simd_distance(pos, last) >= keyframeSpacingMeters { return true }
    guard let lastFwd = lastKeyframeForward,
          simd_length(forward) > 0, simd_length(lastFwd) > 0 else { return false }
    // The angle between the two view directions (dot → clamp → acos). A tilt
    // or pan in any direction counts; the cap bounds how fast the ring churns.
    let dot = max(-1, min(1, simd_dot(simd_normalize(forward),
                                      simd_normalize(lastFwd))))
    return acos(dot) >= keyframeTurnDegrees * Float.pi / 180
  }

  /// Snapshot a posed colour view for this frame (a ColorSampler copies the
  /// frame's reduced colour grid, depth map, pose and intrinsics out, and never
  /// retains the ARFrame itself). When the ring is over its cap afterwards, the
  /// MOST REDUNDANT stored view gives way — `evictMostRedundantKeyframe`.
  private func captureKeyframe(frame: ARFrame, at pos: SIMD3<Float>,
                               forward: SIMD3<Float>) {
    let sampler = ColorSampler(frame: frame, retainPixels: true)
    keyframes.append(sampler)
    lastKeyframePosition = pos
    lastKeyframeForward = forward
    if keyframes.count > maxKeyframes { evictMostRedundantKeyframe() }
  }

  /// Remove the stored view that adds the least to the ring: the one whose
  /// nearest neighbour is closest under `keyframeDistance`. v0.15.12 removed
  /// the OLDEST (`removeFirst`), which on a walk back and forth drops exactly
  /// the views of where the scan began. The newest view is never a candidate —
  /// it is the reason the ring overflowed; between two equally close views the
  /// older one goes.
  private func evictMostRedundantKeyframe() {
    var worst = 0
    var worstGap = Float.greatestFiniteMagnitude
    for i in 0..<(keyframes.count - 1) {
      var gap = Float.greatestFiniteMagnitude
      for j in 0..<keyframes.count where j != i {
        gap = min(gap, keyframeDistance(keyframes[i], keyframes[j]))
      }
      if gap < worstGap { worstGap = gap; worst = i }
    }
    keyframes.remove(at: worst)
  }

  /// How far apart two stored views are, for eviction: the travel between the
  /// camera positions plus their viewing-angle difference at the capture
  /// rule's own exchange rate (a keyframe per `keyframeSpacingMeters` OR per
  /// `keyframeTurnDegrees`, so one 30° pan step counts like one 0.35 m step in
  /// room mode). Position alone would call the views of a pan on the spot —
  /// twelve of them around one position — redundant with each other and evict
  /// eleven.
  private func keyframeDistance(_ a: ColorSampler, _ b: ColorSampler) -> Float {
    let radiansPerStep = max(keyframeTurnDegrees * Float.pi / 180, 1e-3)
    let dot = max(-1, min(1, simd_dot(a.forwardWorld, b.forwardWorld)))
    return simd_distance(a.cameraPositionWorld, b.cameraPositionWorld)
         + acos(dot) * (keyframeSpacingMeters / radiansPerStep)
  }

  func session(_ session: ARSession, didAdd anchors: [ARAnchor]) {
    // The geometry gate (lastFrameTrackingNormal, Android parity — copyDepth's
    // TRACKING-only rule): mesh/plane anchors delivered during a .limited
    // stretch are refused, so no scan geometry is ever posed by tracking
    // ARKit distrusts. Removals stay unconditional (the dict must stay
    // honest about what ARKit has taken away).
    guard lastFrameTrackingNormal else { return }
    for a in anchors {
      if let m = a as? ARMeshAnchor { meshAnchors[m.identifier] = m }
      if let p = a as? ARPlaneAnchor { planeAnchors[p.identifier] = p }
    }
  }

  func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) {
    // Same gate as didAdd: an updated anchor keeps its LAST .normal-tracked
    // shape — a limited frame must not overwrite well-posed geometry.
    guard lastFrameTrackingNormal else { return }
    for a in anchors {
      if let m = a as? ARMeshAnchor { meshAnchors[m.identifier] = m }
      if let p = a as? ARPlaneAnchor { planeAnchors[p.identifier] = p }
    }
  }

  func session(_ session: ARSession, didRemove anchors: [ARAnchor]) {
    for a in anchors {
      meshAnchors.removeValue(forKey: a.identifier)
      planeAnchors.removeValue(forKey: a.identifier)
    }
  }

  /// ARKit interrupted the session (app backgrounded, incoming call, …). No
  /// frames arrive until it ends, so announce the outage now — and mark the
  /// session not-running: the honest `resume()` answer is false while ARKit
  /// itself cannot deliver frames.
  func sessionWasInterrupted(_ session: ARSession) {
    sessionRunning = false
    // The gate closes with the interruption: the re-localising session must
    // not admit anchors until its next didUpdate frame re-verdicts .normal.
    lastFrameTrackingNormal = false
    emitStatus("Tracking interrupted — resume when ready.",
               state: CaptureState.trackingLost)
  }

  /// ARKit resumed, but it needs a moment to re-localise: announce "starting"
  /// and let the next didUpdate frame restore the real state.
  func sessionInterruptionEnded(_ session: ARSession) {
    sessionRunning = true
    sessionStats.onResume(nowNanos: SessionStats.nowNanos())
    emitStatus("Resuming tracking…", state: CaptureState.starting)
  }

  // MARK: - HUD status

  /// The metrics baseline every capture event carries (Android's emitStatus
  /// sends the same fields). capture_screen.dart applies vertexCount on every
  /// event unconditionally and defaults missing keys to 0, so one-off status
  /// events must carry fresh values too — a status-only map would visibly zero
  /// the HUD counters.
  private func metricsEvent() -> [String: Any] {
    let verts = meshAnchors.values.reduce(0) { $0 + $1.geometry.vertices.count }
    let coverage = min(1.0, Double(meshAnchors.count) / 40.0)
    return [
      "coverage": coverage,
      "frameCount": frameCount,
      "vertexCount": verts,
      "keyframes": keyframes.count,
    ]
  }

  /// Map the camera's tracking state to the typed (state, status) pair the HUD
  /// consumes. `.limited` carries an associated `Reason` we don't need — the
  /// bare pattern matches all of them. iOS has no `waitingForDepth`: the LiDAR
  /// scene mesh needs no warm-up beyond tracking itself.
  private func trackingStatus(for frame: ARFrame) -> (state: String, status: String) {
    switch frame.camera.trackingState {
    case .normal:
      return (CaptureState.recording, "Tracking — scanning…")
    case .limited:
      return (CaptureState.limitedTracking,
              "Limited tracking — move slowly and keep surfaces in view.")
    case .notAvailable:
      return (CaptureState.trackingLost,
              "Waiting for motion tracking — point the camera at a surface and move slowly.")
    }
  }

  /// One-off status emission (pause/resume, session interruption). Only while a
  /// capture is live; updates `lastState` so the next per-frame event doesn't
  /// swallow the return to a previous state.
  private func emitStatus(_ status: String, state: String) {
    guard session != nil else { return }
    lastState = state
    var event = metricsEvent()
    event["status"] = status
    event["state"] = state
    eventSink?(event)
  }

  // MARK: - Live vectorize + AR view (structura/ar_view)

  /// The ARSession the AR views must render — the plugin's own session while
  /// a capture is live, nil otherwise (a view created between scans attaches
  /// at the next start).
  func currentSession() -> ARSession? { session }

  /// A platform view was created (main thread): remember it weakly.
  func register(arView view: ArView) { arViews.add(view) }

  /// The latest overlay snapshot — applied immediately by a view created
  /// mid-session instead of waiting for the next fit.
  var latestOverlay: LiveOverlayObjects? { liveOverlay }

  /// Run [body] for every live AR view ON THE MAIN THREAD. The ARSession's
  /// default delegate queue is the main queue, so this runs inline there;
  /// the hop is a safety net if that ever changes (SceneKit node mutation
  /// must stay on main). The weak table drops deallocated views by itself.
  private func forEachArView(_ body: @escaping (ArView) -> Void) {
    if Thread.isMainThread {
      for case let v as ArView in arViews.allObjects { body(v) }
    } else {
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        for case let v as ArView in self.arViews.allObjects { body(v) }
      }
    }
  }

  /// `setLiveOverlay` — the Phase 3 channel contract: Dart hands the AR view
  /// each provisional object's closed outline in the scan world frame, its
  /// class code and its confidence-derived alpha. Validation is strict and
  /// typed: any malformed payload answers `invalid-overlay` and leaves the
  /// currently drawn overlay UNCHANGED. An empty payload (points empty or all
  /// counts zero) is valid and clears. Publishing is wholesale and immediate:
  /// the snapshot reference is replaced on the main thread and the views
  /// rebuild their overlay nodes from it.
  private func setLiveOverlay(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let snapshot: LiveOverlayObjects
    do {
      snapshot = try LiveOverlayCodec.parse(call.arguments as? [String: Any])
    } catch let error as LiveOverlayCodec.InvalidOverlay {
      result(FlutterError(code: LiveOverlayCodec.errorInvalid,
                          message: error.message, details: nil))
      return
    } catch {
      result(FlutterError(code: LiveOverlayCodec.errorInvalid,
                          message: "Invalid overlay payload.", details: nil))
      return
    }
    liveOverlay = snapshot
    forEachArView { $0.applyOverlay(snapshot) }
    result(nil)
  }

  /// `setLiveSurfacePreview` — the Details-panel switch for the whole-camera-
  /// view surface preview: draw the accumulated scan as world-anchored points
  /// in the AR view. Strict and typed like `setLiveOverlay`: a non-boolean
  /// 'enabled' answers `invalid-argument` and leaves the flag UNCHANGED.
  private func setLiveSurfacePreview(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    guard let enabled = (call.arguments as? [String: Any])?["enabled"] as? Bool else {
      result(FlutterError(code: "invalid-argument",
                          message: "setLiveSurfacePreview needs a boolean 'enabled'.",
                          details: nil))
      return
    }
    liveSurfacePreviewEnabled = enabled
    if !enabled {
      cancelLiveColourJobs()
      forEachArView { $0.clearSurfacePoints() }
    }
    result(nil)
  }

  /// `setShowCamera` — the camera-image switch for the whole-camera-view:
  /// false (the default at every start) draws ONE neutral dark-grey backdrop
  /// instead of the camera feed — the measured surface still renders on top
  /// of it; true shows the feed again. Strict and typed like
  /// `setLiveSurfacePreview`: a non-boolean 'enabled' answers
  /// `invalid-argument` and leaves the flag UNCHANGED.
  private func setShowCamera(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    guard let enabled = (call.arguments as? [String: Any])?["enabled"] as? Bool else {
      result(FlutterError(code: "invalid-argument",
                          message: "setShowCamera needs a boolean 'enabled'.",
                          details: nil))
      return
    }
    showCameraEnabled = enabled
    forEachArView { $0.setShowCamera(enabled) }
    result(nil)
  }

  /// Drop the overlay everywhere: snapshot nil, nodes removed (Android
  /// clearLiveOverlay parity — pause / finish / cancel / new start).
  private func clearLiveOverlay() {
    liveOverlay = nil
    forEachArView { $0.clearOverlay() }
  }

  /// Walk every accumulated mesh anchor's vertices AND normals to WORLD
  /// space, decimated by taking every k-th point with k = ceil(total /
  /// [livePointBudget]) — at most 20,000 points (Android
  /// LiveVectorizeCodec stride/decimation parity). Returns the interleaved
  /// xyz floats (world frame), the matching per-point world normals (same
  /// order — ARMeshGeometry's normal source is per-vertex like the vertex
  /// source), and the kept point count. Same vertex-buffer walking as the
  /// coverage pass above.
  private func makeLivePointsSnapshot()
      -> (floats: [Float], normals: [Float], count: Int) {
    guard !meshAnchors.isEmpty else { return ([], [], 0) }
    var total = 0
    for a in meshAnchors.values { total += a.geometry.vertices.count }
    guard total > 0 else { return ([], [], 0) }
    let stride = max(1, (total + livePointBudget - 1) / livePointBudget)
    var floats: [Float] = []
    floats.reserveCapacity((total / stride + 1) * 3)
    var normals: [Float] = []
    normals.reserveCapacity(floats.capacity)
    for a in meshAnchors.values {
      let vBuf = a.geometry.vertices
      let vPtr = vBuf.buffer.contents().advanced(by: vBuf.offset)
      let nBuf = a.geometry.normals
      let nPtr = nBuf.buffer.contents().advanced(by: nBuf.offset)
      var i = 0
      while i < vBuf.count {
        let v = vPtr.advanced(by: i * vBuf.stride)
          .assumingMemoryBound(to: (Float, Float, Float).self).pointee
        let world = a.transform * SIMD4<Float>(v.0, v.1, v.2, 1)
        floats.append(world.x); floats.append(world.y); floats.append(world.z)
        let n = nPtr.advanced(by: i * nBuf.stride)
          .assumingMemoryBound(to: (Float, Float, Float).self).pointee
        let wn = a.transform * SIMD4<Float>(n.0, n.1, n.2, 0)
        normals.append(wn.x); normals.append(wn.y); normals.append(wn.z)
        i += stride
      }
    }
    return (floats, normals, floats.count / 3)
  }

  /// Send the live surface snapshot to the AR views WITH REAL COLOUR. The
  /// payload becomes interleaved xyzrgb — 6 floats per point (rgb 0..1);
  /// the ≤ [livePointBudget] cap keeps the message small. Every point is
  /// coloured FIRST from the CURRENT frame ([freshColour], a ReducedFrameSampler
  /// of the newest captured image): when the point projects inside the image,
  /// lies in front of the camera, faces it and the frame's depth map agrees it
  /// is the surface seen there, it takes that frame's colour — a point appears
  /// coloured the moment it is measured, without waiting for a keyframe. ONLY
  /// when the current frame cannot vouch for it does the best stored view win
  /// ([bestColor]: the depth-consistent blend finish uses, so hidden surfaces
  /// keep their export colour), and only otherwise the finish fallbacks: white
  /// while no keyframe exists yet, neutral grey when keyframes exist but none
  /// saw the point. Positions and normals are read HERE on the main thread (the
  /// mesh-anchor buffers are only read synchronously on the delegate queue);
  /// the per-point colour pass then runs on [liveColourQueue] off the hot
  /// path — 20,000 points against the current frame and up to
  /// [liveKeyframeLookback] stored views would eat a frame or two of main. A
  /// sequence gate applies only the LATEST job's payload.
  private func pushColouredSurfacePoints(positions: [Float], normals: [Float],
                                         count: Int,
                                         freshColour: ReducedFrameSampler?) {
    liveColourJobSeq += 1
    let job = liveColourJobSeq
    // ColorSampler instances are immutable after init. The pass consults the
    // newest `liveKeyframeLookback` views only (a cost bound; the export reads
    // the whole ring).
    let samplers = keyframes.count > liveKeyframeLookback
        ? Array(keyframes.suffix(liveKeyframeLookback)) : keyframes
    liveColourQueue.async { [weak self] in
      guard let self = self, self.liveColourJobSeq == job else { return }
      var floats: [Float] = []
      floats.reserveCapacity(count * 6)
      for i in 0..<count {
        floats.append(positions[i * 3])
        floats.append(positions[i * 3 + 1])
        floats.append(positions[i * 3 + 2])
        let p = SIMD3<Float>(positions[i * 3], positions[i * 3 + 1],
                             positions[i * 3 + 2])
        let nRaw = SIMD3<Float>(normals[i * 3], normals[i * 3 + 1],
                                normals[i * 3 + 2])
        let n = simd_length(nRaw) > 0 ? simd_normalize(nRaw)
                                      : SIMD3<Float>(0, 1, 0)
        let rgb: (UInt8, UInt8, UInt8)
        if let c = freshColour?.color(atWorld: p, normal: n) {
          rgb = c // the current frame sees it: coloured as it appears now
        } else if let c = self.bestColor(atWorld: p, normal: n, samplers: samplers) {
          rgb = c // no longer visible: the best stored view that saw it
        } else if samplers.isEmpty {
          rgb = (255, 255, 255) // no stored view yet, and this frame can't see it either
        } else {
          rgb = (180, 176, 170) // finish's unseen-vertex grey
        }
        floats.append(Float(rgb.0) / 255)
        floats.append(Float(rgb.1) / 255)
        floats.append(Float(rgb.2) / 255)
      }
      DispatchQueue.main.async { [weak self] in
        guard let self = self, self.liveColourJobSeq == job else { return }
        self.forEachArView { $0.applySurfacePoints(floats, count: count) }
      }
    }
  }

  /// Cancel every in-flight colour job: the sequence bump makes a running or
  /// finished pass DROP its result instead of repainting (start / clear /
  /// preview-off).
  private func cancelLiveColourJobs() {
    liveColourJobSeq += 1
  }

  /// The currently tracked planes as the contract's {nx,ny,nz,cx,cy,cz} maps
  /// (Android LiveVectorizeCodec.planeMaps parity): the plane's +Y axis
  /// transformed by the anchor transform is the normal (ARKit orients plane
  /// anchors with local +Y as the plane normal — same layout ARCore uses),
  /// the anchor transform's translation is the centre. At most
  /// [maxLivePlanes].
  private func livePlaneMaps() -> [[String: Double]] {
    var out: [[String: Double]] = []
    out.reserveCapacity(min(planeAnchors.count, maxLivePlanes))
    for p in planeAnchors.values {
      guard out.count < maxLivePlanes else { break }
      let t = p.transform
      let n = t * SIMD4<Float>(0, 1, 0, 0)
      let c = t.columns.3
      out.append([
        "nx": Double(n.x), "ny": Double(n.y), "nz": Double(n.z),
        "cx": Double(c.x), "cy": Double(c.y), "cz": Double(c.z),
      ])
    }
    return out
  }

  /// Attach the live-vectorize snapshot keys (Android LiveVectorizeCodec.
  /// liveExtras parity) to the throttled progress event — called ONLY when
  /// `start` ran with `liveVectorize: true` and tracking is normal:
  ///   liveSeq, livePointCount, livePoints (float32 LE xyz bytes),
  ///   livePlaneCount, livePlanes ({nx,ny,nz,cx,cy,cz} maps),
  ///   liveFeatureCount, liveFeaturePoints (float32 LE xyz bytes of the
  ///   robust feature-point means), cameraPosition, cameraForward.
  private func appendLiveExtras(to event: inout [String: Any], frame: ARFrame,
                                pointsSnapshot: (floats: [Float], normals: [Float],
                                                 count: Int)?) {
    let snapshot = pointsSnapshot ?? makeLivePointsSnapshot()
    let planes = livePlaneMaps()
    let featureFloats = featurePoints.snapshot()
    liveSeq += 1
    event["liveSeq"] = liveSeq
    event["livePointCount"] = snapshot.count
    event["livePoints"] = FlutterStandardTypedData(bytes: float32LeData(snapshot.floats))
    event["livePlaneCount"] = planes.count
    event["livePlanes"] = planes
    event["liveFeatureCount"] = featureFloats.count / 3
    event["liveFeaturePoints"] = FlutterStandardTypedData(bytes: float32LeData(featureFloats))
    // Camera pose at snapshot time (Android LiveSceneSnapshot parity): the
    // world position (transform column 3) and the −Z viewing direction of
    // the camera transform (a unit vector; normalised defensively).
    let t = frame.camera.transform
    let p = t.columns.3
    event["cameraPosition"] = [Double(p.x), Double(p.y), Double(p.z)]
    let fwd4 = t * SIMD4<Float>(0, 0, -1, 0)
    let fwdRaw = SIMD3<Float>(fwd4.x, fwd4.y, fwd4.z)
    let fwd = simd_length(fwdRaw) > 0 ? simd_normalize(fwdRaw) : SIMD3<Float>.zero
    event["cameraForward"] = [Double(fwd.x), Double(fwd.y), Double(fwd.z)]
  }

  /// float32 LITTLE-ENDIAN bytes of an XYZ float array — the wire format of
  /// the `livePoints`/`liveFeaturePoints` keys (Android
  /// FeaturePointCloud.xyzFloat32Bytes parity). Same encoding style as
  /// encodeStm1/encodeStc1 below.
  private func float32LeData(_ floats: [Float]) -> Data {
    var data = Data(capacity: floats.count * 4)
    for f in floats {
      var x = f.bitPattern.littleEndian
      data.append(Data(bytes: &x, count: 4))
    }
    return data
  }

  // MARK: - Frame recording (STR1 writer, Android parity)

  /// The recording's settings block — the values the capture actually uses,
  /// in the reader's (Android `CaptureSettings`) vocabulary:
  ///   mode/min/maxDepth  — the iOS applied preset (start() clamps to the
  ///                        LiDAR window; maxDepth > minDepth always holds).
  ///   voxelSize          — iOS applies NO TSDF voxel (ARKit's scene
  ///                        reconstruction resolution is OS-fixed), but the
  ///                        reader requires a positive value to replay, so
  ///                        the Android per-mode default is recorded.
  ///   integrationMode    — RAY_BAND (the shipped Android default; iOS has no
  ///                        TSDF of its own to be honest about).
  ///   minConfidence      — 0: LiDAR frames carry NO confidence image, so the
  ///                        honest setting disables HARD confidence gating
  ///                        (replay then weights these frames at full trust —
  ///                        minConfidence > 0 would discount every pixel by
  ///                        missingConfidenceWeight for a plane that can
  ///                        never exist).
  ///   everything else    — the Android defaults a replay expects.
  private func makeRecordingSettings() -> Str1Settings {
    let voxel: Float = appliedMode == "object" ? 0.005
        : (appliedMode == "outdoor" ? 0.05 : 0.03)
    let step: Int32 = appliedMode == "object" ? 1 : 2
    return Str1Settings(
      modeLabel: appliedMode,
      voxelSizeMeters: voxel,
      minDepthMeters: appliedMinDepth,
      maxDepthMeters: appliedMaxDepth,
      maxWeight: 25,
      hardVoxelCap: 1_500_000,
      depthStepPixels: step,
      minConfidence: 0,
      incidenceEnabled: true,
      minIncidenceCos: 0.15,
      edgeDrop: false,
      edgeWeight: 0.5,
      voxelCenter: false,
      liveSnapshotFrames: 30,
      edgeThresholdRelative: 0.02,
      edgeThresholdMinMeters: 0.006,
      missingConfidenceWeight: 0.5,
      rejectStalePoseDepthPairs: true,
      confidenceSoft: false,
      confidenceSoftExponent: 1.0,
      confidenceSoftFloor: 0.05,
      // VERSION 5 distance weight: iOS runs NO distance weight — the switch
      // stays off. The BAND is still written as Android's own default
      // 4 / 6 / 0.25, NOT zeros: the reader builds CaptureSettings from
      // these fields and its constructor demands start > 0, end ≥ start and
      // floor in 0..1 (FusionCore.kt:402–408) — a 0/0/0 band makes it refuse
      // the whole recording at its header (MEASURED, IosRecordingInteropTest).
      distanceWeightEnabled: false,
      distanceWeightStartMeters: 4,
      distanceWeightEndMeters: 6,
      distanceWeightFloor: 0.25)
  }

  /// Throttled per-frame append (at most one frame per 100 ms). Skips frames
  /// without LiDAR depth and frames while tracking is not `.normal`.
  private func recordFrameForRecording(_ recorder: FrameRecorder, _ frame: ARFrame) {
    let nanos = Int64(frame.timestamp * 1_000_000_000.0)
    if lastRecordedTimestampNanos != 0
        && nanos - lastRecordedTimestampNanos < 100_000_000 { return }
    guard isTrackingNormally(frame.camera) else { return } // SKIPPED, by design
    guard var record = makeFramePacketRecord(frame) else { return }
    recordingFrameSeq += 1
    record.packetId = Int64(recordingFrameSeq)
    do {
      try recorder.append(record)
      lastRecordedTimestampNanos = nanos
    } catch {
      // Counted in the recorder (appendFailures, then every later append
      // refuses); the capture continues with the evidence it has.
    }
  }

  /// ARFrame → the plain-data packet the encoder serialises. Nil when the
  /// frame carries no LiDAR depth (iOS 13.x, or a frame without
  /// sceneDepth/smoothedSceneDepth). Runs on the main thread; every pixel
  /// buffer is copied out while locked (ARKit recycles them next frame).
  private func makeFramePacketRecord(_ frame: ARFrame) -> FramePacketRecord? {
    guard #available(iOS 14.0, *) else { return nil }
    guard let arDepth = frame.sceneDepth ?? frame.smoothedSceneDepth else { return nil }

    // ── depth: Float32 metres → DEPTH16 (u16 little-endian millimetres,
    // 0 = invalid, clamped at 65535), tight rows. Out-of-window pixels are
    // kept raw — the replay applies the min/max window from the settings,
    // exactly like an Android DEPTH16 recording.
    let depthMap = arDepth.depthMap
    CVPixelBufferLockBaseAddress(depthMap, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(depthMap, .readOnly) }
    let dw = CVPixelBufferGetWidth(depthMap)
    let dh = CVPixelBufferGetHeight(depthMap)
    guard dw > 0, dh > 0, let dBase = CVPixelBufferGetBaseAddress(depthMap) else { return nil }
    let dRowBytes = CVPixelBufferGetBytesPerRow(depthMap)
    var depth16 = [UInt8](repeating: 0, count: dw * dh * 2)
    for row in 0..<dh {
      let src = dBase.advanced(by: row * dRowBytes).assumingMemoryBound(to: Float32.self)
      var o = row * dw * 2
      for col in 0..<dw {
        let z = src[col]
        var mm: UInt16 = 0
        if z.isFinite && z > 0 {
          let rounded = Int((z * 1000.0).rounded())
          if rounded >= 1 { mm = UInt16(min(rounded, 65535)) }
        }
        depth16[o] = UInt8(mm & 0xFF)
        depth16[o + 1] = UInt8(mm >> 8)
        o += 2
      }
    }

    // ── camera colour: nearest-neighbour subsample of the captured image by
    // an integer stride so the stored luma is ~640 wide. Stored luma dims are
    // rounded down to EVEN so the chroma planes (exactly half the stored luma
    // dims — the reader indexes them at (x/2, y/2)) never need a row/col the
    // source cannot provide. Tight rows, pixelStride 1, separate U/V planes
    // de-interleaved from ARKit's interleaved CbCr.
    let img = frame.capturedImage
    let iw = CVPixelBufferGetWidth(img)
    let ih = CVPixelBufferGetHeight(img)
    let stride = max(1, iw / 640)
    let yw = (iw / stride) & ~1
    let yh = (ih / stride) & ~1
    let cw = yw / 2
    let ch = yh / 2
    CVPixelBufferLockBaseAddress(img, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(img, .readOnly) }
    guard yw > 0, yh > 0, cw > 0, ch > 0,
          let yBase = CVPixelBufferGetBaseAddressOfPlane(img, 0),
          let cBase = CVPixelBufferGetBaseAddressOfPlane(img, 1) else { return nil }
    let yRowBytes = CVPixelBufferGetBytesPerRowOfPlane(img, 0)
    let cRowBytes = CVPixelBufferGetBytesPerRowOfPlane(img, 1)
    let ySrc = yBase.assumingMemoryBound(to: UInt8.self)
    let cSrc = cBase.assumingMemoryBound(to: UInt8.self)
    var yPlane = [UInt8](repeating: 0, count: yw * yh)
    var uPlane = [UInt8](repeating: 0, count: cw * ch)
    var vPlane = [UInt8](repeating: 0, count: cw * ch)
    for j in 0..<yh {
      let srcRow = ySrc.advanced(by: (j * stride) * yRowBytes)
      var o = j * yw
      for i in 0..<yw {
        yPlane[o] = srcRow[i * stride]
        o += 1
      }
    }
    // The chroma plane is interleaved Cb,Cr (8-bit bi-planar 420 — both the
    // VideoRange and FullRange captured formats): U takes the Cb byte,
    // V the Cr byte, sampled at the same integer stride.
    for j in 0..<ch {
      let srcRow = cSrc.advanced(by: (j * stride) * cRowBytes)
      var o = j * cw
      for i in 0..<cw {
        let x = i * stride * 2 // 2 bytes per chroma sample
        uPlane[o] = srcRow[x]
        vPlane[o] = srcRow[x + 1]
        o += 1
      }
    }
    let yuv = FrameYuvRecord.tight(y: yPlane, u: uPlane, v: vPlane,
                                   width: Int32(yw), height: Int32(yh))

    // ── pose: ARCamera.transform is world-from-camera (column 3 = position).
    // ASSUMPTION (mirrors ARCore's FramePose convention): the ARKit camera
    // space is right-handed +Y up with forward −Z (+Z toward the viewer) and
    // ARKit's world is right-handed gravity-aligned +Y up — the same axes
    // ARCore uses, so translation and quaternion are written unchanged.
    let cam = frame.camera
    let t = cam.transform
    let pose = FramePoseRecord.make(
      translation: (t.columns.3.x, t.columns.3.y, t.columns.3.z),
      // simd columns.0 = (m00, m10, m20): row-major entries below.
      r00: t.columns.0.x, r01: t.columns.1.x, r02: t.columns.2.x,
      r10: t.columns.0.y, r11: t.columns.1.y, r12: t.columns.2.y,
      r20: t.columns.0.z, r21: t.columns.1.z, r22: t.columns.2.z)

    // ── intrinsics: ARCamera.intrinsics are in capturedImage pixels; the
    // depth map shares the captured image's field of view.
    let intr = cam.intrinsics
    let refW = Float(cam.imageResolution.width)
    let refH = Float(cam.imageResolution.height)
    let depthIntr = IntrinsicsRecord(
      fx: intr[0][0] * Float(dw) / refW,
      fy: intr[1][1] * Float(dh) / refH,
      cx: intr[2][0] * Float(dw) / refW,
      cy: intr[2][1] * Float(dh) / refH,
      width: Int32(dw), height: Int32(dh))
    // Stored (subsampled) image intrinsics: divided by the subsample stride.
    let cpuIntr = IntrinsicsRecord(
      fx: intr[0][0] / Float(stride),
      fy: intr[1][1] / Float(stride),
      cx: intr[2][0] / Float(stride),
      cy: intr[2][1] / Float(stride),
      width: Int32(yw), height: Int32(yh))

    // ── depth → stored-camera-image pixel grid (the Android replay's colour
    // lookup): the same pinhole mapping through the two intrinsic sets.
    var uv = [Float](repeating: 0, count: dw * dh * 2)
    let sx = cpuIntr.fx / depthIntr.fx
    let sy = cpuIntr.fy / depthIntr.fy
    let ox = cpuIntr.cx - depthIntr.cx * sx
    let oy = cpuIntr.cy - depthIntr.cy * sy
    for v in 0..<dh {
      var o = v * dw * 2
      for u in 0..<dw {
        uv[o] = Float(u) * sx + ox
        uv[o + 1] = Float(v) * sy + oy
        o += 2
      }
    }

    // ── light estimate (contract 4a light section, lightMode 1): the plain
    // values the recorder stores — extraction stays in the plugin, the
    // recorder takes plain values (ARLightEstimate + ARCamera exposure).
    var light: Str1LightRecord?
    if let est = frame.lightEstimate {
      light = Str1LightRecord(
        ambientIntensity: Float(est.ambientIntensity),
        colorTemperature: Float(est.ambientColorTemperature),
        exposureNanos: exposureNanos(cam),
        exposureOffset: cam.exposureOffset)
    }

    // ── second depth map (contract 4a): the smoothed scene depth when the
    // start argument `recordSmoothedDepth` was true. Same u16-millimetre
    // conversion as the first map, 0 = invalid. ARKit provides ONE
    // intrinsics set for scene depth (the camera intrinsics scaled to the
    // map resolution — there is no separate smoothed-depth intrinsics), so
    // this section carries the frame's depth intrinsics for the smoothed
    // map too.
    var depth2: Str1Depth2Record?
    if recordSmoothedDepth, let smoothed = frame.smoothedSceneDepth {
      depth2 = makeDepth2Record(smoothed.depthMap, intr: depthIntr)
    }

    // ── timestamps: an ARFrame carries ONE timestamp for camera + depth
    // (honest: all three fields store it). Tracking: only .normal frames get
    // here, so the state is always TRACKING (0).
    let ts = Int64(frame.timestamp * 1_000_000_000.0)

    // ── floor pose correction (I-3, contract 4a pose-fix section): the
    // corrected pose the fusion uses, plus the floor it came from. The
    // block's own `pose` above stays the pose ARKit gave (contract: "The
    // block's own pose stays the pose the platform gave"). The section is
    // ABSENT (flag 0) while `poseCorrection` is off, or no floor is known
    // yet — no fit, no anchor, nothing carried over: before the first
    // estimate there is nothing to correct with. The fit reads the SAME
    // raw depth map the DEPTH16 section above encoded (finite, > 0 — the
    // min/max window stays a replay-time setting and does not gate the fit).
    var poseFix: Str1PoseCorrectionRecord?
    if poseCorrection {
      var depthFloats = [Float](repeating: 0, count: dw * dh)
      for row in 0..<dh {
        let src = dBase.advanced(by: row * dRowBytes).assumingMemoryBound(to: Float32.self)
        depthFloats.replaceSubrange(row * dw..<(row + 1) * dw,
                                    with: UnsafeBufferPointer(start: src, count: dw))
      }
      if let plane = updateFloor(
          depth: depthFloats, width: dw, height: dh,
          fx: depthIntr.fx, fy: depthIntr.fy, cx: depthIntr.cx, cy: depthIntr.cy,
          tx: pose.tx, ty: pose.ty, tz: pose.tz,
          qx: pose.qx, qy: pose.qy, qz: pose.qz, qw: pose.qw,
          anchors: frame.anchors) {
        let c = FloorEstimator.correctedPose(
          pose.tx, pose.ty, pose.tz, pose.qx, pose.qy, pose.qz, pose.qw,
          floor: plane, referenceHeight: floorReferenceHeight)
        poseFix = Str1PoseCorrectionRecord(
          tx: c.tx, ty: c.ty, tz: c.tz, qx: c.qx, qy: c.qy, qz: c.qz, qw: c.qw,
          nx: plane.nx, ny: plane.ny, nz: plane.nz,
          floorOffset: plane.offset,
          source: plane.source, inliers: plane.inliers)
      }
    }

    return FramePacketRecord(
      packetId: 0, // assigned by the caller (1-based)
      frameTimestampNanos: ts,
      depthTimestampNanos: ts,
      cameraTimestampNanos: ts,
      trackingState: 0,
      pose: pose,
      depthIntrinsics: depthIntr,
      cpuIntrinsics: cpuIntr,
      depth16: depth16,
      depthWidth: Int32(dw),
      depthHeight: Int32(dh),
      depthRowStride: Int32(dw * 2),
      confidence: nil, // Apple provides no confidence image — absent, like Android's missing-confidence representation
      confidenceRowStride: 0,
      cameraYuv: yuv,
      depthToCameraPixels: uv,
      light: light,
      poseCorrection: poseFix,
      depth2: depth2)
  }

  // MARK: - Fusion (I-2, contract section 1: the scan is the fused voxels)

  /// One frame's fusion job input: plain arrays copied on the main thread
  /// while ARKit's buffers are alive; the fusion queue reads nothing else.
  /// The pose is ARKit's RAW pose — the fusion job applies the floor
  /// correction (I-3) on top, exactly what the recording's pose-fix section
  /// stores — world-from-camera, translation + quaternion.
  private struct FusionInput {
    let depth: [Float]
    let width: Int
    let height: Int
    let fx: Float
    let fy: Float
    let cx: Float
    let cy: Float
    let tx: Float
    let ty: Float
    let tz: Float
    let qx: Float
    let qy: Float
    let qz: Float
    let qw: Float
    /// ARKit confidence 0/1/2 per depth pixel, or nil (map absent — every
    /// sample then counts at confidence 1).
    let confidence: [UInt8]?
  }

  /// ARFrame.timestamp (nanos) of the last FUSED frame — the fusion's own
  /// ≤10 fps throttle, independent of the recording's (a session without a
  /// recording fuses too; a recording must not change what a fused scan saw).
  private var lastFusedTimestampNanos: Int64 = 0

  // ── floor state (I-3) — MAIN THREAD ONLY (didUpdate; both call sites of
  // updateFloor run there, so the state needs no lock) ──
  /// The last ACCEPTED floor fit (contract 4a source 1 or 2). Frames with
  /// neither a fit nor an anchor carry this over (source 0 — the values
  /// travel unchanged). `nil` until the first accepted estimate.
  private var lastFloorFit: FloorPlane?
  /// The capture's ONE floor height: the offset of the FIRST accepted fit of
  /// THIS capture (reset per capture by `resetFloorState()` — the plugin
  /// outlives captures, and a new ARSession has a new world origin, so the
  /// previous capture's floor height means nothing in it). Every frame's
  /// correction shifts its own floor onto this height, so the fused scan
  /// sits at one level even when single-frame fits wobble.
  /// `nil` → corrections turn only (no shift) until the first fit lands.
  private var floorReferenceHeight: Float?
  /// Fused frames whose applied correction came from each source code
  /// (contract 4a: 1 the frame's own depth, 2 the platform's horizontal
  /// plane, 0 carried over) — the diagnostics' "frames with a correction,
  /// by source". Counted at the FUSION call site of `updateFloor`, one
  /// entry per fused frame, so the three entries sum to ≤ `framesFused`
  /// (frames before the first estimate correct nothing). Main thread only,
  /// like the rest of the floor state.
  private var floorFramesBySource = [Int32](repeating: 0, count: 3)

  /// Per-frame fusion feed (I-2): at most 10 fused frames per second,
  /// .normal-tracking only, frames that carry LiDAR depth only — a .limited
  /// pose would put drifted points into the scan, exactly why the recording
  /// and the keyframe ring skip them. Builds NO recording sections (no
  /// DEPTH16, no subsampled YUV, no depth→camera grid — the fusion needs
  /// none of them) and hands one bounded job to the fusion queue.
  private func fuseFrame(_ frame: ARFrame) {
    guard let fuser = voxelFuser else { return }
    guard isTrackingNormally(frame.camera) else { return }
    let nanos = Int64(frame.timestamp * 1_000_000_000.0)
    if lastFusedTimestampNanos != 0
        && nanos - lastFusedTimestampNanos < 100_000_000 { return }
    guard let input = makeFusionInput(frame) else { return }
    lastFusedTimestampNanos = nanos
    // I-3: the floor correction of THIS frame, decided on the main thread —
    // the job below only applies the pure correctedPose. nil (`poseCorrection`
    // off, or no floor known yet) → the job fuses with the raw pose.
    var floor: FloorPlane?
    var reference: Float?
    if poseCorrection {
      floor = updateFloor(
        depth: input.depth, width: input.width, height: input.height,
        fx: input.fx, fy: input.fy, cx: input.cx, cy: input.cy,
        tx: input.tx, ty: input.ty, tz: input.tz,
        qx: input.qx, qy: input.qy, qz: input.qz, qw: input.qw,
        anchors: frame.anchors)
      reference = floorReferenceHeight
      if let f = floor { floorFramesBySource[Int(f.source)] += 1 }
    }
    enqueueFusionJob(fuser, frame, input, floor: floor, referenceHeight: reference)
  }

  /// Fusion-only extraction: the plain arrays of ONE frame — Float32-metres
  /// depth (a private copy: the buffer unlocks when this returns; the job
  /// runs later, off the main thread), ARKit's confidence map (0/1/2 — iOS
  /// has one, unlike the Android recordings), the pose and the depth
  /// intrinsics (the camera intrinsics scaled to THIS depth map's
  /// resolution — the same values the packet stores).
  private func makeFusionInput(_ frame: ARFrame) -> FusionInput? {
    guard #available(iOS 14.0, *) else { return nil }
    guard let arDepth = frame.sceneDepth ?? frame.smoothedSceneDepth else { return nil }
    let depthMap = arDepth.depthMap
    CVPixelBufferLockBaseAddress(depthMap, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(depthMap, .readOnly) }
    let dw = CVPixelBufferGetWidth(depthMap)
    let dh = CVPixelBufferGetHeight(depthMap)
    guard dw > 0, dh > 0, let dBase = CVPixelBufferGetBaseAddress(depthMap) else { return nil }
    let dRowBytes = CVPixelBufferGetBytesPerRow(depthMap)
    var depth = [Float](repeating: 0, count: dw * dh)
    for row in 0..<dh {
      let src = dBase.advanced(by: row * dRowBytes).assumingMemoryBound(to: Float32.self)
      depth.replaceSubrange(row * dw..<(row + 1) * dw,
                            with: UnsafeBufferPointer(start: src, count: dw))
    }
    var confidence: [UInt8]?
    if let confMap = arDepth.confidenceMap {
      CVPixelBufferLockBaseAddress(confMap, .readOnly)
      defer { CVPixelBufferUnlockBaseAddress(confMap, .readOnly) }
      let cw = CVPixelBufferGetWidth(confMap)
      let ch = CVPixelBufferGetHeight(confMap)
      if cw == dw, ch == dh, let cBase = CVPixelBufferGetBaseAddress(confMap) {
        let cRowBytes = CVPixelBufferGetBytesPerRow(confMap)
        var conf = [UInt8](repeating: 2, count: dw * dh)
        for row in 0..<dh {
          let src = cBase.advanced(by: row * cRowBytes).assumingMemoryBound(to: UInt8.self)
          conf.replaceSubrange(row * dw..<(row + 1) * dw,
                               with: UnsafeBufferPointer(start: src, count: dw))
        }
        confidence = conf
      }
    }
    let cam = frame.camera
    let intr = cam.intrinsics
    let refW = Float(cam.imageResolution.width)
    let refH = Float(cam.imageResolution.height)
    let t = cam.transform
    // The quaternion, extracted the SAME way the recording's packet pose is
    // (FramePoseRecord.make, Shepperd). Both consumers — the fusion job and
    // the pose-fix section — correct THIS pose to the floor downstream, with
    // the same pure correctedPose, so a replay lands where the live scan did.
    let pose = FramePoseRecord.make(
      translation: (t.columns.3.x, t.columns.3.y, t.columns.3.z),
      r00: t.columns.0.x, r01: t.columns.1.x, r02: t.columns.2.x,
      r10: t.columns.0.y, r11: t.columns.1.y, r12: t.columns.2.y,
      r20: t.columns.0.z, r21: t.columns.1.z, r22: t.columns.2.z)
    return FusionInput(
      depth: depth, width: dw, height: dh,
      fx: intr[0][0] * Float(dw) / refW,
      fy: intr[1][1] * Float(dh) / refH,
      cx: intr[2][0] * Float(dw) / refW,
      cy: intr[2][1] * Float(dh) / refH,
      tx: pose.tx, ty: pose.ty, tz: pose.tz,
      qx: pose.qx, qy: pose.qy, qz: pose.qz, qw: pose.qw,
      confidence: confidence)
  }

  /// Hand ONE frame to the fusion queue. The sampler copies the 640-wide
  /// colour grid + its depth out of the frame NOW (`retainPixels: true`,
  /// ~0.66 MB — ARKit recycles the buffers); the job reads only plain data
  /// and this immutable sampler. The job captures the fuser INSTANCE, so a
  /// stale job of a superseded session can never fuse into the new
  /// session's fuser. The grey fallback is the exact one the legacy cloud
  /// writes for an unseen point (`fuseCloudToBlob`: ?? (128, 128, 128)).
  private func enqueueFusionJob(_ fuser: VoxelFuser, _ frame: ARFrame,
                                _ input: FusionInput,
                                floor: FloorPlane?, referenceHeight: Float?) {
    let sampler = ColorSampler(frame: frame, retainPixels: true)
    fusionQueue.async { [self, fuser, sampler, input, floor, referenceHeight] in
      // I-3: the CORRECTED pose when a floor is known — the same pure
      // FloorEstimator.correctedPose the recording's pose-correction section
      // stores, so a replay fuses exactly where the live scan did.
      var pose = (input.tx, input.ty, input.tz, input.qx, input.qy, input.qz, input.qw)
      if let f = floor {
        let c = FloorEstimator.correctedPose(
          input.tx, input.ty, input.tz, input.qx, input.qy, input.qz, input.qw,
          floor: f, referenceHeight: referenceHeight)
        pose = (c.tx, c.ty, c.tz, c.qx, c.qy, c.qz, c.qw)
      }
      fuser.addFrame(
        depth: input.depth, width: input.width, height: input.height,
        fx: input.fx, fy: input.fy, cx: input.cx, cy: input.cy,
        tx: pose.0, ty: pose.1, tz: pose.2,
        qx: pose.3, qy: pose.4, qz: pose.5, qw: pose.6,
        confidence: input.confidence,
        colourAt: { x, y, z in
          sampler.color(atWorld: SIMD3<Float>(x, y, z)) ?? (128, 128, 128)
        })
    }
  }

  // MARK: - Floor pose correction (I-3, plan R5, contract 4a)

  /// Per-capture reset of the floor state (review M2): the plugin is
  /// registered once and outlives captures, and every capture runs a NEW
  /// ARSession with a new world origin, so the previous capture's floor fit
  /// and reference height mean nothing in it — carrying them over would put
  /// every later capture's frames on the FIRST capture's floor. Called from
  /// `start()` and at the end of `tearDownSession()`.
  private func resetFloorState() {
    lastFloorFit = nil
    floorReferenceHeight = nil
    floorFramesBySource = [Int32](repeating: 0, count: 3)
  }

  /// One floor-estimate step of the session state (MAIN thread — the
  /// recording's `makeFramePacketRecord` and the fusion's `fuseFrame` both
  /// call it, sequentially, from `didUpdate`). Tries, in contract 4a's
  /// order: the frame's own depth fit (source 1) when depth samples are
  /// given; else a horizontal plane anchor (source 2); else the last
  /// accepted fit carried over (source 0 — values unchanged). An accepted
  /// fit replaces `lastFloorFit` and, ONCE per CAPTURE, fixes
  /// `floorReferenceHeight`. Returns the plane to correct with, or nil when
  /// `poseCorrection` is off or no floor is known yet (then the frame fuses
  /// uncorrected and the recording's pose-fix section stays absent).
  private func updateFloor(depth: [Float]?, width: Int, height: Int,
                           fx: Float, fy: Float, cx: Float, cy: Float,
                           tx: Float, ty: Float, tz: Float,
                           qx: Float, qy: Float, qz: Float, qw: Float,
                           anchors: [ARAnchor]) -> FloorPlane? {
    guard poseCorrection else { return nil }
    // 1. The frame's own depth (source 1).
    var plane: FloorPlane?
    if let d = depth {
      plane = FloorEstimator.fitFromDepth(
        depth: d, width: width, height: height,
        fx: fx, fy: fy, cx: cx, cy: cy,
        tx: tx, ty: ty, tz: tz, qx: qx, qy: qy, qz: qz, qw: qw)
    }
    // 2. The platform's horizontal plane anchors (source 2) — when this
    //    frame's depth gave no fit.
    if plane == nil {
      plane = horizontalPlaneFromAnchors(anchors)
    }
    // 3. Accept, or carry the last accepted fit over (source 0).
    if let accepted = plane {
      lastFloorFit = accepted
      if floorReferenceHeight == nil { floorReferenceHeight = accepted.offset }
      return accepted
    }
    if var carried = lastFloorFit {
      carried.source = 0
      carried.inliers = 0
      return carried
    }
    return nil
  }

  /// ARKit's plane anchors → one floor estimate (contract 4a source 2). The
  /// FIRST up-facing horizontal anchor wins. The check is geometric, not a
  /// `.horizontal`/`.upward` enum compare: the alignment constants changed
  /// meaning across iOS versions (a modern floor anchor reports `.upward`,
  /// an old one `.horizontal`), while the world normal is the same fact on
  /// every version. A ceiling anchor's normal points DOWN (ny ≤ 0) and is
  /// refused — it is not a floor; a wall's normal is horizontal (ny ≈ 0).
  /// The 45° tilt bound is the fit's own `maxTiltDegrees`. inliers 0: no
  /// fit ran (contract: "inliers … 0 when carried over" — a platform plane
  /// likewise carries none).
  private func horizontalPlaneFromAnchors(_ anchors: [ARAnchor]) -> FloorPlane? {
    for anchor in anchors {
      guard let plane = anchor as? ARPlaneAnchor else { continue }
      let t = plane.transform
      // ARPlaneAnchor's local Y is the plane normal → world normal is
      // transform column 1.
      let nx = Float(t.columns.1.x), ny = Float(t.columns.1.y), nz = Float(t.columns.1.z)
      let len = (nx * nx + ny * ny + nz * nz).squareRoot()
      guard len > 1e-9 else { continue }
      let nyu = ny / len
      guard nyu >= cos(45 * Float.pi / 180) else { continue } // up-facing within 45°
      let s = 1 / len
      let u = (nx * s, ny * s, nz * s)
      // The anchor's origin sits ON its plane → offset = dot(n, origin).
      let p = (Float(t.columns.3.x), Float(t.columns.3.y), Float(t.columns.3.z))
      return FloorPlane(nx: u.0, ny: u.1, nz: u.2,
                        offset: u.0 * p.0 + u.1 * p.1 + u.2 * p.2,
                        source: 2, inliers: 0)
    }
    return nil
  }

  /// `ARCamera.exposureDuration` (TimeInterval seconds in Swift) as whole
  /// nanoseconds; 0 when the value is not a valid positive time (contract
  /// 4a: "0 when absent").
  private func exposureNanos(_ cam: ARCamera) -> Int64 {
    let s = cam.exposureDuration
    guard s.isFinite, s > 0 else { return 0 }
    return Int64((s * 1_000_000_000.0).rounded())
  }

  /// Float32-metres depth map → the contract 4a second-depth record: u16
  /// little-endian millimetres, 0 = invalid, clamped at 65535 — the EXACT
  /// conversion `makeFramePacketRecord` applies to the first depth map.
  /// Tight rows (rowStride == width * 2).
  private func makeDepth2Record(_ map: CVPixelBuffer,
                                intr: IntrinsicsRecord) -> Str1Depth2Record? {
    CVPixelBufferLockBaseAddress(map, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
    let w = CVPixelBufferGetWidth(map)
    let h = CVPixelBufferGetHeight(map)
    guard w > 0, h > 0, let base = CVPixelBufferGetBaseAddress(map) else { return nil }
    let rowBytes = CVPixelBufferGetBytesPerRow(map)
    let rowStride = w * 2
    var data = [UInt8](repeating: 0, count: w * h * 2)
    for row in 0..<h {
      let src = base.advanced(by: row * rowBytes).assumingMemoryBound(to: Float32.self)
      var o = row * rowStride
      for col in 0..<w {
        let z = src[col]
        var mm: UInt16 = 0
        if z.isFinite && z > 0 {
          let rounded = Int((z * 1000.0).rounded())
          if rounded >= 1 { mm = UInt16(min(rounded, 65535)) }
        }
        data[o] = UInt8(mm & 0xFF)
        data[o + 1] = UInt8(mm >> 8)
        o += 2
      }
    }
    return Str1Depth2Record(width: Int32(w), height: Int32(h),
                            rowStride: Int32(rowStride),
                            fx: intr.fx, fy: intr.fy, cx: intr.cx, cy: intr.cy,
                            data: data)
  }

  /// Close the open recording (finish only): flush, durable sync, atomic
  /// rename to `frames.str1`, meta json. Returns the healthy final path or
  /// nil (failure counted in the recorder's stats; capture unaffected).
  private func closeRecordingLocked() -> String? {
    guard let rec = frameRecorder else { return nil }
    frameRecorder = nil
    let path = rec.close()
    recordingStatsJson = rec.stats.toJson()
    return path
  }

  /// Android diagnostics parity: the OPEN recorder's live stats win
  /// (checkpoint), then the stats captured at close/abort, then JSON null.
  private var recordingStatsForDiagnostics: String? {
    if let rec = frameRecorder { return rec.stats.toJson() }
    return recordingStatsJson
  }

  // MARK: - Finalize → result map

  /// A value-type copy of ONE ARMeshAnchor's geometry, taken on the main
  /// thread (see snapshotMeshAnchors): the background encode never touches an
  /// ARKit object, only these plain arrays.
  /// Internal (not private) so the fusion self-test (DeviceAccess.swift) can
  /// build a synthetic snapshot of the same shape and drive the SAME packing
  /// path a finish uses.
  struct MeshAnchorSnapshot {
    let transform: simd_float4x4
    /// Anchor-space xyz, 3 floats per vertex (same order as the geometry).
    let positions: [Float]
    /// Anchor-space xyz normals, 3 floats per vertex.
    let normals: [Float]
    /// The raw face index bytes, exactly as ARKit laid them out
    /// (`bytesPerIndex` bytes per index, little-endian).
    let faceBytes: [UInt8]
    let bytesPerIndex: Int
  }

  /// Everything a finish/checkpoint RESULT is built from, copied ON THE MAIN
  /// THREAD before the session state can change again. After this returns,
  /// the background encoder reads only this snapshot: plain arrays plus
  /// ColorSampler instances, which are immutable after init (all `let`, deep
  /// pixel copies) and therefore safe to read from another thread.
  private struct ResultSnapshot {
    let samplers: [ColorSampler]
    let anchors: [MeshAnchorSnapshot]
    let cloudBlob: Data?
    /// "fused-voxels" exactly when the fused cloud carries ≥ 1 point and
    /// replaced `cloudBlob` (contract section 1) — the key is ABSENT
    /// otherwise, so a fusion-off or empty-fusion result keeps the legacy
    /// shape Dart already reads.
    let cloudOrigin: String?
    let planesJson: String?
    let diagnosticsJson: String
    /// The closed `frames.str1` path when a finish linked a healthy recording
    /// (checkpoint never carries one — the recording stays open there).
    let recordingPath: String?
  }

  /// Copy the geometry of every accumulated mesh anchor into plain arrays.
  /// Runs on the main thread; the copies are memcpys of the vertex/normal/
  /// face buffers, cheap next to the per-vertex colour lookup they feed.
  private func snapshotMeshAnchors() -> [MeshAnchorSnapshot] {
    var out: [MeshAnchorSnapshot] = []
    out.reserveCapacity(meshAnchors.count)
    for anchor in meshAnchors.values {
      let geo = anchor.geometry
      let vBuf = geo.vertices
      let nBuf = geo.normals
      let fBuf = geo.faces
      let vCount = vBuf.count
      var positions = [Float](repeating: 0, count: vCount * 3)
      var normals = [Float](repeating: 0, count: vCount * 3)
      if vCount > 0 {
        let vPtr = vBuf.buffer.contents().advanced(by: vBuf.offset)
        let nPtr = nBuf.buffer.contents().advanced(by: nBuf.offset)
        for i in 0..<vCount {
          let v = vPtr.advanced(by: i * vBuf.stride)
            .assumingMemoryBound(to: (Float, Float, Float).self).pointee
          positions[i * 3] = v.0; positions[i * 3 + 1] = v.1; positions[i * 3 + 2] = v.2
          let n = nPtr.advanced(by: i * nBuf.stride)
            .assumingMemoryBound(to: (Float, Float, Float).self).pointee
          normals[i * 3] = n.0; normals[i * 3 + 1] = n.1; normals[i * 3 + 2] = n.2
        }
      }
      let faceByteCount = fBuf.count * fBuf.indexCountPerPrimitive * fBuf.bytesPerIndex
      var faceBytes = [UInt8](repeating: 0, count: faceByteCount)
      if faceByteCount > 0 {
        // ARGeometryElement has no `offset` (unlike ARGeometrySource): the
        // index buffer starts at the start of its metal buffer.
        let fPtr = fBuf.buffer.contents()
        faceBytes.withUnsafeMutableBytes { dst in
          if let base = dst.baseAddress {
            base.copyMemory(from: fPtr, byteCount: faceByteCount)
          }
        }
      }
      out.append(MeshAnchorSnapshot(transform: anchor.transform,
                                    positions: positions, normals: normals,
                                    faceBytes: faceBytes, bytesPerIndex: fBuf.bytesPerIndex))
    }
    return out
  }

  /// Every mesh face's WORLD centroid and raw `ARMeshClassification` value
  /// (I-4, contract section 3), from the session's mesh anchors — the same
  /// anchors `snapshotMeshAnchors()` copies for the mesh blob. MAIN thread
  /// only (reads ARKit's metal buffers); called from `snapshotForResult`
  /// before the encode moves to the background.
  /// The per-face class lives in the geometry's `classification` source: one
  /// UInt8 byte per face (Apple's `ARMeshGeometry.classification` layout,
  /// read by `MeshFaceClass.rawFaceClass`; a layout that is not one byte
  /// per component returns nil and this anchor contributes no faces) — an
  /// ARKit without classification data (or an anchor without it) contributes
  /// no faces and the points stay at code 0. The indices are little-endian
  /// `bytesPerIndex`-byte integers, exactly what the mesh snapshot's
  /// `faceBytes` carry. NOT MEASURED: the O(faces) pass at finish (a scan's
  /// mesh holds tens of thousands of triangles) and the classification
  /// quality itself — both need a LiDAR phone.
  private func snapshotMeshFaceClasses() -> [MeshFaceClass] {
    var out: [MeshFaceClass] = []
    out.reserveCapacity(meshAnchors.count * 1024)
    for anchor in meshAnchors.values {
      let geo = anchor.geometry
      let fBuf = geo.faces
      let faceCount = fBuf.count
      guard faceCount > 0 else { continue }
      // `classification` is declared nullable in some SDK revisions and
      // non-nullable in others; the explicit annotation compiles either way.
      let clsOpt: ARGeometrySource? = geo.classification
      guard let clsBuf = clsOpt, clsBuf.count >= faceCount, clsBuf.stride > 0,
            clsBuf.buffer.length >= clsBuf.offset + clsBuf.stride * clsBuf.count else { continue }
      let vBuf = geo.vertices
      let vCount = vBuf.count
      guard vCount >= 3 else { continue }
      let world = anchor.transform // anchor-space → world
      let vBase = vBuf.buffer.contents().advanced(by: vBuf.offset)
      let cBase = clsBuf.buffer.contents().advanced(by: clsBuf.offset)
      let clsStride = clsBuf.stride
      let perPrim = fBuf.indexCountPerPrimitive // 3: ARKit meshes are triangles
      let bpi = fBuf.bytesPerIndex
      let iBase = fBuf.buffer.contents()
      out.reserveCapacity(out.count + faceCount)
      for fi in 0..<faceCount {
        var sumX: Float = 0, sumY: Float = 0, sumZ: Float = 0
        var ok = true
        for k in 0..<perPrim {
          let vi: Int
          switch bpi {
          case 2:
            vi = Int(iBase.advanced(by: (fi * perPrim + k) * 2)
                       .assumingMemoryBound(to: UInt16.self).pointee)
          case 4:
            vi = Int(iBase.advanced(by: (fi * perPrim + k) * 4)
                       .assumingMemoryBound(to: UInt32.self).pointee)
          default:
            vi = -1
          }
          guard vi >= 0, vi < vCount else { ok = false; break }
          let v = vBase.advanced(by: vi * vBuf.stride)
            .assumingMemoryBound(to: (Float, Float, Float).self).pointee
          sumX += v.0; sumY += v.1; sumZ += v.2
        }
        guard ok else { continue }
        let n = Float(perPrim)
        let c = world * simd_float4(sumX / n, sumY / n, sumZ / n, 1)
        // One byte per face (Apple's documented classification layout); a
        // layout that is not one 1-byte component per vector → rawFaceClass
        // answers nil and the `continue` below skips THIS ONE face — such a
        // layout would fail every face of the anchor alike, each only after
        // its centroid was computed (no phone has reported one).
        guard let raw = MeshFaceClass.rawFaceClass(
          UnsafeRawPointer(cBase), faceIndex: fi,
          bytesPerComponent: clsBuf.format == .uchar ? 1 : 0,
          componentsPerVector: clsBuf.componentsPerVector,
          stride: clsStride) else { continue }
        out.append(MeshFaceClass(cx: c.x, cy: c.y, cz: c.z,
                                 arClass: Int32(raw)))
      }
    }
    return out
  }

  /// Take the result snapshot on the main thread (main thread only).
  ///
  /// Color mesh verts from the WHOLE keyframe ring (each vertex gets the best
  /// view that saw it), not just the last frame — so the entire space is colored,
  /// not only the final field of view. Falls back to lastFrame if no keyframes.
  private func snapshotForResult() -> ResultSnapshot {
    var samplers = keyframes
    if samplers.isEmpty, let f = lastFrame { samplers = [ColorSampler(frame: f, retainPixels: true)] }
    // The point cloud reads the retained frame's depth pixel buffers and a
    // live (non-retained) ColorSampler, so it is fused HERE, on the main
    // thread, exactly as before; only the mesh fusion moves to the background.
    var cloudBlob = lastFrame.flatMap { fuseCloudToBlob(frame: $0) }
    // ── the fused cloud (I-2) REPLACES the last-frame cloud when it has at
    // least one point (contract section 1): drain the fusion queue first —
    // its jobs are enqueued from THIS queue (the main thread) and never hop
    // back, so a sync drain here cannot deadlock — then take the voxel
    // means. finish() is non-destructive: a checkpoint can come back for
    // more while the session keeps accumulating. Classification stays 0
    // until the mesh-face classifier (I-4) runs before the encode.
    var cloudOrigin: String? = nil
    if let fuser = voxelFuser {
      fusionQueue.sync {}
      var fused = fuser.finish()
      if fused.pointCount > 0 {
        // I-4 (contract section 3): every point gets the class of the
        // nearest mesh-face centroid within 0.10 m — ARKit's scene
        // reconstruction mesh, the SAME anchors the mesh blob below
        // encodes. No anchor, no classification data, or no face within
        // 0.10 m → 0 (the codes `finish()` already wrote). Main thread:
        // snapshotMeshFaceClasses reads ARKit's metal buffers.
        let pts: [(Float, Float, Float)] = (0..<fused.pointCount).map {
          (fused.positions[$0 * 3], fused.positions[$0 * 3 + 1],
           fused.positions[$0 * 3 + 2])
        }
        fused.classification = PointClassifier.classify(points: pts,
                                                        faces: snapshotMeshFaceClasses(),
                                                        radius: 0.10)
        cloudBlob = Data(encodeFusedStc1(fused))
        cloudOrigin = "fused-voxels"
      }
    }
    return ResultSnapshot(samplers: samplers,
                          anchors: snapshotMeshAnchors(),
                          cloudBlob: cloudBlob,
                          cloudOrigin: cloudOrigin,
                          planesJson: buildPlanesJson(),
                          diagnosticsJson: buildDiagnosticsJson(),
                          recordingPath: recordingFinalPath)
  }

  /// Fuse + encode the mesh snapshot on `encodeQueue`, then answer the method
  /// call on the main thread with the same result map as before:
  ///   id, quality, gravityAligned, mesh, pointCloud?, planes?, diagnostics,
  ///   recordingPath? (only when a finish closed a HEALTHY recording).
  private func deliverResult(from snapshot: ResultSnapshot, _ result: @escaping FlutterResult) {
    encodeQueue.async { [self] in
      let meshBlob = fuseMeshToBlob(samplers: snapshot.samplers, anchors: snapshot.anchors)
      DispatchQueue.main.async {
        var map: [String: Any] = [
          "id": UUID().uuidString,
          "quality": "lidar",
          "gravityAligned": true, // ARKit world Y is gravity-aligned
          "mesh": FlutterStandardTypedData(bytes: meshBlob),
        ]
        if let cloudBlob = snapshot.cloudBlob {
          map["pointCloud"] = FlutterStandardTypedData(bytes: cloudBlob)
        }
        if let origin = snapshot.cloudOrigin { map["pointCloudOrigin"] = origin }
        if let planesJson = snapshot.planesJson { map["planes"] = planesJson }
        map["diagnostics"] = snapshot.diagnosticsJson
        if let recordingPath = snapshot.recordingPath {
          map["recordingPath"] = recordingPath
        }
        result(map)
      }
    }
  }

  /// Close everything: the ARSession, the accumulated geometry/anchors, the
  /// keyframes — and restore the screen-idle behaviour (every exit path lands
  /// here: finish AND cancel). `checkpoint` deliberately does NOT call this.
  private func tearDownSession() {
    session?.pause()
    session = nil
    meshAnchors.removeAll()
    planeAnchors.removeAll()
    // The gate dies with the session: a stale true must not admit anchors
    // ahead of the next session's first frame verdict.
    lastFrameTrackingNormal = false
    lastFrame = nil
    keyframes.removeAll()
    lastKeyframePosition = nil
    lastKeyframeForward = nil
    checkpointLive = false
    userPaused = false
    sessionRunning = false
    lastState = nil
    // Live state dies with the session: no snapshot, no features, no
    // overlay — and every AR view detaches (a fresh never-run session
    // replaces ours so no stale camera frame lingers after finish/cancel).
    liveVectorize = false
    liveSeq = 0
    featurePoints.reset()
    // No in-flight colour pass may repaint points after this clear.
    cancelLiveColourJobs()
    clearLiveOverlay()
    forEachArView { v in
      v.clearSurfacePoints()
      v.detachSession()
    }
    UIApplication.shared.isIdleTimerDisabled = false
    // The floor state dies with the session too (see resetFloorState).
    resetFloorState()
  }

  // MARK: - Planes (ARPlaneAnchor → Android-collectPlanesJson shape)

  /// All structural planes ARKit tracked, as a JSON array matching the Android
  /// `collectPlanesJson` shape — the exact keys Dart's ScanPlaneInfo.fromJson
  /// reads:
  ///   type ("HORIZONTAL_UPWARD" | "HORIZONTAL_DOWNWARD" | "VERTICAL"),
  ///   cx/cy/cz (world centre), nx/ny/nz (plane normal),
  ///   extentX/extentZ (metric extents along the plane axes),
  ///   polygonVertices, polygon (flat world xyz triplets, present when ≥3).
  /// Classification honesty: type comes from ARKit's own alignment (+ normal
  /// sign for up/down horizontal); ARKit's finer classification (wall/window/
  /// door/…) has no Android counterpart and is not invented here.
  /// Returns nil when no planes were tracked — Dart then sees no `planes` key.
  private func buildPlanesJson() -> String? {
    guard !planeAnchors.isEmpty else { return nil }
    var arr: [[String: Any]] = []
    for p in planeAnchors.values {
      let t = p.transform
      let c = t * SIMD4<Float>(p.center.x, p.center.y, p.center.z, 1)
      // ARKit plane anchors are oriented with their local +Y as the plane
      // normal (X/Z lie in the plane) — the same layout ARCore's planes use.
      let n = t * SIMD4<Float>(0, 1, 0, 0)
      let ny = n.y
      let type: String
      switch p.alignment {
      case .vertical: type = "VERTICAL"
      default: type = ny >= 0 ? "HORIZONTAL_UPWARD" : "HORIZONTAL_DOWNWARD"
      }
      // Extent: width runs along the plane's local X, height along Z.
      // `planeExtent` exists from iOS 16; earlier systems expose `extent`
      // (deprecated but equivalent: x = width, z = height).
      var extentX: Float, extentZ: Float
      if #available(iOS 16.0, *) {
        extentX = p.planeExtent.width
        extentZ = p.planeExtent.height
      } else {
        extentX = p.extent.x
        extentZ = p.extent.z
      }
      var o: [String: Any] = [
        "type": type,
        "cx": Double(c.x), "cy": Double(c.y), "cz": Double(c.z),
        "nx": Double(n.x), "ny": Double(ny), "nz": Double(n.z),
        "extentX": Double(extentX),
        "extentZ": Double(extentZ),
      ]
      // Real outline geometry: the boundary polygon, transformed to world.
      // `boundaryVertices` is a plain array of SIMD3 points in the plane's
      // local frame.
      let boundary = p.geometry.boundaryVertices
      o["polygonVertices"] = boundary.count
      if boundary.count >= 3 {
        var poly: [Double] = []
        poly.reserveCapacity(boundary.count * 3)
        for v in boundary {
          let world = t * SIMD4<Float>(v.x, v.y, v.z, 1)
          poly.append(Double(world.x)); poly.append(Double(world.y)); poly.append(Double(world.z))
        }
        o["polygon"] = poly
      }
      arr.append(o)
    }
    guard JSONSerialization.isValidJSONObject(arr),
          let data = try? JSONSerialization.data(withJSONObject: arr) else { return nil }
    return String(data: data, encoding: .utf8)
  }

  /// Tracking state without `==`: ARCamera.TrackingState is a Swift enum with
  /// an associated value (`.limited(IRQuality)`) and gains `Equatable` only
  /// from iOS 16, so pattern matching is the one form that compiles everywhere.
  private func isTrackingNormally(_ camera: ARCamera) -> Bool {
    if case .normal = camera.trackingState { return true }
    return false
  }

  // MARK: - Diagnostics (Android diagnosticsJson parity, honest subset)

  /// A JSON STRING with the same top-level objects Android sends for the
  /// concepts iOS actually measures — nothing fabricated:
  ///   settings     — mode/voxel/min/max actually applied (voxelApplied=false:
  ///                  ARKit's reconstruction resolution is OS-fixed);
  ///   counters     — acquired = ARFrames seen this session,
  ///                  integrated = frames that contributed geometry;
  ///   sessionStats — durationMs/trackingMs/trackingLostTransitions/depthMs/
  ///                  freshDepthFrames (Android SessionStats key names);
  ///   recording    — the STR1 recording stats object (framesWritten/
  ///                  bytesWritten/appendFailures/closeFailures/complete),
  ///                  or null when this session never recorded
  ///                  (Android's last line, same shape and placement last).
  private func buildDiagnosticsJson() -> String {
    // The fusion block (I-2): what the fuser actually accumulated, plus the
    // effective configuration — a reader of the diagnostics sees the scan's
    // true provenance, not just the requested settings. Null when fusion is
    // off (fusionVoxelSize ≤ 0).
    var fusionJson = "null"
    if let fuser = voxelFuser {
      let s = fuser.stats
      fusionJson = "{\"voxelSize\":\(fusionVoxelSize)," +
          "\"voxelCap\":\(voxelCap)," +
          "\"framesFused\":\(s.framesFused)," +
          "\"samples\":\(s.samples)," +
          "\"voxels\":\(s.voxels)," +
          // "points": every occupied voxel emits exactly one mean point at
          // finish, so the fused cloud's point count IS the voxel count.
          "\"points\":\(s.voxels)," +
          "\"refusedVoxels\":\(s.refusedVoxels)," +
          "\"poseCorrection\":\(poseCorrection ? "true" : "false")"
      // I-3 floor state: the last estimate and the "frames with a
      // correction, by source" counts (index = contract 4a source code
      // 0/1/2; the three entries sum to ≤ framesFused — see the counter's
      // comment), plus the height every frame's correction shares.
      if let fit = lastFloorFit {
        fusionJson += ",\"floorSource\":\(fit.source)," +
            "\"floorInliers\":\(fit.inliers)," +
            "\"floorFrames\":[\(floorFramesBySource[0]),\(floorFramesBySource[1]),\(floorFramesBySource[2])]," +
            "\"floorReferenceHeight\":\(floorReferenceHeight.map { String($0) } ?? "null")}"
      } else {
        fusionJson += ",\"floorSource\":null,\"floorFrames\":[0,0,0],\"floorReferenceHeight\":null}"
      }
    }
    return "{\"settings\":\(settingsJson())," +
        "\"counters\":{\"acquired\":\(frameCount)," +
        "\"integrated\":\(sessionStats.freshDepthFrames)}," +
        // The object stays OPEN here: "recording" is its last member. (v0.15.4
        // closed it before "recording", which made every iPhone diagnostics
        // text invalid JSON and so every iPhone save fail at scan.json.)
        "\"sessionStats\":\(sessionStats.toJson())," +
        "\"fusion\":\(fusionJson)," +
        "\"recording\":\(recordingStatsForDiagnostics ?? "null")}"
  }

  /// Concatenate every mesh anchor's geometry (transformed to world space) into
  /// the STM1 layout the Dart MeshCodec decodes. Normals always included. Each
  /// vertex is colored by the BEST keyframe that saw it (in front, in-frame,
  /// facing the camera, nearest) — so the whole space gets color, not just the
  /// last view. A vertex no keyframe saw stays neutral grey (honest, not invented).
  ///
  /// Pure function of its arguments (runs on `encodeQueue`, off the main
  /// thread): it reads nothing but the snapshot arrays and the immutable
  /// ColorSampler instances handed to it.
  /// Internal (not private): the fusion self-test (DeviceAccess.swift) feeds
  /// its synthetic cube through this EXACT function.
  func fuseMeshToBlob(samplers: [ColorSampler], anchors: [MeshAnchorSnapshot]) -> Data {
    var positions: [Float] = []
    var normals: [Float] = []
    var colors: [UInt8] = []
    var indices: [UInt32] = []
    var base: UInt32 = 0
    let wantColor = !samplers.isEmpty

    for anchor in anchors {
      let transform = anchor.transform
      let vCount = anchor.positions.count / 3

      for i in 0..<vCount {
        let v = SIMD3<Float>(anchor.positions[i * 3], anchor.positions[i * 3 + 1],
                             anchor.positions[i * 3 + 2])
        let world = transform * SIMD4<Float>(v.x, v.y, v.z, 1)
        positions.append(world.x); positions.append(world.y); positions.append(world.z)

        let n = SIMD3<Float>(anchor.normals[i * 3], anchor.normals[i * 3 + 1],
                             anchor.normals[i * 3 + 2])
        let wn = transform * SIMD4<Float>(n.x, n.y, n.z, 0)
        normals.append(wn.x); normals.append(wn.y); normals.append(wn.z)

        if wantColor {
          let wp = SIMD3<Float>(world.x, world.y, world.z)
          let wnorm = simd_normalize(SIMD3<Float>(wn.x, wn.y, wn.z))
          let rgb = bestColor(atWorld: wp, normal: wnorm, samplers: samplers) ?? (180, 176, 170)
          colors.append(rgb.0); colors.append(rgb.1); colors.append(rgb.2); colors.append(255)
        }
      }

      // faces: geometry.faces is a triangle index buffer whose index width is
      // `bytesPerIndex` — 4 (UInt32), 2 (UInt16) or 1 (UInt8) byte(s) per
      // index. The bytes are assembled little-endian explicitly, so no
      // alignment assumption is made. Any OTHER width is unknown terrain:
      // this anchor's faces are skipped (its vertices stay valid; the next
      // anchor's indices still start at its own vertex base).
      let bpi = anchor.bytesPerIndex
      if bpi == 4 || bpi == 2 || bpi == 1 {
        let b = anchor.faceBytes
        let idxCount = b.count / bpi
        for i in 0..<idxCount {
          let o = i * bpi
          let idx: UInt32
          switch bpi {
          case 4:
            idx = UInt32(b[o]) | (UInt32(b[o + 1]) << 8)
              | (UInt32(b[o + 2]) << 16) | (UInt32(b[o + 3]) << 24)
          case 2:
            idx = UInt32(b[o]) | (UInt32(b[o + 1]) << 8)
          default:
            idx = UInt32(b[o])
          }
          indices.append(base + idx)
        }
      }
      base += UInt32(vCount)
    }

    return encodeStm1(positions: positions, normals: normals,
                      colors: wantColor ? colors : nil, indices: indices)
  }

  /// Pick the colour for a world vertex from the stored views that saw it —
  /// the rule of variant D2, the best variant of the colour simulation on the
  /// owner's corridor take (`DECISIONS.md`, R33):
  ///
  /// 1. Every view that sees the vertex (in front of it, inside its image,
  ///    facing it) casts a vote: the colour it read there, scored facing ÷
  ///    distance — a camera looking at the vertex's front, from close, wins.
  /// 2. A vote only counts when the view's own depth map agrees that the
  ///    vertex is the surface it saw along that ray (`ColorSampler.vote`).
  ///    Without that test whatever stands in front of the vertex in the image
  ///    is read in its place; 72.8 % of the saved corridor vertices were
  ///    coloured through such a contradiction before v0.15.13.
  /// 3. The `colourBlendViews` best agreeing votes are averaged, weighted by
  ///    score — one frame's noise no longer becomes the vertex's colour.
  /// 4. A vertex no view vouches for takes the single best vote it was merely
  ///    seen by; seen by none, nil (the caller's fallback grey).
  private func bestColor(atWorld p: SIMD3<Float>, normal n: SIMD3<Float>,
                         samplers: [ColorSampler]) -> (UInt8, UInt8, UInt8)? {
    var best: [ColorSampler.Vote] = [] // agreeing votes, best first
    var bestSeen: ColorSampler.Vote?
    for s in samplers {
      guard let v = s.vote(atWorld: p, normal: n) else { continue }
      if !v.consistent {
        if v.score > (bestSeen?.score ?? -1) { bestSeen = v }
        continue
      }
      if best.count == Self.colourBlendViews, v.score <= best.last!.score { continue }
      if best.count == Self.colourBlendViews { best.removeLast() }
      var i = best.count
      while i > 0, best[i - 1].score < v.score { i -= 1 }
      best.insert(v, at: i)
    }
    if best.isEmpty { return bestSeen.map { rgbBytes($0.rgb) } }
    var sum = SIMD3<Float>.zero
    var weight: Float = 0
    for v in best {
      sum += v.rgb * v.score
      weight += v.score
    }
    return rgbBytes(sum / weight)
  }

  /// STM1 blob: magic, vCount, iCount, flags, positions, normals, [colors], indices.
  /// Written into ONE preallocated byte array by index (no per-element append).
  private func encodeStm1(positions: [Float], normals: [Float],
                          colors: [UInt8]?, indices: [UInt32]) -> Data {
    let vCount = UInt32(positions.count / 3)
    let iCount = UInt32(indices.count)
    var flags: UInt32 = 0x1 // bit0 = has normals
    if colors != nil { flags |= 0x2 } // bit1 = has colors
    var bytes = [UInt8](repeating: 0, count: 16 + (positions.count + normals.count) * 4
                                      + (colors?.count ?? 0) + indices.count * 4)
    var o = 0
    putLe32(0x53544D31, into: &bytes, at: o); o += 4 // 'STM1'
    putLe32(vCount, into: &bytes, at: o); o += 4
    putLe32(iCount, into: &bytes, at: o); o += 4
    putLe32(flags, into: &bytes, at: o); o += 4
    for f in positions { putLe32(f.bitPattern, into: &bytes, at: o); o += 4 }
    for f in normals { putLe32(f.bitPattern, into: &bytes, at: o); o += 4 }
    if let colors {
      for (k, c) in colors.enumerated() { bytes[o + k] = c }
      o += colors.count
    }
    for i in indices { putLe32(i, into: &bytes, at: o); o += 4 }
    return Data(bytes)
  }

  // MARK: - Point cloud (STC1) from sceneDepth

  /// Fuse the frame's LiDAR depth map into a world-space colored point cloud with
  /// per-point confidence — the STC1 blob Dart's MeshCodec.decodeCloud reads. This
  /// is the raw fusion product the heatmap view + point-cloud export need; without
  /// it those features had no data. Subsampled so the cloud stays phone-sized.
  private func fuseCloudToBlob(frame: ARFrame, stride: Int = 4) -> Data? {
    // ARFrame.sceneDepth/smoothedSceneDepth are iOS 14.0+; on iOS 13.4–13.x
    // there is no depth this frame → no point cloud (the mesh still exports).
    guard #available(iOS 14.0, *) else { return nil }
    guard let depth = frame.sceneDepth ?? frame.smoothedSceneDepth else { return nil }
    let depthMap = depth.depthMap
    let confMap = depth.confidenceMap
    let sampler = ColorSampler(frame: frame)

    CVPixelBufferLockBaseAddress(depthMap, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(depthMap, .readOnly) }
    let w = CVPixelBufferGetWidth(depthMap)
    let h = CVPixelBufferGetHeight(depthMap)
    guard let dBase = CVPixelBufferGetBaseAddress(depthMap) else { return nil }
    let dRowBytes = CVPixelBufferGetBytesPerRow(depthMap)

    var confBase: UnsafeMutableRawPointer?
    var confRow = 0
    if let confMap {
      CVPixelBufferLockBaseAddress(confMap, .readOnly)
      confBase = CVPixelBufferGetBaseAddress(confMap)
      confRow = CVPixelBufferGetBytesPerRow(confMap)
    }
    defer { if let confMap { CVPixelBufferUnlockBaseAddress(confMap, .readOnly) } }

    // Unproject: depth pixel → camera-space ray → world. Uses the frame's camera
    // intrinsics (scaled to the depth-map resolution) and the inverse view.
    let cam = frame.camera
    let intr = cam.intrinsics
    let refW = Float(cam.imageResolution.width)
    let sx = Float(w) / refW
    let sy = Float(h) / Float(cam.imageResolution.height)
    let fx = intr[0][0] * sx, fy = intr[1][1] * sy
    let cx = intr[2][0] * sx, cy = intr[2][1] * sy
    let viewToWorld = cam.transform

    var positions: [Float] = []
    var colors: [UInt8] = []
    var confs: [Float] = []

    for y in Swift.stride(from: 0, to: h, by: stride) {
      let dRow = dBase.advanced(by: y * dRowBytes).assumingMemoryBound(to: Float32.self)
      let cRow = confBase?.advanced(by: y * confRow).assumingMemoryBound(to: UInt8.self)
      for x in Swift.stride(from: 0, to: w, by: stride) {
        let z = dRow[x]
        // Valid depth window (m): the APPLIED mode range (start args clamped
        // to LiDAR's honest reach in start()) — object scans stay close-range.
        if !z.isFinite || z < appliedMinDepth || z > appliedMaxDepth { continue }
        // ARKit confidence: 0 low, 1 medium, 2 high. Keep medium+.
        let confRaw = cRow?[x] ?? 2
        if confRaw < 1 { continue }
        // pixel → camera-space point (camera looks down -Z). Image rows grow
        // DOWN from the top of the picture while camera +Y points up, so the
        // row offset enters with a minus. (v0.15.12 used the plus sign and
        // mirrored this cloud top-bottom; measured: the recorded depth lands
        // on the saved mesh only with this sign — `DECISIONS.md`, R33.)
        let px = (Float(x) - cx) / fx
        let py = (cy - Float(y)) / fy
        let camPt = SIMD4<Float>(px * z, py * z, -z, 1)
        let world = viewToWorld * camPt
        positions.append(world.x); positions.append(world.y); positions.append(world.z)

        let rgb = sampler.color(atWorld: SIMD3<Float>(world.x, world.y, world.z))
          ?? (128, 128, 128)
        colors.append(rgb.0); colors.append(rgb.1); colors.append(rgb.2); colors.append(255)
        confs.append(Float(confRaw) / 2.0) // → 0..1
      }
    }
    if positions.isEmpty { return nil }
    return encodeStc1(positions: positions, colors: colors, confidence: confs)
  }

  /// STC1 blob: magic, pCount, flags, positions, [colors], [confidence].
  /// Written into ONE preallocated byte array by index (no per-element append).
  private func encodeStc1(positions: [Float], colors: [UInt8], confidence: [Float]) -> Data {
    let pCount = UInt32(positions.count / 3)
    let flags: UInt32 = 0x1 | 0x2 // bit0 colors, bit1 confidence
    var bytes = [UInt8](repeating: 0, count: 12 + positions.count * 4
                                      + colors.count + confidence.count * 4)
    var o = 0
    putLe32(0x53544331, into: &bytes, at: o); o += 4 // 'STC1'
    putLe32(pCount, into: &bytes, at: o); o += 4
    putLe32(flags, into: &bytes, at: o); o += 4
    for f in positions { putLe32(f.bitPattern, into: &bytes, at: o); o += 4 }
    for (k, c) in colors.enumerated() { bytes[o + k] = c }
    o += colors.count
    for c in confidence { putLe32(c.bitPattern, into: &bytes, at: o); o += 4 }
    return Data(bytes)
  }
}

/// Write `value` LITTLE-ENDIAN into the 4 bytes at `offset` of `bytes`
/// (the wire byte order of the STM1/STC1 blobs, whatever the host is).
@inline(__always)
private func putLe32(_ value: UInt32, into bytes: inout [UInt8], at offset: Int) {
  bytes[offset] = UInt8(truncatingIfNeeded: value)
  bytes[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
  bytes[offset + 2] = UInt8(truncatingIfNeeded: value >> 16)
  bytes[offset + 3] = UInt8(truncatingIfNeeded: value >> 24)
}

/// The pinhole model of one posed camera, frozen into plain values so a stored
/// sampler never references the ARFrame or ARCamera it was built from.
///
/// Everything works in ARKit's camera frame (+X right, +Y up, −Z forward) and
/// in the landscape grid `capturedImage` is stored in: a point's column grows
/// with camera +X, its row with camera −Y (row 0 is the top of the image). It
/// is the projection the frame recorder's depth→image lookup uses as well.
///
/// This deliberately does NOT call `ARCamera.projectPoint(_:orientation:
/// viewportSize:)`. That method answers in the coordinate space of a view held
/// in the given interface orientation; the colour path asked it for PORTRAIT
/// coordinates and used them on the landscape buffer, so until v0.15.13 every
/// vertex's colour was read from a position transposed by 90° (measured on the
/// owner's corridor take; `DECISIONS.md`, R33).
@available(iOS 13.4, *)
struct CameraModel {
  /// camera-from-world, the inverse of `ARCamera.transform`.
  private let viewFromWorld: simd_float4x4
  /// The luma grid the colour is read from, and the intrinsics in ITS pixels.
  private let imageWidth: Int
  private let imageHeight: Int
  private let fx: Float, fy: Float, cx: Float, cy: Float
  /// The camera's position in world space.
  let positionWorld: SIMD3<Float>
  /// The camera's viewing direction (−Z of its transform), unit length.
  let forwardWorld: SIMD3<Float>

  /// `imageWidth`/`imageHeight` are the pixel dimensions of the grid this
  /// model will be asked for; the intrinsics are scaled from `imageResolution`
  /// to that grid.
  init(camera: ARCamera, imageWidth: Int, imageHeight: Int) {
    let t = camera.transform
    let res = camera.imageResolution
    let k = camera.intrinsics
    let sx = Float(imageWidth) / Float(res.width)
    let sy = Float(imageHeight) / Float(res.height)
    let f = t * SIMD4<Float>(0, 0, -1, 0)
    let fl = simd_length(SIMD3<Float>(f.x, f.y, f.z))
    self.viewFromWorld = t.inverse
    self.positionWorld = SIMD3<Float>(t.columns.3.x, t.columns.3.y, t.columns.3.z)
    self.forwardWorld = fl > 1e-6 ? SIMD3<Float>(f.x, f.y, f.z) / fl
                                : SIMD3<Float>(0, 0, -1)
    self.imageWidth = imageWidth
    self.imageHeight = imageHeight
    self.fx = k[0][0] * sx
    self.fy = k[1][1] * sy
    self.cx = k[2][0] * sx
    self.cy = k[2][1] * sy
  }

  /// A model without image and without pose: it projects nothing. For the
  /// fusion self-test's synthetic sampler only.
  init() {
    self.viewFromWorld = matrix_identity_float4x4
    self.imageWidth = 0
    self.imageHeight = 0
    self.fx = 0; self.fy = 0; self.cx = 0; self.cy = 0
    self.positionWorld = .zero
    self.forwardWorld = SIMD3<Float>(0, 0, -1)
  }

  /// A world point in camera space: x right, y up, z = its depth along the
  /// optical axis. nil unless the point is in front of the camera.
  func cameraPoint(atWorld p: SIMD3<Float>) -> SIMD3<Float>? {
    let c = viewFromWorld * SIMD4<Float>(p.x, p.y, p.z, 1)
    guard -c.z > 1e-4 else { return nil }
    return SIMD3<Float>(c.x, c.y, -c.z)
  }

  /// The luma-grid pixel a camera-space point falls in; nil outside the grid.
  func imagePixel(_ c: SIMD3<Float>) -> SIMD2<Int>? {
    return CameraModel.gridPixel(c, width: imageWidth, height: imageHeight,
                                 fx: fx, fy: fy, cx: cx, cy: cy)
  }

  /// The pixel a camera-space point falls in on a grid of `width`×`height`
  /// with the given intrinsics (in that grid's pixels): column = cx + fx·x/z,
  /// row = cy − fy·y/z, both floored. nil unless z is positive and the pixel
  /// lies inside the grid.
  static func gridPixel(_ c: SIMD3<Float>, width: Int, height: Int,
                        fx: Float, fy: Float, cx: Float, cy: Float) -> SIMD2<Int>? {
    guard c.z > 1e-4 else { return nil }
    let col = cx + fx * c.x / c.z
    let row = cy - fy * c.y / c.z
    guard col >= 0, row >= 0, col < Float(width), row < Float(height) else { return nil }
    return SIMD2<Int>(Int(col), Int(row))
  }
}

/// One keyframe's LiDAR depth map, copied out of the frame — the evidence a
/// stored view needs before it may vouch for a vertex's colour. A vertex may
/// take a view's colour only when the depth that view measured along the
/// vertex's ray agrees with the vertex's own depth; otherwise whatever surface
/// happens to stand in front of it in that image is read in its place
/// (measured on the owner's corridor take: 72.8 % of the vertices were
/// coloured through such a contradiction before v0.15.13 — `DECISIONS.md`,
/// R33).
@available(iOS 13.4, *)
struct DepthView {
  private let depth: [Float]
  private let width: Int
  private let height: Int
  private let fx: Float, fy: Float, cx: Float, cy: Float

  /// nil when the frame carries no depth map (iOS 13, or a frame without one).
  init?(frame: ARFrame) {
    // ARFrame.sceneDepth/smoothedSceneDepth are iOS 14.0+.
    guard #available(iOS 14.0, *),
          let data = frame.sceneDepth ?? frame.smoothedSceneDepth else { return nil }
    let map = data.depthMap
    let w = CVPixelBufferGetWidth(map)
    let h = CVPixelBufferGetHeight(map)
    guard w > 0, h > 0 else { return nil }
    CVPixelBufferLockBaseAddress(map, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(map) else { return nil }
    let rowBytes = CVPixelBufferGetBytesPerRow(map)
    var grid = [Float](repeating: 0, count: w * h)
    for y in 0..<h {
      let src = base.advanced(by: y * rowBytes).assumingMemoryBound(to: Float32.self)
      for x in 0..<w { grid[y * w + x] = src[x] }
    }
    self.depth = grid
    self.width = w
    self.height = h
    // The depth map shares the captured image's field of view: the camera
    // intrinsics, scaled to its grid.
    let cam = frame.camera
    let k = cam.intrinsics
    let sx = Float(w) / Float(cam.imageResolution.width)
    let sy = Float(h) / Float(cam.imageResolution.height)
    self.fx = k[0][0] * sx
    self.fy = k[1][1] * sy
    self.cx = k[2][0] * sx
    self.cy = k[2][1] * sy
  }

  /// Does this view's depth map agree that the camera-space point `c` is the
  /// surface it saw? True when the 3×3 depth pixels around the point's ray
  /// hold at least one valid sample and the point's depth lies within
  /// 2 cm + 2 % of their range. ALSO true when none of them is valid: an
  /// unmeasured ray contradicts nothing (0.01 % of the looks on the corridor
  /// take). False when a valid depth disagrees — in this view something else
  /// stands in front of, or behind, the point.
  func agrees(with c: SIMD3<Float>) -> Bool {
    guard let px = CameraModel.gridPixel(c, width: width, height: height,
                                         fx: fx, fy: fy, cx: cx, cy: cy) else { return false }
    var dMin = Float.greatestFiniteMagnitude
    var dMax: Float = 0
    var valid = 0
    for dy in -1...1 {
      let y = px.y + dy
      guard y >= 0, y < height else { continue }
      for dx in -1...1 {
        let x = px.x + dx
        guard x >= 0, x < width else { continue }
        let d = depth[y * width + x]
        guard d.isFinite, d > 0 else { continue }
        dMin = min(dMin, d)
        dMax = max(dMax, d)
        valid += 1
      }
    }
    if valid == 0 { return true }
    let tol = 0.02 + 0.02 * c.z
    return c.z >= dMin - tol && c.z <= dMax + tol
  }
}

/// A camera frame's YCbCr planes copied out at a coarser grid: every `stride`-th
/// luma pixel of every `stride`-th row (`stride = imageWidth / targetWidth`,
/// the frame recorder's subsampling), chroma de-interleaved at half that grid.
/// A plain value, complete once it exists — ARKit's buffer recycling never
/// matters, and it is safe to read from any queue. 0.46 MB at 640×480.
@available(iOS 13.4, *)
struct ReducedYCbCr {
  /// Luma dimensions; chroma is exactly half in each direction.
  let width: Int
  let height: Int
  private let yPlane: [UInt8]
  private let cbPlane: [UInt8]
  private let crPlane: [UInt8]

  /// nil when the frame's planes cannot be read or the grid degenerates.
  init?(frame: ARFrame, targetWidth: Int) {
    let img = frame.capturedImage
    let iw = CVPixelBufferGetWidth(img)
    let ih = CVPixelBufferGetHeight(img)
    let stride = max(1, iw / max(1, targetWidth))
    // Even dims so the chroma grid is exactly half the luma grid.
    let yw = (iw / stride) & ~1
    let yh = (ih / stride) & ~1
    guard yw > 0, yh > 0, yw / 2 > 0, yh / 2 > 0 else { return nil }
    CVPixelBufferLockBaseAddress(img, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(img, .readOnly) }
    guard let yBase = CVPixelBufferGetBaseAddressOfPlane(img, 0),
          let cBase = CVPixelBufferGetBaseAddressOfPlane(img, 1) else { return nil }
    let yRowBytes = CVPixelBufferGetBytesPerRowOfPlane(img, 0)
    let cRowBytes = CVPixelBufferGetBytesPerRowOfPlane(img, 1)
    let ySrc = yBase.assumingMemoryBound(to: UInt8.self)
    let cSrc = cBase.assumingMemoryBound(to: UInt8.self)
    var yPlane = [UInt8](repeating: 0, count: yw * yh)
    var uPlane = [UInt8](repeating: 0, count: (yw / 2) * (yh / 2))
    var vPlane = [UInt8](repeating: 0, count: uPlane.count)
    for j in 0..<yh {
      let srcRow = ySrc.advanced(by: (j * stride) * yRowBytes)
      var o = j * yw
      for i in 0..<yw {
        yPlane[o] = srcRow[i * stride]
        o += 1
      }
    }
    // Interleaved Cb,Cr (8-bit bi-planar 420): U takes the Cb byte, V the Cr
    // byte, sampled at the same integer stride.
    for j in 0..<(yh / 2) {
      let srcRow = cSrc.advanced(by: (j * stride) * cRowBytes)
      var o = j * (yw / 2)
      for i in 0..<(yw / 2) {
        let x = i * stride * 2 // 2 bytes per chroma sample
        uPlane[o] = srcRow[x]
        vPlane[o] = srcRow[x + 1]
        o += 1
      }
    }
    self.width = yw
    self.height = yh
    self.yPlane = yPlane
    self.cbPlane = uPlane
    self.crPlane = vPlane
  }

  /// The colour at a luma pixel of the grid — BT.601 full range, as
  /// `capturedImage` is. `px`/`py` must lie inside the grid.
  func color(px: Int, py: Int) -> SIMD3<Float> {
    let c = (py / 2) * (width / 2) + px / 2
    return ycbcrToRgb(y: Float(yPlane[py * width + px]),
                      cb: Float(cbPlane[c]) - 128,
                      cr: Float(crPlane[c]) - 128)
  }
}

/// BT.601 full-range YCbCr → RGB, unclamped (the caller rounds and clamps) —
/// the one conversion every colour path goes through.
@inline(__always)
private func ycbcrToRgb(y: Float, cb: Float, cr: Float) -> SIMD3<Float> {
  return SIMD3<Float>(y + 1.402 * cr,
                      y - 0.344136 * cb - 0.714136 * cr,
                      y + 1.772 * cb)
}

/// A 0…255 colour as the three bytes it is stored as: clamped, then rounded to
/// nearest (a blend of several views gives fractional levels).
@inline(__always)
private func rgbBytes(_ c: SIMD3<Float>) -> (UInt8, UInt8, UInt8) {
  func byte(_ x: Float) -> UInt8 { UInt8(min(255, max(0, x)).rounded()) }
  return (byte(c.x), byte(c.y), byte(c.z))
}

/// Samples a captured camera frame (YCbCr) at a projected world point, returning
/// an sRGB (r,g,b) triple. Used to color mesh verts + cloud points.
///
/// A ColorSampler can be a KEYFRAME kept for the whole scan: pass `retainPixels:
/// true` and it copies what it needs OUT of the frame at init — a 640-wide
/// luma/chroma grid, the LiDAR depth map, the pose and the intrinsics — so it
/// never touches the ARFrame again. This is essential — ARKit recycles a
/// frame's pixel buffers, so holding an ARFrame across delegate callbacks
/// would read freed memory / crash. About 0.66 MB per keyframe, bounded by the
/// keyframe count cap. (v0.15.12 kept the full 1920×1440 planes, about 4 MB
/// each, and no depth.) Immutable afterwards, so a keyframe is safe to read
/// from the live-colour and encode queues.
@available(iOS 13.4, *)
final class ColorSampler {
  /// The luma width a stored keyframe is reduced to — the frame recorder's
  /// grid. A vertex reads ONE pixel of it; at 640 wide that pixel covers
  /// 4.5 mm at 2 m against 30 mm between mesh vertices.
  private static let keyframeLumaWidth = 640

  /// One view's opinion on a vertex: the colour it read there, how good that
  /// view is (facing ÷ distance) and whether its own depth map confirms that
  /// the vertex is the surface it saw.
  struct Vote {
    let rgb: SIMD3<Float>
    let score: Float
    let consistent: Bool
  }

  private let model: CameraModel
  // Deep copies (only when retainPixels). `liveFrame` is the transient
  // alternative: a sampler that reads the frame it was made from, for a
  // single-frame use like the point cloud.
  private let image: ReducedYCbCr?
  private let depth: DepthView?
  private let liveFrame: ARFrame?

  /// The camera's position in world space (pose, captured at init).
  var cameraPositionWorld: SIMD3<Float> { model.positionWorld }
  /// The camera's viewing direction at capture, unit length — the rotation
  /// half of the keyframe ring's eviction rule.
  var forwardWorld: SIMD3<Float> { model.forwardWorld }

  init(frame: ARFrame, retainPixels: Bool = false) {
    let image: ReducedYCbCr? = retainPixels
        ? ReducedYCbCr(frame: frame, targetWidth: Self.keyframeLumaWidth) : nil
    let depth: DepthView? = retainPixels ? DepthView(frame: frame) : nil
    self.image = image
    self.depth = depth
    self.liveFrame = retainPixels ? nil : frame
    let full = frame.capturedImage
    self.model = CameraModel(camera: frame.camera,
                             imageWidth: image?.width ?? CVPixelBufferGetWidth(full),
                             imageHeight: image?.height ?? CVPixelBufferGetHeight(full))
  }

  /// A synthetic, pixel-less sampler — used ONLY by the fusion self-test
  /// (DeviceAccess.swift): it projects nothing, so every vertex colour lookup
  /// misses and the packing path writes its neutral-grey fallback, the exact
  /// per-vertex colour write an unseen real-scan vertex gets. Its presence
  /// alone switches the STM1 colour plane on, so the self-test exercises the
  /// same colour-carrying encode as a real finish.
  init(synthetic: Bool) {
    self.model = CameraModel()
    self.image = nil
    self.depth = nil
    self.liveFrame = nil
    // The argument exists purely for call-site readability.
    assert(synthetic, "ColorSampler(synthetic:) is a self-test-only constructor")
  }

  /// Project a world point into the image and read its color. Returns nil when the
  /// point falls behind the camera or outside the frame.
  func color(atWorld p: SIMD3<Float>) -> (UInt8, UInt8, UInt8)? {
    guard let c = model.cameraPoint(atWorld: p), let px = model.imagePixel(c),
          let rgb = read(px: px.x, py: px.y) else { return nil }
    return rgbBytes(rgb)
  }

  /// This view's opinion on a world vertex with (unit) normal `n` — nil when
  /// the vertex is behind the camera, outside the image, or shows this camera
  /// its back. `consistent` is this view's depth verdict on the vertex; a view
  /// without a depth map cannot contradict one, so it counts as consistent.
  func vote(atWorld p: SIMD3<Float>, normal n: SIMD3<Float>) -> Vote? {
    guard let c = model.cameraPoint(atWorld: p), let px = model.imagePixel(c) else { return nil }
    let toCam = cameraPositionWorld - p
    let dist = simd_length(toCam)
    guard dist > 1e-4 else { return nil }
    let facing = simd_dot(n, toCam / dist)
    guard facing > 0.05 else { return nil } // camera sees the back
    guard let rgb = read(px: px.x, py: px.y) else { return nil }
    return Vote(rgb: rgb, score: facing / dist,
                consistent: depth?.agrees(with: c) ?? true)
  }

  /// Read the pixel: from the copied grid when the sampler retains one,
  /// otherwise live from the frame it was made from. nil when neither can be
  /// read (also the synthetic sampler).
  private func read(px: Int, py: Int) -> SIMD3<Float>? {
    if let image = image { return image.color(px: px, py: py) }
    guard let frame = liveFrame else { return nil }
    let img = frame.capturedImage
    CVPixelBufferLockBaseAddress(img, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(img, .readOnly) }
    guard let yBase = CVPixelBufferGetBaseAddressOfPlane(img, 0),
          let cBase = CVPixelBufferGetBaseAddressOfPlane(img, 1) else { return nil }
    let yRow = CVPixelBufferGetBytesPerRowOfPlane(img, 0)
    let cRow = CVPixelBufferGetBytesPerRowOfPlane(img, 1)
    let yVal = Float(yBase.advanced(by: py * yRow + px).assumingMemoryBound(to: UInt8.self).pointee)
    let cbcr = cBase.advanced(by: (py / 2) * cRow + (px / 2) * 2).assumingMemoryBound(to: UInt8.self)
    return ycbcrToRgb(y: yVal, cb: Float(cbcr[0]) - 128, cr: Float(cbcr[1]) - 128)
  }
}

/// A cheap, RECENT colour sampler: ONE camera frame downsampled to a small
/// luma grid (~320 px wide — a few hundred KB), the frame's LiDAR depth map,
/// the pose and the projection it needs, all copied OUT of the frame at init
/// so ARKit's buffer recycling never matters. Immutable afterwards, so — like
/// a ColorSampler — safe to read from the live-colour background queue.
///
/// Purpose: the FIRST colour source for every live surface point — the pass
/// tries this sampler before any stored keyframe, so a point is coloured as
/// it appears, the moment the CURRENT frame sees it (in frame, facing the
/// camera). Stored keyframes only serve points this frame cannot see. Rebuilt
/// fresh for every live colour pass (about 6×/s), so colours track the scene
/// within a second of a surface first appearing.
///
/// The subsampling mirrors `makeFramePacketRecord`'s reduced camera image; the
/// projection (`CameraModel`) and the YCbCr→RGB conversion are the very ones
/// a stored keyframe uses, so live and export colour cannot drift apart.
@available(iOS 13.4, *)
final class ReducedFrameSampler {
  /// Downsample so the luma plane is about this many pixels wide — plenty for
  /// preview-point colour, bounded memory.
  private static let targetLumaWidth = 320

  private let model: CameraModel
  private let image: ReducedYCbCr
  private let depth: DepthView?

  /// The camera's position in world space (pose, captured at init).
  var cameraPositionWorld: SIMD3<Float> { model.positionWorld }

  /// Fails (nil) when the frame's planes cannot be read or the reduced grid
  /// degenerates — the caller simply has no current-frame colour for that
  /// pass and falls through to the stored keyframes.
  init?(frame: ARFrame) {
    guard let image = ReducedYCbCr(frame: frame, targetWidth: Self.targetLumaWidth) else {
      return nil
    }
    self.image = image
    self.depth = DepthView(frame: frame)
    self.model = CameraModel(camera: frame.camera, imageWidth: image.width,
                             imageHeight: image.height)
  }

  /// The colour this frame gives a world point — only when the point projects
  /// INSIDE the image, faces the camera (the same facing rule `bestColor`
  /// applies) AND this frame's depth map agrees the point is the surface it
  /// saw along that ray (the same test a stored view's vote must pass, so a
  /// point is never coloured through whatever stands in front of it). nil
  /// otherwise, so the caller keeps its own fallbacks.
  func color(atWorld p: SIMD3<Float>, normal n: SIMD3<Float>) -> (UInt8, UInt8, UInt8)? {
    guard let c = model.cameraPoint(atWorld: p), let px = model.imagePixel(c) else { return nil }
    let toCam = cameraPositionWorld - p
    let dist = simd_length(toCam)
    guard dist > 1e-4 else { return nil }
    if simd_dot(n, toCam / dist) <= 0.05 { return nil } // camera sees the back
    guard depth?.agrees(with: c) ?? true else { return nil } // occluded in this frame
    return rgbBytes(image.color(px: px.x, py: px.y))
  }
}

@available(iOS 13.4, *)
extension StructuraCapturePlugin: FlutterStreamHandler {
  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    self.eventSink = events
    return nil
  }
  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    self.eventSink = nil
    return nil
  }
}
