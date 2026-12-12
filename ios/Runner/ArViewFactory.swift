import Foundation
import Flutter
import ARKit
import SceneKit
import UIKit

/// The Flutter platform view `structura/ar_view` (ArViewFactory + ArView).
///
/// ONE `ARSCNView` (SceneKit) whose `session` is the SAME `ARSession` the
/// capture plugin runs — a single session drives both the scanning pipeline
/// (ARSessionDelegate frames) and the camera picture (ARSCNView renders the
/// session's feed and syncs its pointOfView with the camera automatically).
/// A view created before the session starts is attached by `start()`; one
/// created after it started attaches itself from `currentSession()`.
///
/// Scene content is empty apart from what this feature draws:
///   • the live-overlay outlines (`setLiveOverlay`) — translucent, unlit,
///     double-sided polygons in WORLD coordinates (an ARSCNView's SceneKit
///     world IS the ARKit world, so the container node stays at identity and
///     no matrices are applied);
///   • the whole-camera-view surface preview (`setLiveSurfacePreview`) — the
///     accumulated scan as a point cloud in real keyframe colour;
///   • the camera backdrop (`setShowCamera`): when the camera image is
///     hidden (the default at every start), an opaque dark-grey plane
///     parented to the point of view covers the feed instead — ARSCNView has
///     no documented switch for its camera feed, so a camera-fixed quad that
///     renders first and writes no depth is the smallest SceneKit technique
///     that hides it while keeping the world-space surface visible on top.
///
/// Threading: Flutter creates platform views on the platform (main) thread,
/// so the ARSCNView is born on main; the plugin routes every later push
/// through its main-thread `forEachArView`, so node mutation always lands on
/// main too. The registration id MUST match the Dart side's UiKitView
/// viewType (`StructuraCapturePlugin.arViewTypeId`).
@available(iOS 13.4, *)
final class ArViewFactory: NSObject, FlutterPlatformViewFactory {

  private weak var plugin: StructuraCapturePlugin?

  init(plugin: StructuraCapturePlugin) {
    self.plugin = plugin
    super.init()
  }

  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64,
              arguments args: Any?) -> FlutterPlatformView {
    return ArView(frame: frame, viewId: viewId, plugin: plugin)
  }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    return FlutterStandardMessageCodec.sharedInstance()
  }
}

/// One platform view: wraps the shared-session ARSCNView.
@available(iOS 13.4, *)
final class ArView: NSObject, FlutterPlatformView {

  private let sceneView: ARSCNView
  /// Container for the live-overlay outline nodes — emptied and refilled
  /// wholesale on every payload. Stays at the scene root (identity).
  private let overlayRoot = SCNNode()
  /// The surface-preview point node. nil when nothing should be drawn.
  private var surfaceNode: SCNNode?
  private weak var plugin: StructuraCapturePlugin?

  init(frame: CGRect, viewId: Int64, plugin: StructuraCapturePlugin?) {
    self.plugin = plugin
    // Platform views are created on the main thread — required for UIKit/ARKit.
    sceneView = ARSCNView(frame: frame)
    super.init()
    sceneView.automaticallyUpdatesLighting = false
    sceneView.scene.rootNode.addChildNode(overlayRoot)
    // The per-frame render hook that lazily attaches the camera backdrop
    // (renderer(_:updateAtTime:) below) — the plugin's ARSessionDelegate is a
    // SEPARATE object on the session itself and is untouched by this.
    sceneView.delegate = self
    // A view created after the session started attaches to the SAME session;
    // one created earlier is attached by the plugin's start().
    if let session = plugin?.currentSession() {
      sceneView.session = session
    }
    plugin?.register(arView: self)
    // A view created mid-session shows the current overlay immediately.
    if let overlay = plugin?.latestOverlay {
      applyOverlay(overlay)
    }
    // And it adopts the camera-image flag (hidden by default, like every
    // start) — the backdrop attaches lazily on the first rendered frame.
    setShowCamera(plugin?.showCameraEnabled ?? false)
  }

  func view() -> UIView { sceneView }

  // MARK: - session wiring

  /// Render the plugin's capture session.
  func attachSession(_ session: ARSession) {
    sceneView.session = session
    // A (re-)attached session may come with a fresh point of view — drop the
    // camera backdrop so the next rendered frame re-attaches it there (or
    // leaves it off entirely when the camera is shown).
    cameraCoverNode.removeFromParentNode()
  }

