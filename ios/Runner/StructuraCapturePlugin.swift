import Foundation
import Flutter
import ARKit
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

  /// Session-quality accumulator (durationMs/trackingMs/trackingLostTransitions/
  /// depthMs/freshDepthFrames — Android SessionStats parity). Serialized into
  /// the finish/checkpoint `diagnostics` JSON. See SessionStats.swift.
  private var sessionStats = SessionStats()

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
  /// Weak registry of the live AR views (structura/ar_view). Views die with
  /// their Flutter widgets — a deallocated view leaves the table by itself.
  /// Mutated on the main thread only.
  private let arViews = NSHashTable<ArView>.weakObjects()
  /// Wire budget of the live snapshot in points (Android
  /// LiveVectorizeCodec.livePointBudget): thinned by taking every k-th
  /// point, k = ceil(total / budget).
  private let livePointBudget = 20_000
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
  /// grey-scan problem we set out to fix). Bounded, sampled by travel distance.
  private var keyframes: [ColorSampler] = []
  private var lastKeyframePosition: SIMD3<Float>?
  private let maxKeyframes = 24
  /// Set per mode in start(): room 0.35 m, object 0.2 m (finer detail),
  /// outdoor 0.5 m (bigger strides).
  private var keyframeSpacingMeters: Float = 0.35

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
      // Two jobs, honestly separated (Android parity): still resumes a
      // PAUSED session (the ordinary pause/resume lifecycle), and answers the
      // Dart "Continue scanning" gate — true ONLY when a live checkpoint
      // session exists AND the ARSession is actually running right now. A
      // finished/cancelled/lifecycle-suspended capture answers false.
      let live = session != nil && checkpointLive && sessionRunning && !lifecyclePaused
      if !live && session != nil && !sessionRunning && !lifecyclePaused {
        if let cfg = makeConfig() { session?.run(cfg) }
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
      let payload = buildResult()
      tearDownSession()
      result(payload)
    case "checkpoint":
      // Same RESULT keys as finish — but the ARSession, the accumulated
      // geometry/anchors and the keep-screen-on flag all stay alive so
      // scanning continues; a later finish (or cancel) closes everything.
      guard session != nil else {
        result(FlutterError(code: "no-frames",
                            message: "No open ARKit session — the capture is over; start a new scan.",
                            details: nil))
        return
      }
      let payload = buildResult()
      checkpointLive = true
      result(payload)
    case "cancel":
      // Close WITHOUT a result: discard everything.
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
    if #available(iOS 14.0, *) {
      if type(of: cfg).supportsFrameSemantics(.sceneDepth) {
        cfg.frameSemantics.insert(.sceneDepth) // per-pixel depth for the point cloud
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
    keyframeSpacingMeters = appliedMode == "object" ? 0.2
        : (appliedMode == "outdoor" ? 0.5 : 0.35)
    requestedVoxel = args?["voxelSize"] as? Double
    // Frame recording is a separate port (Android-only today); the requested
    // values are echoed honestly as NOT applied.
    let recordRequested = args?["record"] as? Bool ?? false
    let recordDir = args?["recordDir"] as? String

    // ── fresh session state ────────────────────────────────────────────────
    let session = ARSession()
    session.delegate = self
    session.run(cfg, options: [.resetSceneReconstruction, .removeExistingAnchors])
    self.session = session
    frameCount = 0
    meshAnchors.removeAll()
    planeAnchors.removeAll()
    keyframes.removeAll()
    lastKeyframePosition = nil
    lastFrame = nil
    lastState = nil
    sessionStats.reset()
    coveragePoints.removeAll()
    framesSinceCoverage = 0
    lastSpatial = nil
    checkpointLive = false
    sessionRunning = true

    // ── live vectorize + whole-camera-view state (fresh scan) ──────────────
    // The experimental live-fit flag: ON only when the caller asked for it —
    // a flag-off session never sends any live* key (unchanged behaviour).
    liveVectorize = args?["liveVectorize"] as? Bool ?? false
    liveSeq = 0
    featurePoints.reset()
    liveSurfacePreviewEnabled = true
    clearLiveOverlay()
    // Attach the SAME session to every live AR view — one session drives
    // both the scanning pipeline and the camera picture — and reset their
    // previews (a new scan starts from an empty world).
    forEachArView { $0.attachSession(session) }
    forEachArView { $0.clearSurfacePoints() }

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
      // Frame recording is not implemented on iOS yet — the honest applied
      // value is false; the request travels beside it for visibility.
      "record": false,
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
        + (recordRequested ? " · recording requested (not available on iOS yet)" : "")
    eventSink?(event)
  }

  /// The applied capture settings as a JSON object — the same key names
  /// Android's CaptureSettings.toJson uses for the shared concepts
  /// (mode/voxelMeters/minDepthMeters/maxDepthMeters).
  private func settingsJson() -> String {
    var s = "{\"mode\":\"\(appliedMode)\""
    if let v = requestedVoxel { s += ",\"voxelMeters\":\(v),\"voxelApplied\":false" }
    s += ",\"minDepthMeters\":\(appliedMinDepth)"
    s += ",\"maxDepthMeters\":\(appliedMaxDepth)"
    s += ",\"depthSource\":\"arkitSceneReconstruction\"}"
    return s
  }

  // MARK: - ARSessionDelegate

  func session(_ session: ARSession, didUpdate frame: ARFrame) {
    frameCount += 1

    // ── live vectorize: raw feature points (Android FeaturePointCloud parity)
    // Accumulate per-identifier histories from ARKit's rawFeaturePoints —
    // flag ON only, so a flag-off session does no extra work at all.
    if liveVectorize, let cloud = frame.rawFeaturePoints {
      featurePoints.add(identifiers: cloud.identifiers, points: cloud.points)
    }

    // ── session stats (Android SessionStats.onFrame parity) ─────────────────
    // depthSeen here means "this frame carried LiDAR depth" — the iOS stand-in
    // for Android's fresh-depth signal: such a frame (while tracked) is the
    // geometry contribution the point cloud + mesh anchors feed on.
    let tracking = isTrackingNormally(frame.camera)
    // ARFrame.sceneDepth/smoothedSceneDepth are iOS 14.0+; on iOS 13.4–13.x
    // treat the frame as "no depth this frame" (stats degrade gracefully).
    var depthSeen = false
    if #available(iOS 14.0, *) {
      depthSeen = (frame.sceneDepth ?? frame.smoothedSceneDepth) != nil
    }
    sessionStats.onFrame(tracking: tracking, geometrySeen: depthSeen,
                         nowNanos: SessionStats.nowNanos())
    if tracking && depthSeen { sessionStats.onFreshFrame() }

    // Keyframe ring: whenever the camera has travelled far enough since the last
    // keyframe, snapshot a ColorSampler for this pose. Sampled by DISTANCE (not
    // time) so a slow, thorough scan and a quick one both get even coverage. This
    // is what lets finish() color the whole space, not just the final view.
    // The spacing is mode-dependent (object scans stride finer).
    let camPos = SIMD3<Float>(frame.camera.transform.columns.3.x,
                              frame.camera.transform.columns.3.y,
                              frame.camera.transform.columns.3.z)
    if shouldCaptureKeyframe(at: camPos) {
      captureKeyframe(frame: frame, at: camPos)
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
    var liveSnapshot: (floats: [Float], count: Int)?
    if liveSurfacePreviewEnabled {
      liveSnapshot = makeLivePointsSnapshot()
      if let s = liveSnapshot, s.count > 0 {
        let floats = s.floats
        forEachArView { $0.applySurfacePoints(floats, count: s.count) }
      } else {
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

  /// True when the camera has moved at least `keyframeSpacingMeters` from the last
  /// keyframe (or there is none yet).
  private func shouldCaptureKeyframe(at pos: SIMD3<Float>) -> Bool {
    guard let last = lastKeyframePosition else { return true }
    return simd_distance(pos, last) >= keyframeSpacingMeters
  }

  /// Snapshot a posed color sampler for this frame, evicting the oldest when full
  /// so memory stays bounded (a ColorSampler copies the small pose + intrinsics;
  /// it does NOT retain the ARFrame's pixel buffers — it reads them now).
  private func captureKeyframe(frame: ARFrame, at pos: SIMD3<Float>) {
    let sampler = ColorSampler(frame: frame, retainPixels: true)
    keyframes.append(sampler)
    lastKeyframePosition = pos
    if keyframes.count > maxKeyframes { keyframes.removeFirst() }
  }

  func session(_ session: ARSession, didAdd anchors: [ARAnchor]) {
    for a in anchors {
      if let m = a as? ARMeshAnchor { meshAnchors[m.identifier] = m }
      if let p = a as? ARPlaneAnchor { planeAnchors[p.identifier] = p }
    }
  }

  func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) {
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
      forEachArView { $0.clearSurfacePoints() }
    }
    result(nil)
  }

  /// Drop the overlay everywhere: snapshot nil, nodes removed (Android
  /// clearLiveOverlay parity — pause / finish / cancel / new start).
  private func clearLiveOverlay() {
    liveOverlay = nil
    forEachArView { $0.clearOverlay() }
  }

  /// Walk every accumulated mesh anchor's vertices to WORLD space, decimated
  /// by taking every k-th point with k = ceil(total / [livePointBudget]) —
  /// at most 20,000 points (Android LiveVectorizeCodec stride/decimation
  /// parity). Returns the interleaved xyz floats (world frame) and the kept
  /// point count. Same vertex-buffer walking as the coverage pass above.
  private func makeLivePointsSnapshot() -> (floats: [Float], count: Int) {
    guard !meshAnchors.isEmpty else { return ([], 0) }
    var total = 0
    for a in meshAnchors.values { total += a.geometry.vertices.count }
    guard total > 0 else { return ([], 0) }
    let stride = max(1, (total + livePointBudget - 1) / livePointBudget)
    var floats: [Float] = []
    floats.reserveCapacity((total / stride + 1) * 3)
    for a in meshAnchors.values {
      let vBuf = a.geometry.vertices
      let vPtr = vBuf.buffer.contents().advanced(by: vBuf.offset)
      var i = 0
      while i < vBuf.count {
        let v = vPtr.advanced(by: i * vBuf.stride)
          .assumingMemoryBound(to: (Float, Float, Float).self).pointee
        let world = a.transform * SIMD4<Float>(v.0, v.1, v.2, 1)
        floats.append(world.x); floats.append(world.y); floats.append(world.z)
        i += stride
      }
    }
    return (floats, floats.count / 3)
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
                                pointsSnapshot: (floats: [Float], count: Int)?) {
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

  // MARK: - Finalize → result map

  /// Build the finish/checkpoint RESULT — identical keys both ways:
  ///   id, quality, gravityAligned, mesh, pointCloud?, planes?, diagnostics?
  /// (recordingPath is never present on iOS — frame recording is not ported).
  /// Used by `checkpoint` as-is (nothing is torn down) and by `finish` before
  /// tearDownSession().
  private func buildResult() -> [String: Any] {
    // Color mesh verts from the WHOLE keyframe ring (each vertex gets the best
    // view that saw it), not just the last frame — so the entire space is colored,
    // not only the final field of view. Falls back to lastFrame if no keyframes.
    var samplers = keyframes
    if samplers.isEmpty, let f = lastFrame { samplers = [ColorSampler(frame: f, retainPixels: true)] }
    let meshBlob = fuseMeshToBlob(samplers: samplers)
    let cloudBlob = lastFrame.flatMap { fuseCloudToBlob(frame: $0) }
    var result: [String: Any] = [
      "id": UUID().uuidString,
      "quality": "lidar",
      "gravityAligned": true, // ARKit world Y is gravity-aligned
      "mesh": FlutterStandardTypedData(bytes: meshBlob),
    ]
    if let cloudBlob { result["pointCloud"] = FlutterStandardTypedData(bytes: cloudBlob) }
    if let planesJson = buildPlanesJson() { result["planes"] = planesJson }
    result["diagnostics"] = buildDiagnosticsJson()
    return result
  }

  /// Close everything: the ARSession, the accumulated geometry/anchors, the
  /// keyframes — and restore the screen-idle behaviour (every exit path lands
  /// here: finish AND cancel). `checkpoint` deliberately does NOT call this.
  private func tearDownSession() {
    session?.pause()
    session = nil
    meshAnchors.removeAll()
    planeAnchors.removeAll()
    lastFrame = nil
    keyframes.removeAll()
    lastKeyframePosition = nil
    checkpointLive = false
    sessionRunning = false
    lastState = nil
    // Live state dies with the session: no snapshot, no features, no
    // overlay — and every AR view detaches (a fresh never-run session
    // replaces ours so no stale camera frame lingers after finish/cancel).
    liveVectorize = false
    liveSeq = 0
    featurePoints.reset()
    clearLiveOverlay()
    forEachArView { v in
      v.clearSurfacePoints()
      v.detachSession()
    }
    UIApplication.shared.isIdleTimerDisabled = false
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
  ///                  freshDepthFrames (Android SessionStats key names).
  private func buildDiagnosticsJson() -> String {
    return "{\"settings\":\(settingsJson())," +
        "\"counters\":{\"acquired\":\(frameCount)," +
        "\"integrated\":\(sessionStats.freshDepthFrames)}," +
        "\"sessionStats\":\(sessionStats.toJson())}"
  }

  /// Concatenate every ARMeshAnchor's geometry (transformed to world space) into
  /// the STM1 layout the Dart MeshCodec decodes. Normals always included. Each
  /// vertex is colored by the BEST keyframe that saw it (in front, in-frame,
  /// facing the camera, nearest) — so the whole space gets color, not just the
  /// last view. A vertex no keyframe saw stays neutral grey (honest, not invented).
  private func fuseMeshToBlob(samplers: [ColorSampler]) -> Data {
    var positions: [Float] = []
    var normals: [Float] = []
    var colors: [UInt8] = []
    var indices: [UInt32] = []
    var base: UInt32 = 0
    let wantColor = !samplers.isEmpty

    for anchor in meshAnchors.values {
      let geo = anchor.geometry
      let transform = anchor.transform
      let vBuf = geo.vertices
      let nBuf = geo.normals
      let vCount = vBuf.count

      let vPtr = vBuf.buffer.contents().advanced(by: vBuf.offset)
      let nPtr = nBuf.buffer.contents().advanced(by: nBuf.offset)

      for i in 0..<vCount {
        let v = vPtr.advanced(by: i * vBuf.stride)
          .assumingMemoryBound(to: (Float, Float, Float).self).pointee
        let world = transform * SIMD4<Float>(v.0, v.1, v.2, 1)
        positions.append(world.x); positions.append(world.y); positions.append(world.z)

        let n = nPtr.advanced(by: i * nBuf.stride)
          .assumingMemoryBound(to: (Float, Float, Float).self).pointee
        let wn = transform * SIMD4<Float>(n.0, n.1, n.2, 0)
        normals.append(wn.x); normals.append(wn.y); normals.append(wn.z)

        if wantColor {
          let wp = SIMD3<Float>(world.x, world.y, world.z)
          let wnorm = simd_normalize(SIMD3<Float>(wn.x, wn.y, wn.z))
          let rgb = bestColor(atWorld: wp, normal: wnorm, samplers: samplers) ?? (180, 176, 170)
          colors.append(rgb.0); colors.append(rgb.1); colors.append(rgb.2); colors.append(255)
        }
      }

      // faces: geometry.faces is a triangle index buffer (UInt32 typically)
      let faces = geo.faces
      let idxPtr = faces.buffer.contents()
      let idxCount = faces.count * faces.indexCountPerPrimitive
      for i in 0..<idxCount {
        let idx = idxPtr.advanced(by: i * faces.bytesPerIndex)
          .assumingMemoryBound(to: UInt32.self).pointee
        indices.append(base + idx)
      }
      base += UInt32(vCount)
    }

    return encodeStm1(positions: positions, normals: normals,
                      colors: wantColor ? colors : nil, indices: indices)
  }

  /// Pick the color for a world vertex from the best keyframe that saw it. Scores
  /// each candidate by proximity × facing (a camera looking at the vertex's front,
  /// from close, wins). Mirrors the Dart VertexColorizer so native + fallback agree.
  private func bestColor(atWorld p: SIMD3<Float>, normal n: SIMD3<Float>,
                         samplers: [ColorSampler]) -> (UInt8, UInt8, UInt8)? {
    var bestScore: Float = 0
    var best: (UInt8, UInt8, UInt8)?
    for s in samplers {
      guard let rgb = s.color(atWorld: p) else { continue }
      let toCam = s.cameraPositionWorld - p
      let dist = simd_length(toCam)
      if dist < 1e-4 { continue }
      let facing = simd_dot(n, toCam / dist)
      if facing <= 0.05 { continue } // camera sees the back
      let score = facing / dist
      if score > bestScore { bestScore = score; best = rgb }
    }
    return best
  }

  /// STM1 blob: magic, vCount, iCount, flags, positions, normals, [colors], indices.
  private func encodeStm1(positions: [Float], normals: [Float],
                          colors: [UInt8]?, indices: [UInt32]) -> Data {
    let vCount = UInt32(positions.count / 3)
    let iCount = UInt32(indices.count)
    var flags: UInt32 = 0x1 // bit0 = has normals
    if colors != nil { flags |= 0x2 } // bit1 = has colors
    var data = Data()
    func put32(_ v: UInt32) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 4)) }
    func putF(_ v: Float) { var x = v.bitPattern.littleEndian; data.append(Data(bytes: &x, count: 4)) }
    put32(0x53544D31) // 'STM1'
    put32(vCount)
    put32(iCount)
    put32(flags)
    for f in positions { putF(f) }
    for f in normals { putF(f) }
    if let colors { data.append(contentsOf: colors) }
    for i in indices { put32(i) }
    return data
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
        // pixel → camera-space point (camera looks down -Z)
        let px = (Float(x) - cx) / fx
        let py = (Float(y) - cy) / fy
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
  private func encodeStc1(positions: [Float], colors: [UInt8], confidence: [Float]) -> Data {
    let pCount = UInt32(positions.count / 3)
    let flags: UInt32 = 0x1 | 0x2 // bit0 colors, bit1 confidence
    var data = Data()
    func put32(_ v: UInt32) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 4)) }
    func putF(_ v: Float) { var x = v.bitPattern.littleEndian; data.append(Data(bytes: &x, count: 4)) }
    put32(0x53544331) // 'STC1'
    put32(pCount)
    put32(flags)
    for f in positions { putF(f) }
    data.append(contentsOf: colors)
    for c in confidence { putF(c) }
    return data
  }
}

