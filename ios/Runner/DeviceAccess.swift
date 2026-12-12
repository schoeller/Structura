import Foundation
import AVFoundation
import CoreLocation
import ARKit
import simd
import UIKit
import Flutter

/// Device access + on-device diagnostics for the `structura/capture` channel
/// — the iOS half of what Android's StructuraCapturePlugin handles inline:
///
///   • `requestAccess`   — argument `kind` ("camera" | "location") →
///     {"status": "granted" | "denied" | "notDetermined"}. "notDetermined" is
///     answered ONLY when the request could not be made (a prompt was never
///     shown because the Info.plist usage string is missing, the status is
///     unreadable, or a location prompt got no answer within 60 s). The Dart
///     side routes "denied" to its Settings button (`openAppSettings`).
///   • `openAppSettings` — opens UIApplication.openSettingsURLString and
///     answers whether the open call succeeded.
///   • `runSelfTest`     — the same result-map shape as Android's
///     `runSelfTest` ({device, report, durationMs} JSON strings) with three
///     honest, measured stages: arkit-support, mesh-packing (through the
///     EXACT fuse + STM1 encode a finish uses) and live-depth (a temporary
///     ARSession of its own — it never touches the capture plugin's session
///     or state).
///
/// Everything here runs on the main thread (method-channel calls, CoreLocation
/// and ARSession delegate callbacks and all timers land there), so no locking.
enum DeviceAccess {

  // MARK: - requestAccess

  /// Entry for the `requestAccess` case. Accepts the documented payload
  /// {"kind": "camera"|"location"}; a bare "camera"/"location" string is
  /// tolerated too. Anything else answers FlutterError "invalid-argument".
  static func requestAccess(arguments: Any?, result: @escaping FlutterResult) {
    let kind: String
    if let s = arguments as? String {
      kind = s
    } else {
      kind = (arguments as? [String: Any])?["kind"] as? String ?? ""
    }
    switch kind {
    case "camera":
      requestCameraAccess(result: result)
    case "location":
      requestLocationAccess(result: result)
    default:
      result(FlutterError(code: "invalid-argument",
                          message: "requestAccess needs kind \"camera\" or \"location\".",
                          details: nil))
    }
  }

  private static func requestCameraAccess(result: @escaping FlutterResult) {
    switch AVCaptureDevice.authorizationStatus(for: .video) {
    case .authorized:
      result(["status": "granted"])
    case .denied, .restricted:
      result(["status": "denied"])
    case .notDetermined:
      // Without the usage string iOS never shows the prompt — the request
      // could not be made; answer notDetermined instead of blaming the user.
      guard hasInfoPlistKey("NSCameraUsageDescription") else {
        result(["status": "notDetermined"])
        return
      }
      AVCaptureDevice.requestAccess(for: .video) { granted in
        // The completion lands on an arbitrary queue; the platform-channel
        // contract wants the reply on the main thread.
        DispatchQueue.main.async { result(["status": granted ? "granted" : "denied"]) }
      }
    @unknown default:
      result(["status": "notDetermined"])
    }
  }

  /// When-in-use location requests in flight. CLLocationManager's delegate
  /// reference is WEAK and a deallocated manager drops the system prompt, so
  /// each pending request is strongly held here until it resolves (entries
  /// remove themselves in finish). All access is on the main thread.
  private static var pendingLocation: [LocationPermissionRequest] = []

  private static func requestLocationAccess(result: @escaping FlutterResult) {
    // Without the usage string requestWhenInUseAuthorization CRASHES — the
    // request could not be made; answer notDetermined.
    guard hasInfoPlistKey("NSLocationWhenInUseUsageDescription") else {
      result(["status": "notDetermined"])
      return
    }
    // The manager must be created on a thread with a run loop (main — this is
    // a method-channel call) and stays alive through the request below.
    let manager = CLLocationManager()
    switch manager.authorizationStatus {
    case .authorizedAlways, .authorizedWhenInUse:
      result(["status": "granted"])
    case .denied, .restricted:
      result(["status": "denied"])
    case .notDetermined:
      let request = LocationPermissionRequest(manager: manager, result: result)
      pendingLocation.append(request)
      request.start()
    @unknown default:
      result(["status": "notDetermined"])
    }
  }