  /// The capture session closed (finish/cancel): show nothing rather than a
  /// stale camera frame — a fresh, never-run session replaces the plugin's.
  func detachSession() {
    sceneView.session = ARSession()
  }

  // MARK: - live overlay (setLiveOverlay)

  /// Replace the overlay nodes with [overlay]'s outlines: one fan-triangulated
  /// SCNGeometry per object, translucent + unlit + double-sided, in WORLD
  /// coordinates. Objects with fewer than 3 outline vertices are skipped.
  func applyOverlay(_ overlay: LiveOverlayObjects) {
    clearOverlay()
    for i in 0..<overlay.counts.count {
      let n = overlay.counts[i]
      guard n >= 3 else { continue } // a closed outline needs a triangle
      let offset = overlay.pointOffset(i)
      var vertices: [SCNVector3] = []
      vertices.reserveCapacity(n)
      for j in 0..<n {
        let f = offset + j * 3
        vertices.append(SCNVector3(x: overlay.points[f], y: overlay.points[f + 1],
                                   z: overlay.points[f + 2]))
      }
      let source = SCNGeometrySource(vertices: vertices)
      let element = SCNGeometryElement(indices: LiveOverlayCodec.fanIndices(n),
                                       primitiveType: .triangles)
      let geometry = SCNGeometry(sources: [source], elements: [element])
      let material = SCNMaterial()
      material.lightingModel = .constant // unlit — the camera picture shows through
      material.isDoubleSided = true
      let rgb = LiveOverlayCodec.classColor(overlay.classCodes[i])
      material.diffuse.contents = UIColor(red: CGFloat(rgb.r), green: CGFloat(rgb.g),
                                          blue: CGFloat(rgb.b), alpha: 1)
      geometry.materials = [material]
      let node = SCNNode(geometry: geometry)
      // opacity = the object's alpha × the ONE global dimmer (Android
      // LiveOverlayCodec.OVERLAY_ALPHA parity — no second factor anywhere).
      node.opacity = CGFloat(max(0, min(1, overlay.alphas[i] * LiveOverlayCodec.overlayAlpha)))
      node.renderingOrder = 100 // draw above everything else in the (empty) scene
      overlayRoot.addChildNode(node)
    }
  }

  /// Remove every overlay node (a clear, or before a rebuild).
  func clearOverlay() {
    overlayRoot.childNodes.forEach { $0.removeFromParentNode() }
  }

  // MARK: - surface preview (setLiveSurfacePreview)

  /// Replace the surface-preview node: the accumulated scan as a point cloud
  /// in WORLD coordinates (~3 px × screen scale), drawn in REAL COLOUR — the
  /// payload is interleaved xyzrgb, 6 floats per point with rgb 0..1 sampled
  /// from the keyframes; the legacy xyz-only payload (3 floats per point)
  /// still draws plain white.
  func applySurfacePoints(_ floats: [Float], count: Int) {
    clearSurfacePoints()
    let stride = floats.count >= count * 6 ? 6 : 3
    guard count > 0, floats.count >= count * stride else { return }
    var vertices: [SCNVector3] = []
    vertices.reserveCapacity(count)
    var colours: [Float] = [] // 3 floats per point, only for the 6-float payload
    if stride == 6 { colours.reserveCapacity(count * 3) }
    var indices: [Int32] = []
    indices.reserveCapacity(count)
    for i in 0..<count {
      let f = i * stride
      vertices.append(SCNVector3(x: floats[f], y: floats[f + 1], z: floats[f + 2]))
      indices.append(Int32(i))
      if stride == 6 {
        colours.append(floats[f + 3]); colours.append(floats[f + 4])
        colours.append(floats[f + 5])
      }
    }
    let source = SCNGeometrySource(vertices: vertices)
    var sources = [source]
    if stride == 6 {
      // Per-vertex colour source (semantic .color): SceneKit multiplies it
      // with the (white) diffuse, so with the constant lighting model the
      // point shows exactly the sent colour. Floats packed little-endian
      // explicitly, matching this file's decodeFloats convention.
      var colourBytes = [UInt8]()
      colourBytes.reserveCapacity(colours.count * 4)
      for c in colours {
        let bits = c.bitPattern
        colourBytes.append(UInt8(truncatingIfNeeded: bits))
        colourBytes.append(UInt8(truncatingIfNeeded: bits >> 8))
        colourBytes.append(UInt8(truncatingIfNeeded: bits >> 16))
        colourBytes.append(UInt8(truncatingIfNeeded: bits >> 24))
      }
      sources.append(SCNGeometrySource(
        data: Data(colourBytes),
        semantic: .color,
        vectorCount: count,
        usesFloatComponents: true,
        componentsPerVector: 3,
        bytesPerComponent: MemoryLayout<Float>.size,
        dataOffset: 0,
        dataStride: MemoryLayout<Float>.size * 3))
    }
    let element = SCNGeometryElement(indices: indices, primitiveType: .point)
    let scale = UIScreen.main.scale
    element.pointSize = 3 * scale
    element.minimumPointScreenSpaceRadius = 1
    element.maximumPointScreenSpaceRadius = 3 * scale
    let geometry = SCNGeometry(sources: sources, elements: [element])
    let material = SCNMaterial()
    material.lightingModel = .constant
    material.diffuse.contents = UIColor.white // multiplied by the vertex colour
    geometry.materials = [material]
    let node = SCNNode(geometry: geometry)
    node.opacity = 0.55
    node.renderingOrder = 99 // under the outlines, above the camera backdrop
    sceneView.scene.rootNode.addChildNode(node)
    surfaceNode = node
  }

