import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/capture/capture_channel.dart';
import 'package:structura/capture/capture_preset.dart';
import 'package:structura/storage/scan_store.dart';
import 'package:structura/ui/capture_screen.dart';

/// Widget tests for the stalled-scan guidance ([kStalledScanGuidance]): when
/// the captured amount ([CaptureEvent.vertexCount] growth) stays flat for
/// [kStallGuidanceAfterNoGrowth] while recording with normal tracking — and
/// the stabilising window is closed — the HUD names the stall, below the
/// more important sentences (tracking lost, coverage gaps), and the line
/// clears by itself once growth resumes.
///
/// Same test discipline as capture_live_aim_test.dart's stabilising-window
/// tests: mocked method + event channels, fake-clock pumps for the timers,
/// and real event-loop windows (runAsync) so the events land regardless of
/// fake time. Plain capture (live fitting off): the candidate chain is
/// coverage gap → stall sentence → the per-state fallback line.
void main() {
  const permissionChannel =
      MethodChannel('flutter.baseflow.com/permissions/methods');
  const platformViewsChannel = MethodChannel('flutter/platform_views');
  late Directory tmp;

  setUp(() {
    CaptureChannel.instance.simulate = false;
    ScanStore.setOverrideRoot(
      tmp = Directory.systemTemp.createTempSync('structura-stall-test'),
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(platformViewsChannel, (call) async {
      return call.method == 'create' ? 1 : null;
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(permissionChannel, (call) async {
      if (call.method != 'requestPermissions') return null;
      final requested = call.arguments! as List<Object?>;
      return <Object?, Object?>{for (final value in requested) value: 1};
    });
  });

  tearDown(() async {
    ScanStore.setOverrideRoot(null);
    if (await tmp.exists()) await tmp.delete(recursive: true);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(platformViewsChannel, null);
    CaptureChannel.instance.simulate = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(permissionChannel, null);
  });

  test('the stall threshold is the named constant value', () {
    expect(kStallGuidanceAfterNoGrowth, const Duration(seconds: 12));
  });

  /// Deliver one mocked event robustly: real event-loop windows alternating
  /// with pumps, so the event lands whether or not fake time has moved (see
  /// capture_live_aim_test.dart, where this helper is taken from).
  Future<void> deliver(
    WidgetTester tester,
    MockStreamHandlerEventSink sink,
    Map<Object?, Object?> event,
  ) async {
    sink.success(event);
    for (var attempt = 0; attempt < 16; attempt++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
  }

  /// Mocks the capture plugin and hands the event sink over.
  void mockCaptureChannel(
    void Function(MockStreamHandlerEventSink sink) onSink,
  ) {
    const captureMethod = MethodChannel('structura/capture');
    const eventsChannel = EventChannel('structura/capture/events');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(captureMethod, (call) async => null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockStreamHandler(
      eventsChannel,
      MockStreamHandler.inline(
        onListen: (arguments, events) {
          onSink(events);
        },
      ),
    );
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(captureMethod, null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockStreamHandler(eventsChannel, null);
    });
  }

  /// Opens the capture screen with a plain Room preset and drives it to
  /// `recording`. Never pumpAndSettle; no fake time passes here (the
  /// stabilising window is still open when this returns).
  Future<MockStreamHandlerEventSink> pumpCapture(WidgetTester tester) async {
    final sinkCompleter = <MockStreamHandlerEventSink>[];
    mockCaptureChannel((events) => sinkCompleter.add(events));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: FilledButton(
                onPressed: () => Navigator.of(context).push(
                  PageRouteBuilder<dynamic>(
                    pageBuilder: (_, __, ___) => const CaptureScreen(
                      preset: CapturePreset(mode: CaptureMode.room),
                    ),
                    transitionDuration: Duration.zero,
                    reverseTransitionDuration: Duration.zero,
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pump(); // route + initState; permission request in flight
    await tester.pump(); // permission granted → geotag setting check
    for (var attempt = 0;
        attempt < 8 && find.text('Recording').evaluate().isEmpty;
        attempt++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
    await tester.pump();
    return sinkCompleter.first;
  }

  /// A progress event: [vertexCount] vertices captured (repeating the same
  /// value = no growth), optional typed state and coverage keys.
  Map<Object?, Object?> progressEvent({
    required int vertexCount,
    String? state,
    List<double>? sectorCoverage,
  }) =>
      <Object?, Object?>{
        'vertexCount': vertexCount,
        'integrated': 12,
        if (state != null) 'state': state,
        if (sectorCoverage != null) 'sectorCoverage': sectorCoverage,
      };

  /// Capture some surface, then hold past the stabilising window so the
  /// stall watch is eligible for the events that follow.
  Future<MockStreamHandlerEventSink> pumpGrowingScan(
    WidgetTester tester, {
    int vertexCount = 900,
  }) async {
    final sink = await pumpCapture(tester);
    await deliver(tester, sink, progressEvent(vertexCount: vertexCount));
    await tester.pump(kStabilisationDuration); // tracking held → window closed
    expect(find.text(kStabilisingGuidance), findsNothing);
    return sink;
  }

  testWidgets(
      'appears only after kStallGuidanceAfterNoGrowth without growth: the '
      'sentence reaches the HUD through the stabiliser (second identical '
      'candidate)', (tester) async {
    final sink = await pumpGrowingScan(tester);

    // First flat event arms the one-shot threshold timer.
    await deliver(tester, sink, progressEvent(vertexCount: 900));
    expect(find.text(kStalledScanGuidance), findsNothing);

    // One second short of the threshold: nothing yet.
    await tester.pump(kStallGuidanceAfterNoGrowth - const Duration(seconds: 1));
    await deliver(tester, sink, progressEvent(vertexCount: 900));
    expect(find.text(kStalledScanGuidance), findsNothing);

    // Crossing the threshold fires it; the NEXT flat event is the second
    // identical candidate the stabiliser needs to switch the displayed line.
    await tester.pump(const Duration(seconds: 2));
    await deliver(tester, sink, progressEvent(vertexCount: 900));
    expect(find.text(kStalledScanGuidance), findsOneWidget);
    expect(
      find.text('Move slowly sideways to cover every surface'),
      findsNothing,
    );

    await tester.pumpWidget(const SizedBox.shrink()); // dispose
    await tester.pump(const Duration(milliseconds: 200));
  });

  testWidgets(
      'does not appear while the surface keeps growing, however long the '
      'session runs', (tester) async {
    final sink = await pumpGrowingScan(tester);

    // Twice the threshold of continuous growth, one event every 2 s.
    for (var i = 0; i < 12; i++) {
      await deliver(tester, sink, progressEvent(vertexCount: 900 + 10 * i));
      await tester.pump(const Duration(seconds: 2));
    }
    expect(find.text(kStalledScanGuidance), findsNothing);
    expect(
      find.text('Move slowly sideways to cover every surface'),
      findsOneWidget,
    );

    await tester.pumpWidget(const SizedBox.shrink()); // dispose
    await tester.pump(const Duration(milliseconds: 200));
  });

  testWidgets('not while tracking is lost — its own message stays up',
      (tester) async {
    final sink = await pumpGrowingScan(tester);

    // Flat count, but tracking is gone: the watch must not even arm.
    await deliver(
      tester,
      sink,
      progressEvent(vertexCount: 900, state: 'trackingLost'),
    );
    await tester.pump(kStallGuidanceAfterNoGrowth + const Duration(seconds: 1));
    await deliver(
      tester,
      sink,
      progressEvent(vertexCount: 900, state: 'trackingLost'),
    );
    expect(find.text(kStalledScanGuidance), findsNothing);
    expect(find.text('Move slowly sideways to keep tracking'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink()); // dispose
    await tester.pump(const Duration(milliseconds: 200));
  });

  testWidgets('disappears by itself when growth resumes (through the '
      'stabiliser, like every sentence)', (tester) async {
    final sink = await pumpGrowingScan(tester);

    // Reach the shown state (see the threshold test above).
    await deliver(tester, sink, progressEvent(vertexCount: 900));
    await tester.pump(kStallGuidanceAfterNoGrowth + const Duration(seconds: 1));
    await deliver(tester, sink, progressEvent(vertexCount: 900));
    expect(find.text(kStalledScanGuidance), findsOneWidget);

    // Growth resumes: the watch stops and the candidate turns null — the
    // stabiliser clears the line on the SECOND consecutive null candidate.
    await deliver(tester, sink, progressEvent(vertexCount: 1200));
    expect(find.text(kStalledScanGuidance), findsOneWidget);
    await deliver(tester, sink, progressEvent(vertexCount: 1300));
    expect(find.text(kStalledScanGuidance), findsNothing);
    expect(
      find.text('Move slowly sideways to cover every surface'),
      findsOneWidget,
    );

    await tester.pumpWidget(const SizedBox.shrink()); // dispose
    await tester.pump(const Duration(milliseconds: 200));
  });

  testWidgets(
      'a higher-priority sentence wins at the same time: a coverage gap '
      'outranks an active stall', (tester) async {
    final sink = await pumpGrowingScan(tester);

    // Reach the shown stall state (see the threshold test above).
    await deliver(tester, sink, progressEvent(vertexCount: 900));
    await tester.pump(kStallGuidanceAfterNoGrowth + const Duration(seconds: 1));
    await deliver(tester, sink, progressEvent(vertexCount: 900));
    expect(find.text(kStalledScanGuidance), findsOneWidget);

    // The count stays flat (stall still active underneath), but coverage
    // now names a gap: the gap sentence takes the line instead.
    final gap = progressEvent(
      vertexCount: 900,
      sectorCoverage: const [1, 0.05, 1, 1, 1, 1, 1, 1],
    );
    await deliver(tester, sink, gap);
    expect(find.text(kStalledScanGuidance), findsOneWidget); // 1st candidate
    await deliver(tester, sink, gap);
    expect(find.text(kStalledScanGuidance), findsNothing); // switched
    expect(
      find.text('Unscanned wall to your right — move slowly along it.'),
      findsOneWidget,
    );

    await tester.pumpWidget(const SizedBox.shrink()); // dispose
    await tester.pump(const Duration(milliseconds: 200));
  });

  testWidgets(
      'flat events inside the stabilising window do not arm the watch: the '
      'no-growth clock starts when the window closes', (tester) async {
    final sink = await pumpCapture(tester);

    // Capture, then go flat while the window is still open.
    await deliver(tester, sink, progressEvent(vertexCount: 900));
    await deliver(tester, sink, progressEvent(vertexCount: 900));

    // Way past window + threshold: nothing armed during the window, so the
    // line must not show.
    await tester.pump(
      kStabilisationDuration + kStallGuidanceAfterNoGrowth + const Duration(seconds: 1),
    );
    await deliver(tester, sink, progressEvent(vertexCount: 900));
    expect(find.text(kStalledScanGuidance), findsNothing);

    // Only now (window closed, first eligible flat event) does the watch
    // arm — the full threshold elapses from here.
    await tester.pump(kStallGuidanceAfterNoGrowth + const Duration(seconds: 1));
    await deliver(tester, sink, progressEvent(vertexCount: 900));
    expect(find.text(kStalledScanGuidance), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink()); // dispose
    await tester.pump(const Duration(milliseconds: 200));
  });
}
