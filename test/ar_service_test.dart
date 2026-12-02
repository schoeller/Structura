import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/ar/ar_service.dart';
import 'package:structura/model/scan.dart';

/// [ArService.checkAvailability] — the real per-platform decision behind the
/// viewer's "View in AR" button. The button must never be enabled when the tap
/// would fail, so each platform outcome is pinned here:
///
///   • iOS   → the `structura/ar` channel (`ARWorldTrackingConfiguration
///             .isSupported` — AR Quick Look, iOS 12+).
///   • Android → the capture plugin's `querySupport` (ArCoreApk availability),
///             with `canInstall` distinguishing "install Google Play Services
///             for AR" from "this phone can never run AR".
///   • other platforms → unsupported, honestly.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final service = ArService();
  const arChannel = MethodChannel('structura/ar');
  const captureChannel = MethodChannel('structura/capture');

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(arChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(captureChannel, null);
  });

  Scan scan({bool mesh = true}) => Scan(
        id: 'ar-availability-test',
        createdAt: DateTime(2026, 1, 1),
        quality: CaptureQuality.unknown,
        mesh: mesh
            ? MeshData(
                positions:
                    Float32List.fromList([0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1]),
                indices: Uint32List.fromList([0, 1, 2, 0, 1, 3]),
              )
            : MeshData(positions: Float32List(0), indices: Uint32List(0)),
      );

  void mockArPlugin({required bool worldTrackingSupported}) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(arChannel, (call) async {
      if (call.method == 'isSupported') return worldTrackingSupported;
      return null;
    });
  }

  void mockCapturePlugin({
    required bool supported,
    bool canInstall = false,
  }) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(captureChannel, (call) async {
      if (call.method == 'querySupport') {
        return {
          'supported': supported,
          'quality': supported ? 'lidar' : 'unknown',
          if (canInstall) 'canInstall': true,
        };
      }
      return null;
    });
  }

  test('a scan without a mesh is noMesh — checked before any platform probe',
      () async {
    final availability = await service.checkAvailability(scan(mesh: false));
    expect(availability, ArAvailability.noMesh);
  });

  group('iOS — AR Quick Look', () {
    test('ARKit world tracking available → supported', () async {
      mockArPlugin(worldTrackingSupported: true);
      expect(
        await service.checkAvailability(scan()),
        ArAvailability.supported,
      );
    });

    test('ARKit unavailable on this device → deviceUnsupported', () async {
      mockArPlugin(worldTrackingSupported: false);
      expect(
        await service.checkAvailability(scan()),
        ArAvailability.deviceUnsupported,
      );
    });

    test('no AR plugin in this build → platformUnsupported', () async {
      // No mock registered → MissingPluginException from the channel.
      expect(
        await service.checkAvailability(scan()),
        ArAvailability.platformUnsupported,
      );
    });
  });

  group('Android — ARCore via the capture plugin', () {
    setUp(() {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
    });

    test('ARCore installed and supported → supported', () async {
      mockCapturePlugin(supported: true);
      expect(
        await service.checkAvailability(scan()),
        ArAvailability.supported,
      );
    });

    test('ARCore missing but installable → arCoreMissing', () async {
      mockCapturePlugin(supported: false, canInstall: true);
      final availability = await service.checkAvailability(scan());
      expect(availability, ArAvailability.arCoreMissing);
      // The reason must name the fix: Google Play Services for AR.
      expect(availability.reason, contains('Google Play Services for AR'));
    });

    test('ARCore-incapable hardware → deviceUnsupported', () async {
      mockCapturePlugin(supported: false, canInstall: false);
      expect(
        await service.checkAvailability(scan()),
        ArAvailability.deviceUnsupported,
      );
    });
  });

  group('everything else', () {
    test('desktop build → platformUnsupported', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      expect(
        await service.checkAvailability(scan()),
        ArAvailability.platformUnsupported,
      );
    });
  });

  test('every unavailable outcome has a non-empty quoted-verbatim shortReason',
      () async {
    for (final a in ArAvailability.values) {
      if (a == ArAvailability.supported) continue;
      expect(a.shortReason, isNotEmpty, reason: '$a must carry a reason');
      expect(a.reason, isNotEmpty);
    }
  });
}
