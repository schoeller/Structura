import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/capture/capture_channel.dart';
import 'package:structura/storage/scan_store.dart';

/// The `setShowCamera` contract of [CaptureChannel] (the live camera image in
/// the capture view, hidden by default): the method name and the boolean
/// `enabled` argument on the `structura/capture` channel, a no-op in simulate
/// mode, and [MissingPluginException] / [PlatformException] swallowed — a
/// cosmetic image toggle must never throw into the UI, and an iOS build
/// without the method must be unaffected.
///
/// Plus the persisted preference beside the geotag / surface-preview keys in
/// the ScanStore settings file: default FALSE, round-trips both ways, and
/// never disturbs the keys it shares the file with.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('structura/capture');
  final calls = <MethodCall>[];

  setUp(() {
    CaptureChannel.instance.simulate = false;
    calls.clear();
  });

  tearDown(() {
    CaptureChannel.instance.simulate = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test('sends setShowCamera with the boolean enabled argument', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });

    await CaptureChannel.instance.setShowCamera(true);

    expect(calls, hasLength(1));
    expect(calls.single.method, 'setShowCamera');
    expect(calls.single.arguments, <Object?, Object?>{'enabled': true});

    await CaptureChannel.instance.setShowCamera(false);
    expect(calls, hasLength(2));
    expect(calls.last.arguments, <Object?, Object?>{'enabled': false});
  });

  test('simulate mode is a no-op: the channel is never invoked', () async {
    CaptureChannel.instance.simulate = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });

    await CaptureChannel.instance.setShowCamera(true);

    expect(
      calls,
      isEmpty,
      reason: 'there is no native view to draw on in simulate mode',
    );
  });

  test('MissingPluginException (iOS / old builds) is swallowed', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      throw MissingPluginException('setShowCamera not implemented');
    });

    await CaptureChannel.instance.setShowCamera(true);

    expect(calls, hasLength(1)); // the send went out…
    // …and nothing rethrown: the statement above completing IS the assertion.
  });

  test('PlatformException is swallowed', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      throw PlatformException(
        code: 'invalid-argument',
        message: 'setShowCamera needs a boolean enabled.',
      );
    });

    await CaptureChannel.instance.setShowCamera(false);

    expect(calls, hasLength(1));
  });

  test('the persisted preference round-trips beside the shared keys',
      () async {
    final tmp = Directory.systemTemp.createTempSync('structura-camera-test');
    ScanStore.setOverrideRoot(tmp);
    addTearDown(() async {
      ScanStore.setOverrideRoot(null);
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    // Default FALSE: the camera image is hidden unless the user switched it
    // on, so a missing/corrupt settings file never turns it on by itself.
    expect(await ScanStore.cameraImageEnabled(), isFalse);

    await ScanStore.setCameraImageEnabled(true);
    expect(await ScanStore.cameraImageEnabled(), isTrue);
    await ScanStore.setCameraImageEnabled(false);
    expect(await ScanStore.cameraImageEnabled(), isFalse);

    // The geotag and surface-preview flags share the settings file and must
    // survive untouched.
    await ScanStore.setGeotagEnabled(true);
    await ScanStore.setLiveSurfacePreviewEnabled(false);
    await ScanStore.setCameraImageEnabled(true);
    expect(await ScanStore.geotagEnabled(), isTrue);
    expect(await ScanStore.liveSurfacePreviewEnabled(), isFalse);
    expect(await ScanStore.cameraImageEnabled(), isTrue);
  });
}