  /// One pending when-in-use request. Owns its CLLocationManager and its
  /// delegate role, and resolves EXACTLY once — from
  /// `locationManagerDidChangeAuthorization` when a determined status arrives
  /// (authorizedAlways / authorizedWhenInUse → granted, denied / restricted →
  /// denied), or from a 60 s timeout with "notDetermined" (prompt ignored).
  private final class LocationPermissionRequest: NSObject, CLLocationManagerDelegate {
    private let manager: CLLocationManager
    private let result: FlutterResult
    private var resolved = false
    private var timeout: DispatchWorkItem?

    init(manager: CLLocationManager, result: @escaping FlutterResult) {
      self.manager = manager
      self.result = result
      super.init()
    }

    func start() {
      manager.delegate = self
      let timeout = DispatchWorkItem { [weak self] in self?.finish("notDetermined") }
      self.timeout = timeout
      DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: timeout)
      manager.requestWhenInUseAuthorization()
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
      switch manager.authorizationStatus {
      case .notDetermined:
        return // the start-up echo, not an answer
      case .authorizedAlways, .authorizedWhenInUse:
        finish("granted")
      case .denied, .restricted:
        finish("denied")
      @unknown default:
        finish("notDetermined")
      }
    }

    private func finish(_ status: String) {
      guard !resolved else { return }
      resolved = true
      timeout?.cancel()
      manager.delegate = nil
      pendingLocation.removeAll { $0 === self } // break the strong reference
      DispatchQueue.main.async { [result] in result(["status": status]) }
    }
  }

  /// The Info.plist gate: the usage strings are what make the prompts (and a
  /// missing location string a crash) — ask before requesting.
  private static func hasInfoPlistKey(_ key: String) -> Bool {
    Bundle.main.object(forInfoDictionaryKey: key) != nil
  }

  // MARK: - openAppSettings

  /// The Settings escape hatch the Dart side offers after a "denied": true
  /// exactly when the open call reported success.
  static func openAppSettings(result: @escaping FlutterResult) {
    guard let url = URL(string: UIApplication.openSettingsURLString) else {
      result(false)
      return
    }
    UIApplication.shared.open(url, options: [:]) { opened in
      // The completion arrives on the main queue already; the hop keeps the
      // FlutterResult threading contract explicit.
      DispatchQueue.main.async { result(opened) }
    }
  }

  // MARK: - runSelfTest (Android ScanFusionSelfTest parity, honest subset)

  /// Wrapper: a throw anywhere in the synchronous build path surfaces as the
  /// typed "self-test-failed" error (Dart maps it to a failed outcome).
  static func runSelfTest(plugin: StructuraCapturePlugin, result: @escaping FlutterResult) {
    do {
      try runSelfTestImpl(plugin: plugin, result: result)
    } catch {
      result(FlutterError(code: "self-test-failed",
                          message: "Self-test failed: \(error.localizedDescription)",
                          details: nil))
    }
  }

  private static func runSelfTestImpl(plugin: StructuraCapturePlugin,
                                      result: @escaping FlutterResult) throws {
    // ── a. arkit-support ──────────────────────────────────────────────────
    let worldTracking = ARWorldTrackingConfiguration.isSupported
    var sceneReconstruction = false
    if #available(iOS 14.0, *) {
      sceneReconstruction = ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh)
    }
    let arkitSupports = worldTracking && sceneReconstruction
    let supportDetail: String
    if !worldTracking && !sceneReconstruction {
      supportDetail = "ARKit world tracking and scene reconstruction are both unsupported"
    } else if !worldTracking {
      supportDetail = "ARKit world tracking unsupported"
    } else if !sceneReconstruction {
      supportDetail = "world tracking OK — scene reconstruction (LiDAR mesh) unsupported"
    } else {
      supportDetail = "world tracking + scene reconstruction OK"
    }

    // ── b. mesh-packing — the EXACT fuse + STM1 path finish/checkpoint use ─
    // A synthetic closed cube (per-face normals, colour plane on via a
    // sampler) goes through the same function a finish feeds the accumulated
    // anchors to. Verification is decode-free: the STM1 header's counts ARE
    // the finish path's counts (encodeStm1 writes exactly positions.count/3
    // and indices.count there), so the stage reads those two fields back.
    let blob = plugin.fuseMeshToBlob(samplers: [ColorSampler(synthetic: true)],
                                     anchors: [syntheticCube()])
    // A blob too short for its own header means the encoder produced garbage
    // — a genuine self-test failure surfaced as the typed error, not a fake
    // "0 vertices" pass/fail.
    guard blob.count >= 12 else {
      throw NSError(domain: "structura.capture.self-test", code: 1, userInfo: [
        NSLocalizedDescriptionKey: "mesh packing produced no STM1 blob (\(blob.count) bytes)",
      ])
    }
    let vertices = headerCount(in: blob, at: 4)
    let triangles = headerCount(in: blob, at: 8)

    // Reply state — a reference type so the live probe's ESCAPING completion
    // can append its stage and assemble the reply (an escaping closure cannot
    // capture a mutable local).
    let build = SelfTestBuild(startNanos: SessionStats.nowNanos(),
                              vertices: vertices, triangles: triangles,
                              worldTracking: worldTracking,
                              sceneReconstruction: sceneReconstruction)
    build.stages.append(stage("arkit-support", pass: arkitSupports, detail: supportDetail))
    build.stages.append(stage("mesh-packing", pass: vertices > 0 && triangles > 0,
                              detail: "vertices \(vertices), triangles \(triangles)"))

    // ── c. live-depth — only when the support stage passed AND the camera is
    // already granted (this test NEVER prompts). Runs a temporary ARSession
    // beside the plugin's own (idle) session without touching its state.
    if !arkitSupports {
      build.finish(with: stage("live-depth", pass: false,
                               detail: "not run: scene reconstruction unsupported"),
                   result)
    } else if AVCaptureDevice.authorizationStatus(for: .video) != .authorized {
      build.finish(with: stage("live-depth", pass: false,
                               detail: "camera access not granted"),
                   result)
    } else {
      SelfTestSessionProbe.run(forSeconds: 3.0) { probe in
        let pass = probe.frames >= 20
            && (probe.depthFrames >= 1 || probe.meshVertices > 0)
        build.finish(with: stage("live-depth", pass: pass,
                                 detail: "frames \(probe.frames), "
                                     + "depthFrames \(probe.depthFrames), "
                                     + "meshVertices \(probe.meshVertices)"),
                     result)
      }
    }
  }

  /// The self-test's accumulated reply state.
  private final class SelfTestBuild {
    var stages: [[String: Any]] = []
    let startNanos: Int64
    let vertices: Int
    let triangles: Int
    let worldTracking: Bool
    let sceneReconstruction: Bool

    init(startNanos: Int64, vertices: Int, triangles: Int,
         worldTracking: Bool, sceneReconstruction: Bool) {
      self.startNanos = startNanos
      self.vertices = vertices
      self.triangles = triangles
      self.worldTracking = worldTracking
      self.sceneReconstruction = sceneReconstruction
    }

    /// Assemble and deliver the Android-shaped reply:
    ///   {report: String(json), device: String(json), durationMs: Int}
    /// JSONSerialization writes the booleans as true/false and the numbers as
    /// numbers — exactly the shapes lib/capture/self_test.dart parses.
    func finish(with liveStage: [String: Any]?, _ result: @escaping FlutterResult) {
      if let live = liveStage { stages.append(live) }
      let report: [String: Any] = [
        "passed": stages.allSatisfy { ($0["pass"] as? Bool) ?? false },
        // ARKit's reconstruction resolution is OS-fixed — no voxel of our own.
        "voxelMm": 0.0,
        "vertices": vertices,
        "triangles": triangles,
        "stages": stages,
      ]
      let device: [String: Any] = [
        "model": deviceModel(),
        "android": "iOS \(UIDevice.current.systemVersion)",
        "arcoreSupported": worldTracking,
        "depthModeSupported": sceneReconstruction,
      ]
      let durationMs = Int((SessionStats.nowNanos() - startNanos) / 1_000_000)
      result([
        "report": jsonString(report),
        "device": jsonString(device),
        "durationMs": durationMs,
      ])
    }
  }

  /// One measured stage: availability/packing checks, not geometric error —
  /// rmsMm/maxMm are honest zeros (Dart's SelfTestStage reads them as num).
  private static func stage(_ name: String, pass: Bool, detail: String) -> [String: Any] {
    ["name": name, "rmsMm": 0.0, "maxMm": 0.0, "pass": pass, "detail": detail]
  }

  /// The synthetic packing input: a CLOSED cube — 24 vertices (4 per face,
  /// exact per-face normals), 12 outward-wound triangles, 10 cm on a side in
  /// metres, identity anchor transform — the same coordinate conventions as a
  /// real ARMeshAnchor snapshot.
  private static func syntheticCube() -> StructuraCapturePlugin.MeshAnchorSnapshot {
    let s: Float = 0.05 // half-extent, metres
    // (normal, u, v) per face with u × v = n, so the corner order below is
    // CCW seen from outside and triangles (0,1,2)/(0,2,3) wind outward.
    let faces: [(n: SIMD3<Float>, u: SIMD3<Float>, v: SIMD3<Float>)] = [
      (SIMD3( 1,  0,  0), SIMD3( 0, 0, -1), SIMD3(0, 1, 0)),
      (SIMD3(-1,  0,  0), SIMD3( 0, 0,  1), SIMD3(0, 1, 0)),
      (SIMD3( 0,  1,  0), SIMD3( 1, 0,  0), SIMD3(0, 0, 1)),
      (SIMD3( 0, -1,  0), SIMD3( 1, 0,  0), SIMD3(0, 0, -1)),
      (SIMD3( 0,  0,  1), SIMD3( 1, 0,  0), SIMD3(0, 1, 0)),
      (SIMD3( 0,  0, -1), SIMD3(-1, 0,  0), SIMD3(0, 1, 0)),
    ]
    var positions: [Float] = []
    var normals: [Float] = []
    var indices: [UInt32] = []
    positions.reserveCapacity(24 * 3)
    normals.reserveCapacity(24 * 3)
    indices.reserveCapacity(36)
    var base: UInt32 = 0
    for face in faces {
      // Written as separate typed statements: one combined SIMD expression made
      // the Swift type-checker give up ("unable to type-check in reasonable time").
      let nAxis: SIMD3<Float> = face.n
      let uAxis: SIMD3<Float> = face.u
      let vAxis: SIMD3<Float> = face.v
      let sF: Float = s
      let c: SIMD3<Float> = nAxis * sF
      let du: SIMD3<Float> = uAxis * sF
      let dv: SIMD3<Float> = vAxis * sF
      let corners: [SIMD3<Float>] = [
        c - du - dv,
        c + du - dv,
        c + du + dv,
        c - du + dv,
      ]
      for v in corners {
        positions.append(v.x); positions.append(v.y); positions.append(v.z)
        normals.append(face.n.x); normals.append(face.n.y); normals.append(face.n.z)
      }
      indices.append(contentsOf: [base, base + 1, base + 2, base, base + 2, base + 3])
      base += 4
    }
    // Raw face bytes, little-endian UInt32 — the width fuseMeshToBlob reads
    // when bytesPerIndex is 4.
    var faceBytes: [UInt8] = []
    faceBytes.reserveCapacity(indices.count * 4)
    for i in indices {
      faceBytes.append(UInt8(truncatingIfNeeded: i))
      faceBytes.append(UInt8(truncatingIfNeeded: i >> 8))
      faceBytes.append(UInt8(truncatingIfNeeded: i >> 16))
      faceBytes.append(UInt8(truncatingIfNeeded: i >> 24))
    }
    return StructuraCapturePlugin.MeshAnchorSnapshot(
      transform: matrix_identity_float4x4,
      positions: positions, normals: normals,
      faceBytes: faceBytes, bytesPerIndex: 4)
  }

  /// Little-endian UInt32 at `offset` of an STM1 blob (magic, vCount, iCount,
  /// flags) — 0 when the blob is too short to have the field.
  private static func headerCount(in blob: Data, at offset: Int) -> Int {
    guard blob.count >= offset + 4 else { return 0 }
    let u = UInt32(blob[offset]) | (UInt32(blob[offset + 1]) << 8)
        | (UInt32(blob[offset + 2]) << 16) | (UInt32(blob[offset + 3]) << 24)
    return Int(u)
  }

  /// Serialize a report/device object to a JSON string (the wire shape Android
  /// uses). The "{}" fallback is unreachable for the shapes built here — they
  /// are plain string/number/bool/array trees — and would only mask a bug.
  private static func jsonString(_ object: [String: Any]) -> String {
    guard JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object) else { return "{}" }
    return String(data: data, encoding: .utf8) ?? "{}"
  }

  /// "iPhone (iPhone16,1)" — UIDevice's coarse model + the utsname machine
  /// identifier (Android sends "Manufacturer Model"; the machine id is the
  /// closest precise equivalent on iOS). Falls back to the coarse model when
  /// uname has nothing to say.
  private static func deviceModel() -> String {
    var system = utsname()
    uname(&system)
    let machine = withUnsafePointer(to: &system.machine) { ptr -> String in
      ptr.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
    }
    let coarse = UIDevice.current.model
    return machine.isEmpty ? coarse : "\(coarse) (\(machine))"
  }

  /// The live-depth probe: a PRIVATE ARSessionDelegate driving its OWN
  /// temporary ARSession, so the test never touches the capture plugin's
  /// session, accumulators or event sink (the plugin is not involved at all).
  /// Counts over a fixed window: delivered frames, frames carrying LiDAR
  /// scene depth, and mesh-anchor vertices seen so far.
  private final class SelfTestSessionProbe: NSObject, ARSessionDelegate {
    private(set) var frames = 0
    private(set) var depthFrames = 0
    private var anchorVertices: [UUID: Int] = [:]
    /// Mesh-anchor vertices currently tracked by the probe session.
    var meshVertices: Int { anchorVertices.values.reduce(0, +) }

    private let session = ARSession()
    private var timer: DispatchWorkItem?

    /// Run the probe for `seconds`, then pause the session and deliver the
    /// counts ON THE MAIN THREAD. The probe ↔ timer retain pair keeps both
    /// alive for the whole window; the timer breaks it when it fires.
    static func run(forSeconds seconds: TimeInterval,
                    _ done: @escaping (SelfTestSessionProbe) -> Void) {
      let probe = SelfTestSessionProbe()
      guard let cfg = probeConfig() else {
        // Unreachable behind the arkit-support gate, but never strand the caller.
        DispatchQueue.main.async { done(probe) }
        return
      }
      let timer = DispatchWorkItem { [probe] in
        probe.session.pause()
        probe.session.delegate = nil
        probe.timer = nil // break the retain pair
        done(probe)
      }
      probe.timer = timer
      // delegateQueue defaults to the main queue, same as the plugin's session.
      probe.session.delegate = probe
      probe.session.run(cfg)
      DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: timer)
    }

    /// The probe's own configuration: world tracking + scene reconstruction
    /// at 60 fps. Deliberately NOT the plugin's makeConfig — the test must
    /// not inherit (or perturb) a capture session's settings.
    private static func probeConfig() -> ARWorldTrackingConfiguration? {
      guard ARWorldTrackingConfiguration.isSupported else { return nil }
      var sceneReconstruction = false
      if #available(iOS 14.0, *) {
        sceneReconstruction = ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh)
      }
      guard sceneReconstruction else { return nil }
      let cfg = ARWorldTrackingConfiguration()
      if #available(iOS 14.0, *) {
        cfg.sceneReconstruction = .mesh
        // ARFrame.sceneDepth is only filled when the session asks for that
        // semantic — the capture's own configuration does this too. Without it
        // the probe counted depthFrames = 0 on every frame, so the live-depth
        // stage could only pass through a mesh anchor arriving within 3 s.
        if type(of: cfg).supportsFrameSemantics(.sceneDepth) {
          cfg.frameSemantics.insert(.sceneDepth)
        }
      }
      return cfg
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
      frames += 1
      if #available(iOS 14.0, *) {
        if frame.sceneDepth != nil { depthFrames += 1 }
      }
    }

    func session(_ session: ARSession, didAdd anchors: [ARAnchor]) {
      for a in anchors {
        if let m = a as? ARMeshAnchor { anchorVertices[m.identifier] = m.geometry.vertices.count }
      }
    }

    func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) {
      for a in anchors {
        if let m = a as? ARMeshAnchor { anchorVertices[m.identifier] = m.geometry.vertices.count }
      }
    }
  }
}
