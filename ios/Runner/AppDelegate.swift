import Flutter
import UIKit

/// The app entry point — and where the native capture plugin gets **connected**.
///
/// Without this registration the `structura/capture` MethodChannel has no handler
/// on the native side, so every call from Dart (`querySupport`, `start`,
/// `finish`, …) fails with `MissingPluginException` and nothing captures. This is
/// the glue that makes the LiDAR pipeline actually run on device.
///
/// `flutter create .` (run once in the repo root) generates the rest of the iOS
/// Runner (Runner.xcodeproj, Flutter build configs, the Runner-Bridging-Header,
/// GeneratedPluginRegistrant). This file replaces the default AppDelegate it
/// makes, adding the one line that wires our plugin.
@main
@objc class AppDelegate: FlutterAppDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // Register any auto-discovered Flutter plugins (share_plus, gal, etc.).
    GeneratedPluginRegistrant.register(with: self)

    // FlutterAppDelegate creates `window` (and the root FlutterViewController)
    // INSIDE this super call — reading window?.rootViewController before it
    // sees nil, so the registration below silently never ran and every channel
    // call from Dart failed with MissingPluginException. Launch first, then wire.
    let launched = super.application(application, didFinishLaunchingWithOptions: launchOptions)

    // Register OUR native plugins against the root Flutter engine's messenger —
    // only possible now that the window/root controller above exist.
    if let controller = window?.rootViewController as? FlutterViewController {
      // StructuraCapturePlugin is @available(iOS 13.4, *) (ARKit scene
      // reconstruction) — reaching its register(with:) needs the same guard.
      if #available(iOS 13.4, *) {
        StructuraCapturePlugin.register(
          with: registrar(forPlugin: "StructuraCapturePlugin")!
        )
        _ = controller // silence unused when the plugin registers via registrar
      }
      // AR Quick Look bridge — view a scan at real scale (iOS 12+).
      if #available(iOS 12.0, *) {
        StructuraArPlugin.register(
          with: registrar(forPlugin: "StructuraArPlugin")!
        )
      }
      // Review-bundle bridge — appInfo + the export picker for the zip
      // (channel 'structura/review_bundle'). Same availability gate as the
      // capture plugin (the export picker itself needs iOS 14 and fails
      // typed below that).
      if #available(iOS 13.4, *) {
        ReviewBundlePlugin.register(
          with: registrar(forPlugin: "ReviewBundlePlugin")!
        )
      }
    }

    return launched
  }
}
