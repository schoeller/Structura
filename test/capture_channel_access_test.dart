import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:permission_handler/permission_handler.dart'
    show Permission, PermissionStatus;
import 'package:structura/capture/capture_channel.dart';

/// The camera / location access requests of [CaptureChannel], per platform.
///
/// iOS asks through the app's own native code: `requestAccess` with
/// `{"kind": "camera" | "location"}` on the capture channel, answered with
/// `{"status": "granted" | "denied"}`. Anything else on that path — no native
/// method, a failing one, an answer that is not the agreed map — falls back
/// to permission_handler, so a scan is never blocked by a bridge problem.
/// Android never consults the native method for permissions and goes to
/// permission_handler exactly as before.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const captureChannel = MethodChannel('structura/capture');
  const permissionChannel =
      MethodChannel('flutter.baseflow.com/permissions/methods');
  final captureCalls = <MethodCall>[];
  final permissionCalls = <MethodCall>[];

  /// What the native `requestAccess` answers; by default: nothing.
  Object? Function(MethodCall call)? nativeRequestAccess;
  Future<Object?> Function(MethodCall call)? permissionHandler;

  setUp(() {
    captureCalls.clear();
    permissionCalls.clear();
    nativeRequestAccess = null;
    permissionHandler = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(captureChannel, (call) async {
      captureCalls.add(call);
      if (call.method == 'requestAccess') {
        return nativeRequestAccess?.call(call);
      }
      return null;
    });
    // permission_handler encodes each requested permission's int value and
    // decodes {permissionValue: statusValue} from the reply.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(permissionChannel, (call) async {
      permissionCalls.add(call);
      return permissionHandler?.call(call);
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(captureChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(permissionChannel, null);
  });

  /// Runs [body] with the debug target platform pinned to [platform] and
  /// hands back its result. The override is ALWAYS cleared before returning:
  /// a `flutter test` binding fails a test that leaves a foundation debug
  /// variable changed.
  Future<T> on<T>(TargetPlatform? platform, Future<T> Function() body) async {
    debugDefaultTargetPlatformOverride = platform;
    try {
      return await body();
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  }

  const ios = TargetPlatform.iOS;
  const android = TargetPlatform.android;

  Future<bool> cameraAccessOn(TargetPlatform? platform) => on(
        platform,
        CaptureChannel.instance.requestCameraAccess,
      );

  Future<bool> locationAccessOn(TargetPlatform? platform) => on(
        platform,
        CaptureChannel.instance.requestLocationAccess,
      );

  /// Answers [call] like the plugin's platform side: a request gets
  /// [granted] or denied for every permission it asks for; anything else
  /// ("not yet determined", no rationale) reads 0.
  Future<Object?> requestReply(
    MethodCall call, {
    required bool granted,
  }) async {
    final requested = call.arguments;
    if (requested is! List<Object?>) return 0;
    final status = granted ? PermissionStatus.granted : PermissionStatus.denied;
    return <Object?, Object?>{
      for (final value in requested) value: status.index,
    };
  }

  /// Every permission_handler request is granted (its status "granted").
  void permissionHandlerGrants() {
    permissionHandler = (call) async => requestReply(call, granted: true);
  }

  Iterable<MethodCall> nativeRequests() =>
      captureCalls.where((c) => c.method == 'requestAccess');

  Iterable<MethodCall> pluginRequests() =>
      permissionCalls.where((c) => c.method == 'requestPermissions');

  group('iOS: camera access goes through the native request', () {
    test('"granted" maps to true', () async {
      nativeRequestAccess = (_) async => {'status': 'granted'};

      final granted = await cameraAccessOn(ios);

      expect(granted, isTrue);
    });

    test('"denied" maps to false', () async {
      nativeRequestAccess = (_) async => {'status': 'denied'};

      final granted = await cameraAccessOn(ios);

      expect(granted, isFalse);
    });

    test('requestAccess carries only {kind: camera}', () async {
      nativeRequestAccess = (_) async => {'status': 'denied'};

      await cameraAccessOn(ios);

      expect(nativeRequests(), hasLength(1));
      expect(nativeRequests().single.arguments, {'kind': 'camera'});
    });

    test('the native answer is final: no permission_handler request', () async {
      permissionHandlerGrants();
      nativeRequestAccess = (_) async => {'status': 'denied'};

      final granted = await cameraAccessOn(ios);

      // Granted by the plugin, but the app's own request said no.
      expect(granted, isFalse);
      expect(pluginRequests(), isEmpty);
    });
  });

  group('iOS: location access goes through the native request', () {
    test('"granted" maps to true', () async {
      nativeRequestAccess = (_) async => {'status': 'granted'};

      final granted = await locationAccessOn(ios);

      expect(granted, isTrue);
    });

    test('"denied" maps to false', () async {
      nativeRequestAccess = (_) async => {'status': 'denied'};

      final granted = await locationAccessOn(ios);

      expect(granted, isFalse);
    });

    test('requestAccess carries only {kind: location}', () async {
      nativeRequestAccess = (_) async => {'status': 'granted'};

      await locationAccessOn(ios);

      expect(nativeRequests(), hasLength(1));
      expect(nativeRequests().single.arguments, {'kind': 'location'});
    });

    test('the native answer is final: no permission_handler request', () async {
      permissionHandlerGrants();
      nativeRequestAccess = (_) async => {'status': 'denied'};

      final granted = await locationAccessOn(ios);

      expect(granted, isFalse);
      expect(pluginRequests(), isEmpty);
    });
  });

  group('iOS: openAppSettings', () {
    test('opens Settings through the native method', () async {
      var opened = false;
      nativeRequestAccess = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(captureChannel, (call) async {
        captureCalls.add(call);
        if (call.method == 'openAppSettings') {
          opened = true;
          return true;
        }
        return null;
      });

      await on(ios, CaptureChannel.instance.openAppSettings);

      expect(opened, isTrue);
      expect(permissionCalls, isEmpty);
    });
  });

  group('iOS: a wrong or empty native answer falls back', () {
    // Each stands in for a native reply that is not the agreed map.
    final wrongAnswers = <String, Object? Function()>{
      'no answer at all (missing native method)': () =>
          throw MissingPluginException(),
      'a null reply': () => null,
      'an empty map': () => <Object?, Object?>{},
      'a map without a status': () => <Object?, Object?>{'result': 'ok'},
      'an unknown status': () => <Object?, Object?>{'status': 'limited'},
      'a status of the wrong type': () => <Object?, Object?>{'status': 1},
      'a bare boolean': () => true,
    };

    for (final entry in wrongAnswers.entries) {
      final description = entry.key;
      final answer = entry.value;

      test('camera, $description: the plugin grants', () async {
        permissionHandlerGrants();
        nativeRequestAccess = (_) async => answer();

        final granted = await cameraAccessOn(ios);

        expect(granted, isTrue);
        expect(nativeRequests(), hasLength(1));
        // The plugin was asked for exactly the camera permission.
        expect(pluginRequests().single.arguments, [Permission.camera.value]);
      });

      test('location, $description: the plugin grants', () async {
        permissionHandlerGrants();
        nativeRequestAccess = (_) async => answer();

        final granted = await locationAccessOn(ios);

        expect(granted, isTrue);
        expect(nativeRequests(), hasLength(1));
      });
    }

    test('a native failure (PlatformException) falls back too', () async {
      permissionHandlerGrants();
      nativeRequestAccess = (_) async => throw PlatformException(
            code: 'camera-unavailable',
            message: 'no camera on this device',
          );

      final granted = await cameraAccessOn(ios);

      expect(granted, isTrue);
      expect(pluginRequests(), hasLength(1));
    });

    test('the fallback respects a real plugin refusal', () async {
      // The native method is missing and the plugin says no.
      permissionHandler = (call) async => requestReply(call, granted: false);

      final granted = await locationAccessOn(ios);

      expect(granted, isFalse);
    });

    test('with nothing answering at all it says false, never throws', () async {
      // No native method and no plugin: an automated test's default.
      final granted = await cameraAccessOn(ios);

      expect(granted, isFalse);
    });
  });

  group('Android: permission_handler exactly as before', () {
    test('the capture channel is never asked for camera access', () async {
      permissionHandlerGrants();

      final granted = await cameraAccessOn(android);

      expect(granted, isTrue);
      expect(captureCalls, isEmpty);
      expect(pluginRequests().single.arguments, [Permission.camera.value]);
    });

    test('the capture channel is never asked for location access', () async {
      permissionHandlerGrants();

      final granted = await locationAccessOn(android);

      expect(granted, isTrue);
      expect(captureCalls, isEmpty);
      expect(
        pluginRequests().single.arguments,
        [Permission.locationWhenInUse.value],
      );
    });

    test('a plugin refusal is false', () async {
      permissionHandler = (call) async => requestReply(call, granted: false);

      final granted = await cameraAccessOn(android);

      expect(granted, isFalse);
    });

    test('openAppSettings goes through the plugin', () async {
      var opened = false;
      permissionHandler = (call) async {
        if (call.method == 'openAppSettings') {
          opened = true;
          return true;
        }
        return null;
      };

      await on(android, CaptureChannel.instance.openAppSettings);

      expect(opened, isTrue);
      expect(captureCalls, isEmpty);
    });
  });

  group('the Settings path named in the refusal messages', () {
    const iosCameraPath = 'Settings → Privacy → Camera → Structura';
    const iosLocationPath =
        'Settings → Privacy → Location Services → Structura';
    const androidPath = 'Settings → Apps → Structura → Permissions';

    test('iOS names the Privacy pages', () async {
      await on(ios, () async {
        expect(cameraSettingsPath(), iosCameraPath);
        expect(locationSettingsPath(), iosLocationPath);
      });
    });

    test('Android names the app\'s Permissions page', () async {
      await on(android, () async {
        expect(cameraSettingsPath(), androidPath);
        expect(locationSettingsPath(), androidPath);
      });
    });

    test('every message is built from that one path', () async {
      await on(ios, () async {
        expect(
          cameraAccessRequiredMessage(),
          'Camera access is required to scan. Allow access in '
          '$iosCameraPath, then try again.',
        );
        expect(
          locationAccessDeniedMessage(),
          'Location access was not allowed — geotagging stays off. '
          'Allow it in $iosLocationPath.',
        );
      });
      await on(android, () async {
        expect(
          locationAccessDeniedMessage(),
          'Location access was not allowed — geotagging stays off. '
          'Allow it in $androidPath.',
        );
      });
    });
  });
}
