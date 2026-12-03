import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/capture/capture_channel.dart';
import 'package:structura/vectorize/live_overlay.dart';

/// The `setLiveOverlay` failure contract of [CaptureChannel] (Phase 3): the
/// overlay is cosmetic, so the channel method must NEVER throw into the UI —
/// simulate mode is a no-op, [MissingPluginException] (iOS / an older Android
/// build without the overlay method) is silently swallowed, and a
/// [PlatformException] (e.g. `invalid-overlay`) is logged EXACTLY ONCE per
/// process (a broken native overlay must not spam the console at ~1 Hz), then
/// swallowed too.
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

  /// Swallow debugPrint for [body] and return everything it printed — the
  /// log-once assertion reads this instead of touching the console.
  Future<List<String?>> captureDebugPrint(Future<void> Function() body) async {
    final logs = <String?>[];
    final original = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      logs.add(message);
    };
    try {
      await body();
    } finally {
      debugPrint = original;
    }
    return logs;
  }

  test('simulate mode is a no-op: the channel is never invoked', () async {
    CaptureChannel.instance.simulate = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });

    await CaptureChannel.instance.setLiveOverlay(LiveOverlayPayload.empty());

    expect(
      calls,
      isEmpty,
      reason: 'there is no native view to draw on in simulate mode',
    );
  });

  test('MissingPluginException (iOS / old builds) is swallowed silently',
      () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      throw MissingPluginException('setLiveOverlay not implemented');
    });

    final logs = await captureDebugPrint(
      () => CaptureChannel.instance
          .setLiveOverlay(LiveOverlayPayload.empty(),),
    );

    expect(calls, hasLength(1)); // the send went out…
    expect(logs, isEmpty, reason: 'the HUD works without the overlay');
  });

  test('PlatformException is logged exactly ONCE, then swallowed', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      throw PlatformException(
        code: 'invalid-overlay',
        message: 'mismatched payload lengths',
      );
    });

    final logs = await captureDebugPrint(() async {
      // Two failing sends (~1 Hz in production): exactly ONE console line.
      await CaptureChannel.instance.setLiveOverlay(LiveOverlayPayload.empty());
      await CaptureChannel.instance.setLiveOverlay(LiveOverlayPayload.empty());
    });

    expect(calls, hasLength(2)); // every send was attempted
    final overlayLogs =
        logs.where((l) => l?.contains('setLiveOverlay') ?? false).toList();
    expect(overlayLogs, hasLength(1), reason: 'one fault, one log line');
    expect(overlayLogs.single, contains('logged once'));
    expect(overlayLogs.single, contains('invalid-overlay'));
  });
}
