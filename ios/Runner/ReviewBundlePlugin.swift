import Foundation
import Flutter
import ARKit
import UIKit

/// iOS review-bundle bridge — the `structura/review_bundle` MethodChannel.
///
/// The iOS twin of android `ReviewBundlePlugin.kt`, split from the capture
/// channel for the same reason: the capture channel stays focused on AR
/// session work. Two responsibilities:
///
///  1. `appInfo` — a [String: String] map of app/device facts for the bundle
///     manifest's "app" object. The Dart builder (`ReviewBundleRequest.appInfo`)
///     copies the map verbatim, so the keys are free-form — but the SAME keys
///     Android sends are provided, plus iOS-named equivalents. `androidRelease`
///     is deliberately populated with "iOS <version>" so the manifest never
///     shows an empty platform row; `iosVersion`/`osVersion` carry the plain
///     version.
///  2. `exportReviewBundle` — saves ONE zip (delivered as bytes over the
///     channel) to a destination the user picks with a document picker
///     (`UIDocumentPickerViewController(forExporting:asCopy:)`). Like Android's
///     SAF flow, NO persistable permission is taken and the pick is consumed
///     immediately. The bytes are staged in a temp file first (named with the
///     caller's suggestedName so the exported copy carries it); the channel
///     resolves with {folderName, fileName} — nil when the user cancelled, or
///     a FlutterError code "exportFailed" on any failure.
///
/// Wiring (AppDelegate, inside the rootViewController branch):
///   ReviewBundlePlugin.register(with: registrar(forPlugin: "ReviewBundlePlugin")!)
@available(iOS 13.4, *)
final class ReviewBundlePlugin: NSObject, FlutterPlugin, UIDocumentPickerDelegate {

  static let channelName = "structura/review_bundle"

  /// Used when Dart sends a blank/missing suggestedName (Android parity).
  static let defaultName = "structura-review.zip"

  /// Single in-flight export. All three fields are touched ONLY on the
  /// platform thread (method calls and the picker delegate both arrive
  /// there), so no locking is needed — the same contract as Android's
  /// pendingResult/pendingBytes/pendingName trio. The staged temp URL lives
  /// only for the picker's lifetime and is removed as soon as the result
  /// arrives.
  private var pendingResult: FlutterResult?
  private var pendingName: String?
  private var pendingStagingDir: URL?