  /// Remove the surface-preview node (disabled, or nothing scanned yet).
  func clearSurfacePoints() {
    surfaceNode?.removeFromParentNode()
    surfaceNode = nil
  }

  // MARK: - camera image (setShowCamera)

  /// The adopted `setShowCamera` flag: false (the plugin's default at every
  /// start) draws the opaque dark-grey backdrop instead of the camera feed.
  private var showCamera = false
  /// The backdrop node: an opaque, unlit plane PARENTED TO THE POINT OF VIEW
  /// so it is camera-fixed — the ARSCNView updates only the point of view's
  /// own transform each frame, so a child rides the camera exactly. Built
  /// once; attached lazily because the point of view does not exist until
  /// ARKit delivers its first frame.
  private let cameraCoverNode = SCNNode()

  /// Show the camera feed (`true`) or the neutral backdrop (`false`).
  func setShowCamera(_ enabled: Bool) {
    showCamera = enabled
    if enabled {
      // The backdrop must vanish COMPLETELY: out of the scene, geometry freed.
      cameraCoverNode.removeFromParentNode()
      cameraCoverNode.geometry = nil
    }
    // Hiding attaches lazily on the next rendered frame (see ensureCameraCover).
  }

  /// Attach the backdrop to the point of view when hidden and not yet
  /// attached. Called from the render hook every frame — two property reads
  /// when there is nothing to do.
  private func ensureCameraCover() {
    guard !showCamera, cameraCoverNode.parent == nil,
          let pov = sceneView.pointOfView else { return }
    let plane = SCNPlane(width: 12, height: 12) // metres, scene units
    let material = SCNMaterial()
    material.lightingModel = .constant // ONE flat colour, no shading
    // 0x1C1C1E — the neutral dark grey the hidden-camera view shows.
    material.diffuse.contents = UIColor(red: 0x1C / 255.0, green: 0x1C / 255.0,
                                        blue: 0x1E / 255.0, alpha: 1)
    // It writes NO depth: a world point beyond its 6 m distance must still
    // pass the depth test (with depth writing it would be culled behind the
    // backdrop). It reads no depth either — it is a pure background.
    material.writesToDepthBuffer = false
    material.readsFromDepthBuffer = false
    plane.materials = [material]
    cameraCoverNode.geometry = plane
    // Draw FIRST — under the surface points (99) and the overlays (100).
    cameraCoverNode.renderingOrder = -1
    pov.addChildNode(cameraCoverNode)
    // Centred 6 m in front of the camera: the 12×12 m plane there spans ±45°
    // around the view axis — beyond every iPhone camera's field of view — so
    // the whole portrait picture is covered at any device size.
    cameraCoverNode.position = SCNVector3(0, 0, -6)
  }
}

