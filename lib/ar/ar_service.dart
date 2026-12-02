import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../capture/capture_channel.dart';
import '../export/export_service.dart';
import '../export/exporters.dart';
import '../model/scan.dart';

/// ar_service — view/walk the scanned space at REAL scale in AR.
///
/// The scan is measured in metres, so it can be placed back into the world at
/// true size: stand your captured condo in the room as a hologram, walk around a
/// scanned object on your desk. On iOS this uses **AR Quick Look** — export the
/// scan to USDZ (the native Model I/O exporter already exists), then hand the file
/// to the system AR viewer, which handles placement, scale, and walk-around for
/// free. No custom AR renderer needed for v1; honest real-scale by construction.
///
/// Android: ARCore Scene Viewer takes a glTF/GLB the same way (wired later).
class ArService {
  static const _channel = MethodChannel('structura/ar');

  final ExportService _export;
  ArService([ExportService? export]) : _export = export ?? ExportService();

  /// True when this device can present AR (has ARKit/ARCore + the viewer).
  Future<bool> isSupported() async {
    try {
      return await _channel.invokeMethod<bool>('isSupported') ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      // No AR plugin on this platform build (Android/desktop/test host).
      return false;
    }
  }

  /// The real, per-platform availability of "View in AR", so the viewer can
  /// DISABLE the button (with the reason in its tooltip) instead of letting the
  /// user tap into a guaranteed failure. Checked when the viewer opens and
  /// again whenever processing changes the mesh.
  ///
  ///   • no mesh → the USDZ/glTF AR hand-off has no geometry to place.
  ///   • iOS → AR Quick Look (iOS 12+): the native plugin answers `isSupported`
  ///     with `ARWorldTrackingConfiguration.isSupported`.
  ///   • Android → ARCore installed and supported: the capture plugin's
  ///     `querySupport` already wraps `ArCoreApk.checkAvailability` — reused
  ///     here so "ARCore missing but installable" is distinguished from a
  ///     device that can never run AR (`canInstall` → offer the install).
  ///   • anything else (desktop/web/test host) → platform-unsupported.
  Future<ArAvailability> checkAvailability(Scan scan) async {
    if (scan.mesh.isEmpty) return ArAvailability.noMesh;
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      try {
        final ok = await _channel.invokeMethod<bool>('isSupported') ?? false;
        return ok
            ? ArAvailability.supported
            : ArAvailability.deviceUnsupported;
      } on PlatformException {
        return ArAvailability.deviceUnsupported;
      } on MissingPluginException {
        return ArAvailability.platformUnsupported;
      }
    }
    if (defaultTargetPlatform == TargetPlatform.android) {
      // ARCore availability — the same check the capture setup sheet shows.
      // PlatformException/MissingPlugin land as "no capture plugin on this
      // build", which for AR viewing means unsupported, honestly.
      try {
        final support = await CaptureChannel.instance.querySupport();
        if (support.supported) return ArAvailability.supported;
        return support.canInstall
            ? ArAvailability.arCoreMissing
            : ArAvailability.deviceUnsupported;
      } on Object {
        return ArAvailability.deviceUnsupported;
      }
    }
    return ArAvailability.platformUnsupported;
  }

  /// Export the scan to an AR-ready file and open the system AR viewer on it, so
  /// the user can place + walk the scan at real scale. Returns when the viewer is
  /// dismissed. Throws [ArException] on failure (no support, export failed).
  Future<void> viewInAR(Scan scan) async {
    // USDZ for Apple AR Quick Look; the native exporter round-trips the mesh.
    final String path;
    try {
      path = await _export.writeToFile(scan, ExportFormat.usdz);
    } on Object catch (e) {
      throw ArException('Could not prepare the scan for AR: $e');
    }
    try {
      await _channel.invokeMethod<void>('viewInAR', {'path': path});
    } on PlatformException catch (e) {
      throw ArException(e.message ?? 'AR view failed');
    }
  }
}

class ArException implements Exception {
  ArException(this.message);
  final String message;
  @override
  String toString() => 'ArException: $message';
}

/// Why "View in AR" can or can't run on this device, determined BEFORE the tap
/// so the viewer can grey the button out with an honest reason.
enum ArAvailability {
  /// Place + walk the scan at real scale.
  supported,

  /// The scan has no triangulated mesh yet — the AR hand-off (USDZ/glTF) has
  /// nothing to place. Meshing is queued; re-check after processing.
  noMesh,

  /// Android: ARCore works on this hardware but Google Play Services for AR
  /// isn't installed (or needs an update) — the user can fix it via
  /// [CaptureChannel.requestArCoreInstall].
  arCoreMissing,

  /// The device itself can't run AR (not ARKit-capable / ARCore
  /// UNSUPPORTED_DEVICE_NOT_CAPABLE). No install will fix it.
  deviceUnsupported,

  /// The platform has no AR plugin at all (desktop/web/test build).
  platformUnsupported,
}

extension ArAvailabilityReason on ArAvailability {
  /// The short, quoted-verbatim reason under the "View in AR —" prefix in the
  /// disabled button's tooltip/label.
  String get shortReason => switch (this) {
        ArAvailability.supported => 'real scale',
        ArAvailability.noMesh => 'needs mesh (queued)',
        ArAvailability.arCoreMissing => 'ARCore not installed on this device',
        ArAvailability.deviceUnsupported => 'AR not supported on this device',
        ArAvailability.platformUnsupported => 'not supported on this platform',
      };

  /// Full sentence for toasts/logs.
  String get reason => switch (this) {
        ArAvailability.supported => 'Open in AR at real scale',
        ArAvailability.noMesh =>
          'AR preview needs a triangulated mesh — meshing is queued',
        ArAvailability.arCoreMissing =>
          'View in AR needs Google Play Services for AR (ARCore) — install '
              'it, then reopen the scan',
        ArAvailability.deviceUnsupported =>
          'This device can’t run AR (no ARKit / ARCore support)',
        ArAvailability.platformUnsupported =>
          'AR viewing isn’t available on this platform',
      };

  bool get supported => this == ArAvailability.supported;
}
