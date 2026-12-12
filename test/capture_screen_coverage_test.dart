import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/capture/capture_channel.dart';
import 'package:structura/capture/capture_preset.dart';
import 'package:structura/storage/scan_store.dart';
import 'package:structura/ui/capture_screen.dart';
import 'package:structura/ui/coverage_bars.dart';

/// Widget tests for the Details-panel Coverage row, driven through the REAL
/// channel with a mocked event sink (capture_screen_preview_test.dart's
/// harness, simulate OFF): before any coverage event the row is a calm
/// placeholder; a coverage event — parsed by the existing
/// `CaptureEvent.fromMap` path — fills it with bars. Never pumpAndSettle:
/// the elapsed ticker schedules frames forever.
void main() {
  const permissionChannel =
      MethodChannel('flutter.baseflow.com/permissions/methods');
  const platformViewsChannel = MethodChannel('flutter/platform_views');
  const captureMethod = MethodChannel('structura/capture');
  const eventsChannel = EventChannel('structura/capture/events');
  late Directory tmp;

  setUp(() {
    ScanStore.setOverrideRoot(
      tmp = Directory.systemTemp.createTempSync('structura-coverage-test'),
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
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(permissionChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(captureMethod, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockStreamHandler(eventsChannel, null);
  });

  /// Mocks the real capture plugin (simulate OFF): every method call is
  /// recorded in [calls]; the event channel hands its sink to the test.
  void mockCapture(
    List<MethodCall> calls,
    void Function(MockStreamHandlerEventSink sink) onSink,
  ) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(captureMethod, (call) async {
      calls.add(call);
      if (call.method == 'resume') return false;
      return null;
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockStreamHandler(
      eventsChannel,
      MockStreamHandler.inline(
        onListen: (arguments, events) {
          onSink(events);
        },
      ),
    );
  }

  /// Opens the capture screen with a Room preset and drives it to
  /// `recording` (real permission mock, real settings.json on disk). Never
  /// pumpAndSettle: timers run forever.
  Future<void> pumpToRecording(WidgetTester tester, {double textScale = 1}) async {
    await tester.pumpWidget(
      MaterialApp(
        // Worst-case layout for the overflow test: 1.6× text scale.
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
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
    await tester.pump(); // permission granted → settings read in flight
    // That check reads settings.json from real disk before capture starts.
    // Real I/O replies are event-loop events: alternate runAsync windows and
    // pumps until the Recording chip is up (same discipline as
    // capture_screen_preview_test.dart).
    for (var attempt = 0;
        attempt < 40 && find.text('Recording').evaluate().isEmpty;
        attempt++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
    await tester.pump();
  }

  /// A deliberately rich progress event: everything the Details panel can
  /// show at once, plus the coverage keys — the panel's tallest live state.
  Map<Object?, Object?> richEvent() => <Object?, Object?>{
        'vertexCount': 4800,
        'frameCount': 120,
        'status': 'SLAM_IN_TRACKING',
        'acquired': 120,
        'integrated': 117,
        'droppedQueueFull': 2,
        'failedFrames': 1,
        'frameMsAvg': 21.5,
        'depthIntervalMs': 33,
        'appliedConfig': 'room · 30 mm voxels · 12 m',
        'integrationMode': 'VOXEL_CENTER',
        'sectorCoverage': <double>[0.9, 0.4, 0.2, 0.1, 0.3, 0.6, 0.8, 0.5],
        'floorCoverage': 0.45,
        'ceilingCoverage': 0.15,
        'cameraYawDeg': 37.0,
      };

  testWidgets(
      'the Coverage row: placeholder until a coverage event, bars after',
      (tester) async {
    final calls = <MethodCall>[];
    MockStreamHandlerEventSink? sink;
    mockCapture(calls, (events) => sink = events);

    await pumpToRecording(tester);

    await tester.tap(find.byTooltip('Show details'));
    await tester.pump();
    // No coverage event yet: the calm placeholder, no zero bars.
    expect(find.text('Coverage'), findsOneWidget);
    expect(find.text('waiting for coverage data'), findsOneWidget);
    expect(find.byKey(const ValueKey('coverage_sector_0')), findsNothing);
    expect(find.byKey(const ValueKey('coverage_floor')), findsNothing);
    expect(find.text('Floor'), findsNothing);

    // A coverage event rides the existing parse path into the row.
    sink!.success(richEvent());
    await tester.pump();

    expect(find.text('waiting for coverage data'), findsNothing);
    expect(find.text('Floor'), findsOneWidget);
    expect(find.text('Ceiling'), findsOneWidget);
    expect(find.text('ahead'), findsOneWidget);
    expect(find.text('right'), findsOneWidget);
    expect(find.text('behind'), findsOneWidget);
    expect(find.text('left'), findsOneWidget);
    for (var i = 0; i < 8; i++) {
      expect(find.byKey(ValueKey('coverage_sector_$i')), findsOneWidget);
    }
    // The scores are relative to the best sector — no percentages anywhere
    // (rich text too: the panel's detail lines are Text.rich).
    expect(find.textContaining('%', findRichText: true), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink()); // dispose the screen
    await tester.pump(const Duration(milliseconds: 200)); // flush stream tick
  });

  testWidgets(
      'the coverage row at 360 dp wide with 1.6× text scale, details open '
      'with live coverage', (tester) async {
    // Width is the constraint under test (360 dp, 1.6× text scale). The
    // height is generous on purpose: at this scale the panel's PRE-EXISTING
    // rows (the two switches alone are ~820 px here) already exceed a phone
    // viewport and overflow the unscrolled panel column with or without the
    // coverage row — a condition this feature neither causes nor may fix
    // (the switches and live-fit rows must not be touched). On a surface
    // where that content fits, the row must add zero overflow.
    await tester.binding.setSurfaceSize(const Size(360, 1500));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final calls = <MethodCall>[];
    MockStreamHandlerEventSink? sink;
    mockCapture(calls, (events) => sink = events);

    await pumpToRecording(tester, textScale: 1.6);

    // The coverage event lands BEFORE the panel opens: the row is born full.
    sink!.success(richEvent());
    await tester.pump();
    expect(tester.takeException(), isNull);

    await tester.tap(find.byTooltip('Show details'));
    await tester.pump();
    expect(find.text('Floor'), findsOneWidget);
    expect(find.text('Ceiling'), findsOneWidget);
    for (var i = 0; i < 8; i++) {
      expect(
        find.byKey(ValueKey<String>('coverage_sector_$i')),
        findsOneWidget,
      );
    }
    // The row's own width stays inside the 360 dp screen — no horizontal
    // overflow at the worst-case text scale.
    final row = tester.getRect(find.byType(CoverageBars));
    expect(row.left, greaterThanOrEqualTo(0));
    expect(row.right, lessThanOrEqualTo(360));

    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink()); // dispose the screen
    await tester.pump(const Duration(milliseconds: 200)); // flush stream tick
  });
}