/// The per-frame hook ArView uses to lazily attach the camera backdrop: the
/// ARSCNView's point of view does not exist until ARKit's first frame, so the
/// attach is retried on every rendered frame until it sticks (a no-op of two
/// property reads once attached). Setting ARSCNView's delegate never touches
/// the session's own delegate — the plugin keeps receiving frames there, and
/// tracking is unaffected by what is (not) rendered.
@available(iOS 13.4, *)
extension ArView: SCNSceneRendererDelegate {
  func renderer(_ renderer: SCNSceneRenderer, updateAtTime time: TimeInterval) {
    ensureCameraCover()
  }
}

// ── the setLiveOverlay wire contract (Android LiveOverlayObjects/Codec parity) ──

/// One immutable live-overlay snapshot: the provisional plane objects fitted
/// by Dart's Phase 2 worker, handed to the AR views as closed world-space
/// outlines to draw as translucent polygons. Replaced WHOLESALE — never
/// mutated after construction.
@available(iOS 13.4, *)
final class LiveOverlayObjects {
  /// XYZ triples in metres, scan world frame, concatenated per object.
  let points: [Float]
  /// Closed-outline vertex count per object (drawn in array order).
  let counts: [Int]
  /// Per-object class code (0 ground, 1 road, 2 wall, 3 sheetPile,
  /// 4 unclassifiedPlane, 5 ceiling).
  let classCodes: [Int]
  /// Per-object opacity 0..1 as sent by Dart (fit confidence, × 0.35 when
  /// stale); the global dimmer is [LiveOverlayCodec.overlayAlpha].
  let alphas: [Float]

  init(points: [Float], counts: [Int], classCodes: [Int], alphas: [Float]) {
    self.points = points
    self.counts = counts
    self.classCodes = classCodes
    self.alphas = alphas
  }

  /// Float offset of object [index]'s first vertex inside [points].
  func pointOffset(_ index: Int) -> Int {
    var floats = 0
    for i in 0..<index { floats += counts[i] }
    return floats * 3
  }
}

/// The pure pieces of the `setLiveOverlay` channel contract: strict typed
/// validation (every rejection is typed — the currently drawn overlay is
/// never touched by a bad payload), the per-class colour table, and the
/// fan-triangulation pattern the renderer uploads.
enum LiveOverlayCodec {

  /// The MethodChannel error code for any rejected overlay payload.
  static let errorInvalid = "invalid-overlay"

  /// The single GLOBAL overlay opacity multiplier — Dart sends each object's
  /// alpha as its raw fit confidence (× 0.35 when stale) and the renderer
  /// multiplies by this so the camera image stays readable underneath. No
  /// second factor may dim the overlay on either side, or the two would
  /// compound into near-invisibility (Android LiveOverlayCodec.OVERLAY_ALPHA).
  static let overlayAlpha: Float = 0.45

  /// The typed rejection behind the `invalid-overlay` error.
  struct InvalidOverlay: Error {
    let message: String
  }

  /// Per-class base colours as sRGB floats 0..1. Codes 0..4 mirror Android's
  /// LiveOverlayCodec table exactly; 5 (ceiling) has no Android colour yet —
  /// pure yellow is chosen here until Android defines one.
  static func classColor(_ code: Int) -> (r: Float, g: Float, b: Float) {
    switch code {
    case 0: return (0.298, 0.686, 0.314)   // ground — green-ish
    case 1: return (0.38, 0.38, 0.38)      // road — dark grey
    case 2: return (0.298, 0.761, 1.0)     // wall — brand cyan 0x4CC2FF
    case 3: return (1.0, 0.757, 0.043)     // sheet pile — amber
    case 4: return (1.0, 1.0, 1.0)         // unclassified plane — white
    case 5: return (1.0, 1.0, 0.0)         // ceiling — yellow (iOS-only choice)
    default: return (1.0, 1.0, 1.0)        // ANY unknown code draws white
    }
  }

