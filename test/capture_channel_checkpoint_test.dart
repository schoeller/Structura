import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/capture/capture_channel.dart';
import 'package:structura/capture/synthetic_scan.dart';

/// `checkpoint` exists only on Android. On a platform without it (iOS) the
/// channel must fall back to `finish`, so tapping Finish can never lose a
/// scan with an unhandled MissingPluginException.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('structura/capture');
  final calls = <String>[];

  setUp(() {
    calls.clear();
    CaptureChannel.instance.simulate = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      // What an unimplemented method looks like to Dart on a real device.
      if (call.method == 'checkpoint') throw MissingPluginException();
      if (call.method == 'finish') {
        final raw = SyntheticScan.room();
        return <Object?, Object?>{
          'id': 'fallback-scan',
          'quality': raw.quality.name,
          'mesh': MeshCodec.encodeMesh(raw.mesh),
        };
      }
      return null;
    });
  });

  tearDown(() {
    CaptureChannel.instance.simulate = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test('checkpoint falls back to finish when the platform lacks it',
      () async {
    final result = await CaptureChannel.instance.checkpoint();
    expect(calls, ['checkpoint', 'finish']);
    expect(result.scan.id, 'fallback-scan');
  });

  test('finish itself still surfaces a missing implementation', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      throw MissingPluginException();
    });
    await expectLater(
      CaptureChannel.instance.finish(),
      throwsA(isA<MissingPluginException>()),
    );
    expect(calls, ['finish']);
  });
}
