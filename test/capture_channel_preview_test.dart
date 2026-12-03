import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/capture/capture_channel.dart';
import 'package:structura/storage/scan_store.dart';

/// The `setLiveSurfacePreview` contract of [CaptureChannel] (the whole-camera-
/// view surface preview): the method name and the boolean `enabled` argument
/// on the `structura/capture` channel, a no-op in simulate mode, and
/// [MissingPluginException] / [PlatformException] swallowed — a cosmetic
/// preview toggle must never throw into the UI.
///
/// Plus the persisted preference beside the geotag flag in the ScanStore
/// settings file: default TRUE, round-trips both ways, and never disturbs
/// the geotag key it shares the file with.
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

  test('sends setLiveSurfacePreview with the boolean enabled argument',
      () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });

    await CaptureChannel.instance.setLiveSurfacePreview(false);

    expect(calls, hasLength(1));
    expect(calls.single.method, 'setLiveSurfacePreview');
    expect(calls.single.arguments, <Object?, Object?>{'enabled': false});

    await CaptureChannel.instance.setLiveSurfacePreview(true);
    expect(calls, hasLength(2));
    expect(calls.last.arguments, <Object?, Object?>{'enabled': true});
  });

  test('simulate mode is a no-op: the channel is never invoked', () async {
    CaptureChannel.instance.simulate = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });

    await CaptureChannel.instance.setLiveSurfacePreview(false);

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
      throw MissingPluginException('setLiveSurfacePreview not implemented');
    });

    await CaptureChannel.instance.setLiveSurfacePreview(true);

    expect(calls, hasLength(1)); // the send went out…
    // …and nothing rethrown: the statement above completing IS the assertion.
  });

  test('PlatformException is swallowed', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      throw PlatformException(
        code: 'invalid-argument',
        message: 'setLiveSurfacePreview needs a boolean enabled.',
      );
    });

    await CaptureChannel.instance.setLiveSurfacePreview(false);

    expect(calls, hasLength(1));
  });

  test('the persisted preference round-trips beside the geotag flag',
      () async {
    final tmp = Directory.systemTemp.createTempSync('structura-preview-test');
    ScanStore.setOverrideRoot(tmp);
    addTearDown(() async {
      ScanStore.setOverrideRoot(null);
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    // Default TRUE: the feature is on unless the user switched it off.
    expect(await ScanStore.liveSurfacePreviewEnabled(), isTrue);

    await ScanStore.setLiveSurfacePreviewEnabled(false);
    expect(await ScanStore.liveSurfacePreviewEnabled(), isFalse);

    // The geotag flag shares the settings file and must survive untouched.
    await ScanStore.setGeotagEnabled(true);
    await ScanStore.setLiveSurfacePreviewEnabled(true);
    expect(await ScanStore.geotagEnabled(), isTrue);
    expect(await ScanStore.liveSurfacePreviewEnabled(), isTrue);
  });
}