  /// Validate one overlay payload EXACTLY as the channel contract demands
  /// (Android LiveOverlayCodec.parse): every argument present and decodable,
  /// per-object arrays of equal length, points a multiple of three with
  /// sum(counts)·3 == size, every count non-negative, every value finite.
  /// Any violation throws [InvalidOverlay] → the plugin answers
  /// `invalid-overlay` and does NOT touch what is currently drawn. An EMPTY
  /// payload (no points, or every count zero) is VALID and simply draws
  /// nothing (a clear).
  static func parse(_ args: [String: Any]?) throws -> LiveOverlayObjects {
    let requireMsg = "setLiveOverlay requires points, counts, classCodes and alphas"
    guard let args,
          let points = floatArray(args["points"]),
          let counts = intArray(args["counts"]),
          let classCodes = intArray(args["classCodes"]),
          let alphas = floatArray(args["alphas"]) else {
      throw InvalidOverlay(message: requireMsg)
    }
    guard counts.count == classCodes.count, counts.count == alphas.count else {
      throw InvalidOverlay(message:
        "overlay arrays disagree: \(counts.count) counts, " +
        "\(classCodes.count) classCodes, \(alphas.count) alphas")
    }
    guard points.count % 3 == 0 else {
      throw InvalidOverlay(message:
        "overlay points must be XYZ triples, got \(points.count) floats")
    }
    var vertexSum = 0
    for c in counts {
      guard c >= 0 else { throw InvalidOverlay(message: "negative outline count") }
      vertexSum += c
    }
    guard vertexSum * 3 == points.count else {
      throw InvalidOverlay(message:
        "sum(counts)·3 must equal points.size: \(vertexSum)·3 vs \(points.count)")
    }
    for f in points where !f.isFinite {
      throw InvalidOverlay(message: "non-finite overlay point")
    }
    for a in alphas where !a.isFinite {
      throw InvalidOverlay(message: "non-finite overlay alpha")
    }
    return LiveOverlayObjects(points: points, counts: counts,
                              classCodes: classCodes, alphas: alphas)
  }

  /// Fan-triangulation of a CLOSED outline of [n] vertices in order: the
  /// triangles (0, i, i+1) for i in 1 until n−1 — exactly n−2 triangles, the
  /// winding the renderer uploads (the material is double-sided, so fill is
  /// winding-independent; the pattern is pinned by the Android renderer and
  /// mirrored here). Fewer than 3 vertices → an empty array.
  static func fanIndices(_ n: Int) -> [Int32] {
    guard n >= 3 else { return [] }
    var out: [Int32] = []
    out.reserveCapacity((n - 2) * 3)
    for i in 1..<(n - 1) {
      out.append(0)
      out.append(Int32(i))
      out.append(Int32(i + 1))
    }
    return out
  }

  // MARK: tolerant argument decoders

  /// Decode a float payload: a FlutterStandardTypedData carrying float32
  /// (Dart `Float32List`) or plain bytes, or a list of numbers. nil when the
  /// value is absent or of an unusable type — the parse reports that.
  private static func floatArray(_ any: Any?) -> [Float]? {
    if let td = any as? FlutterStandardTypedData {
      switch td.type {
      case .float32:
        return decodeFloats(td.data)
      case .uInt8: // Dart Uint8List carrying raw float32 bytes
        guard td.data.count % 4 == 0 else { return nil }
        return decodeFloats(td.data)
      default:
        return nil
      }
    }
    if let nums = any as? [NSNumber] { return nums.map { $0.floatValue } }
    if let vals = any as? [Float] { return vals }
    if let vals = any as? [Double] { return vals.map { Float($0) } }
    return nil
  }

  /// Decode an integer payload: a FlutterStandardTypedData carrying int32
  /// (Dart `Int32List`), or a list of numbers.
  private static func intArray(_ any: Any?) -> [Int]? {
    if let td = any as? FlutterStandardTypedData {
      switch td.type {
      case .int32:
        let n = td.data.count / 4
        guard n > 0 else { return [] }
        var raw = [Int32](repeating: 0, count: n)
        td.data.withUnsafeBytes { src in
          _ = raw.withUnsafeMutableBytes { dst in
            memcpy(dst.baseAddress, src.baseAddress, n * 4)
          }
        }
        return raw.map { Int($0) }
      default:
        return nil
      }
    }
    if let nums = any as? [NSNumber] { return nums.map { $0.intValue } }
    if let vals = any as? [Int] { return vals }
    return nil
  }

  /// Copy raw bytes into host-endian [Float]s through memcpy (alignment- and
  /// endianness-safe: both ends are little-endian ARM64 devices, matching the
  /// whole channel's convention).
  private static func decodeFloats(_ data: Data) -> [Float] {
    let n = data.count / 4
    guard n > 0 else { return [] }
    var out = [Float](repeating: 0, count: n)
    data.withUnsafeBytes { src in
      _ = out.withUnsafeMutableBytes { dst in
        memcpy(dst.baseAddress, src.baseAddress, n * 4)
      }
    }
    return out
  }
}