/// Samples a captured camera frame (YCbCr) at a projected world point, returning
/// an sRGB (r,g,b) triple. Used to color mesh verts + cloud points.
///
/// A ColorSampler can be a KEYFRAME kept for the whole scan: pass `retainPixels:
/// true` and it DEEP-COPIES the Y + CbCr planes at init (into `Data`) plus the
/// pose/intrinsics it needs, so it never touches the ARFrame again. This is
/// essential — ARKit recycles a frame's pixel buffers, so holding an ARFrame
/// across delegate callbacks would read freed memory / crash. The copy is small
/// (~a few MB per keyframe, bounded by maxKeyframes).
@available(iOS 13.4, *)
final class ColorSampler {
  private let width: Int
  private let height: Int

  // Pose + intrinsics captured at init (small, always copied).
  let cameraPositionWorld: SIMD3<Float>
  private let projectPoint: (SIMD3<Float>) -> CGPoint?

  // Deep-copied image planes (only when retainPixels). If nil we read live from
  // the retained frame (transient, single-frame use like the point cloud).
  private let yPlane: Data?
  private let cbcrPlane: Data?
  private let yRowBytes: Int
  private let cbcrRowBytes: Int
  private let liveFrame: ARFrame?

  init(frame: ARFrame, retainPixels: Bool = false) {
    let img = frame.capturedImage
    self.width = CVPixelBufferGetWidth(img)
    self.height = CVPixelBufferGetHeight(img)
    let cam = frame.camera
    let res = cam.imageResolution
    self.cameraPositionWorld = SIMD3<Float>(cam.transform.columns.3.x,
                                            cam.transform.columns.3.y,
                                            cam.transform.columns.3.z)
    // Capture the projection as a closure over an immutable copy of camera state,
    // so keyframes don't reference the ARFrame.
    let camCopy = cam
    self.projectPoint = { p in
      let pt = camCopy.projectPoint(p, orientation: .portrait, viewportSize: res)
      let u = Float(pt.x) / Float(res.width)
      let v = Float(pt.y) / Float(res.height)
      if u < 0 || u > 1 || v < 0 || v > 1 { return nil }
      return CGPoint(x: CGFloat(u), y: CGFloat(v))
    }

    if retainPixels {
      CVPixelBufferLockBaseAddress(img, .readOnly)
      defer { CVPixelBufferUnlockBaseAddress(img, .readOnly) }
      self.yRowBytes = CVPixelBufferGetBytesPerRowOfPlane(img, 0)
      self.cbcrRowBytes = CVPixelBufferGetBytesPerRowOfPlane(img, 1)
      let yH = CVPixelBufferGetHeightOfPlane(img, 0)
      let cH = CVPixelBufferGetHeightOfPlane(img, 1)
      if let yb = CVPixelBufferGetBaseAddressOfPlane(img, 0),
         let cb = CVPixelBufferGetBaseAddressOfPlane(img, 1) {
        self.yPlane = Data(bytes: yb, count: yRowBytes * yH)
        self.cbcrPlane = Data(bytes: cb, count: cbcrRowBytes * cH)
      } else {
        self.yPlane = nil; self.cbcrPlane = nil
      }
      self.liveFrame = nil
    } else {
      self.yPlane = nil; self.cbcrPlane = nil
      self.yRowBytes = 0; self.cbcrRowBytes = 0
      self.liveFrame = frame
    }
  }