  static func register(with registrar: FlutterPluginRegistrar) {
    let instance = ReviewBundlePlugin()
    let channel = FlutterMethodChannel(name: channelName,
                                       binaryMessenger: registrar.messenger())
    registrar.addMethodCallDelegate(instance, channel: channel)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "appInfo":
      result(appInfo())
    case "exportReviewBundle":
      exportReviewBundle(call, result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - appInfo

  /// Answers with Map<String, String> (all values are strings — the Dart side
  /// stringifies anyway, and the manifest builder wants text facts).
  private func appInfo() -> [String: String] {
    let version = osVersion()
    let hasLidar = ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh)
    // Same derivation doctrine as the Android depthApiLabel: label what the
    // pipeline can honestly use. Without LiDAR this app cannot scan at all,
    // so "unknown" (not a fictional "depthFromMotion").
    let depthLabel = hasLidar ? "lidar" : "unknown"
    return [
      "appName": appName(),
      "appVersion": (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "unknown",
      "appBuild": (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "unknown",
      "deviceManufacturer": "Apple",
      "deviceModel": deviceModelIdentifier(),
      // The Android-named key is kept for manifest parity, but it carries an
      // honest label: iOS has no ARCore, and ARKit ships with iOS (it has no
      // separate version number), so this states the engine and the iOS
      // version it runs on instead of passing the iOS version off as ARKit's.
      "androidRelease": "iOS \(version)",
      "osVersion": version,
      "iosVersion": version,
      "arcoreVersion": "ARKit (ARSession, iOS \(version))",
      "supportedDepthApi": depthLabel,
    ]
  }

  /// OS version string, e.g. "17.5.1".
  private func osVersion() -> String {
    UIDevice.current.systemVersion
  }

  /// The machine identifier (e.g. "iPhone15,2") via uname — the honest model
  /// string, not the marketing name.
  private func deviceModelIdentifier() -> String {
    var systemInfo = utsname()
    uname(&systemInfo)
    let machine = withUnsafeBytes(of: &systemInfo.machine) { (raw: UnsafeRawBufferPointer) -> String in
      var bytes: [UInt8] = []
      for b in raw {
        if b == 0 { break }
        bytes.append(b)
      }
      return String(decoding: bytes, as: UTF8.self)
    }
    return machine.isEmpty ? "unknown" : machine
  }

  /// Manifest label, falling back to the hardcoded name (Android parity).
  private func appName() -> String {
    let display = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
    let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String
    return display?.trimmingCharacters(in: .whitespaces).isEmpty == false
        ? display!.trimmingCharacters(in: .whitespaces)
        : (name?.trimmingCharacters(in: .whitespaces).isEmpty == false
            ? name!.trimmingCharacters(in: .whitespaces)
            : "Structura")
  }

  // MARK: - exportReviewBundle

  /// Launches the export picker. The staged bytes are consumed in the
  /// delegate callback (`didPickDocumentsAt` / `wasCancelled`), which is also
  /// where the held `result` settles — exactly Android's onActivityResult
  /// flow.
  private func exportReviewBundle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard let args = call.arguments as? [String: Any] else {
      result(FlutterError(code: "exportFailed", message: "Missing arguments.", details: nil))
      return
    }
    let typed = args["bytes"] as? FlutterStandardTypedData
    guard let data = typed?.data, !data.isEmpty else {
      result(FlutterError(code: "exportFailed", message: "Missing 'bytes' (Uint8List) argument.", details: nil))
      return
    }
    if pendingResult != nil {
      result(FlutterError(code: "exportFailed", message: "An export is already in progress — wait for it to settle.", details: nil))
      return
    }
    guard #available(iOS 14.0, *) else {
      result(FlutterError(code: "exportFailed", message: "Review-bundle export needs iOS 14 or later.", details: nil))
      return
    }

    let suggested = sanitizeZipName(args["suggestedName"] as? String)

    // Stage the bytes in a unique temp directory, named with the suggested
    // file name — the picker's asCopy:true export keeps the source file name,
    // so this is what makes `fileName` in the result honest.
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("structura-export-\(UUID().uuidString)", isDirectory: true)
    do {
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      try data.write(to: dir.appendingPathComponent(suggested), options: .atomic)
    } catch {
      try? FileManager.default.removeItem(at: dir)
      result(FlutterError(code: "exportFailed", message: "Could not stage the bundle: \(error.localizedDescription)", details: nil))
      return
    }

    pendingResult = result
    pendingName = suggested
    pendingStagingDir = dir

    let picker = UIDocumentPickerViewController(forExporting: [dir.appendingPathComponent(suggested)], asCopy: true)
    picker.delegate = self

    // Method-channel calls arrive on the platform (main) thread — the same
    // thread UI presentation needs — so a direct present is safe (the AR
    // plugin presents its controller the same way).
    guard let root = UIApplication.shared.keyWindow?.rootViewController
        ?? UIApplication.shared.windows.first?.rootViewController else {
      cleanupStaging()
      result(FlutterError(code: "exportFailed", message: "No view controller to present the picker from.", details: nil))
      return
    }
    root.present(picker, animated: true)
  }

  // MARK: - UIDocumentPickerDelegate

  /// The user picked a destination: iOS copied the staged file there
  /// (asCopy:true). Resolve {folderName, fileName} — the same shape Android's
  /// writeBundle returns.
  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard let result = pendingResult else { return }
    cleanupStaging()
    var folderName = "Files"
    var fileName = pendingName ?? ReviewBundlePlugin.defaultName
    if let dest = urls.first {
      let folder = dest.deletingLastPathComponent().lastPathComponent
      if !folder.isEmpty { folderName = folder }
      let name = dest.lastPathComponent
      if !name.isEmpty { fileName = name }
    }
    result(["folderName": folderName, "fileName": fileName])
  }

  /// Cancel / dismissal: resolve null, not an error (Android parity).
  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    guard let result = pendingResult else { return }
    cleanupStaging()
    result(nil)
  }

  /// Release the staged files and the held callback state. Call BEFORE
  /// invoking the saved result (the handler may re-enter).
  private func cleanupStaging() {
    if let dir = pendingStagingDir {
      try? FileManager.default.removeItem(at: dir)
    }
    pendingStagingDir = nil
    pendingName = nil
    pendingResult = nil
  }

  // MARK: - naming (Android BundleNaming parity)

  /// Reduce a caller-supplied file name to a single, picker-safe segment:
  /// path parts stripped, characters outside the common safe set replaced
  /// with "_", and a `.zip` extension guaranteed (case-insensitive check).
  private func sanitizeZipName(_ raw: String?) -> String {
    var name = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    if let lastSlash = name.lastIndex(of: "/") { name = String(name[name.index(after: lastSlash)...]) }
    if let lastBack = name.lastIndex(of: "\\") { name = String(name[name.index(after: lastBack)...]) }
    let safe = CharacterSet(charactersIn:
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._ ()-")
    name = name.unicodeScalars.map { safe.contains($0) ? String($0) : "_" }.joined()
    if name.isEmpty { return ReviewBundlePlugin.defaultName }
    if !name.lowercased().hasSuffix(".zip") { name += ".zip" }
    return name
  }
}
