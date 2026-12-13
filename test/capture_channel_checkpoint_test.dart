import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/capture/capture_channel.dart';
import 'package:structura/capture/synthetic_scan.dart';

/// Where `checkpoint` is unavailable — including the deliberate iOS answer
/// while a recorder is open — the channel must fall back to `finish`, so Finish
/// cannot lose a scan with an unhandled MissingPluginException.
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
    expect(result.sessionClosed, isTrue);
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

  test('resume always sends `unpause`: false for the probe, true for Resume',
      () async {
    final List<Map<Object?, Object?>> resumeArgs = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (call.method == 'resume') {
        resumeArgs.add(call.arguments! as Map<Object?, Object?>);
        // The native side echoes the probe's answer.
        return resumeArgs.last['unpause'] == false;
      }
      return null;
    });

    // The default is the pure probe — no unpause request.
    expect(await CaptureChannel.instance.resume(), isTrue);
    // The explicit user Resume asks native to un-pause.
    expect(await CaptureChannel.instance.resume(unpause: true), isFalse);

    expect(calls, ['resume', 'resume']);
    expect(resumeArgs, hasLength(2));
    expect(resumeArgs[0], {'unpause': false});
    expect(resumeArgs[1], {'unpause': true});
  });

  test('resume stays a false probe in simulate mode and sends nothing',
      () async {
    CaptureChannel.instance.simulate = true;
    expect(await CaptureChannel.instance.resume(unpause: true), isFalse);
    expect(calls, isEmpty);
  });
}