  /// Project a world point into the image and read its color. Returns nil when the
  /// point falls behind the camera or outside the frame.
  func color(atWorld p: SIMD3<Float>) -> (UInt8, UInt8, UInt8)? {
    guard let uv = projectPoint(p) else { return nil }
    return sampleYCbCr(u: Float(uv.x), v: Float(uv.y))
  }

  private func sampleYCbCr(u: Float, v: Float) -> (UInt8, UInt8, UInt8)? {
    let px = Int(u * Float(width - 1))
    let py = Int(v * Float(height - 1))
    let yVal: Float
    let cb: Float
    let cr: Float

    if let yData = yPlane, let cData = cbcrPlane {
      // read from the deep copies
      yVal = yData.withUnsafeBytes { raw -> Float in
        Float(raw.load(fromByteOffset: py * yRowBytes + px, as: UInt8.self)) }
      let (a, b) = cData.withUnsafeBytes { raw -> (Float, Float) in
        let off = (py / 2) * cbcrRowBytes + (px / 2) * 2
        return (Float(raw.load(fromByteOffset: off, as: UInt8.self)),
                Float(raw.load(fromByteOffset: off + 1, as: UInt8.self)))
      }
      cb = a - 128; cr = b - 128
    } else if let frame = liveFrame {
      let img = frame.capturedImage
      CVPixelBufferLockBaseAddress(img, .readOnly)
      defer { CVPixelBufferUnlockBaseAddress(img, .readOnly) }
      guard let yBase = CVPixelBufferGetBaseAddressOfPlane(img, 0),
            let cBase = CVPixelBufferGetBaseAddressOfPlane(img, 1) else { return nil }
      let yRow = CVPixelBufferGetBytesPerRowOfPlane(img, 0)
      let cRow = CVPixelBufferGetBytesPerRowOfPlane(img, 1)
      yVal = Float(yBase.advanced(by: py * yRow + px).assumingMemoryBound(to: UInt8.self).pointee)
      let cbcr = cBase.advanced(by: (py / 2) * cRow + (px / 2) * 2).assumingMemoryBound(to: UInt8.self)
      cb = Float(cbcr[0]) - 128; cr = Float(cbcr[1]) - 128
    } else {
      return nil
    }

    // BT.601 full-range YCbCr → RGB.
    let r = yVal + 1.402 * cr
    let g = yVal - 0.344136 * cb - 0.714136 * cr
    let b = yVal + 1.772 * cb
    func clamp(_ x: Float) -> UInt8 { UInt8(max(0, min(255, x))) }
    return (clamp(r), clamp(g), clamp(b))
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
