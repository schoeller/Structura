import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/capture/capture_channel.dart';
import 'package:structura/capture/capture_preset.dart';
import 'package:structura/storage/scan_store.dart';
import 'package:structura/ui/capture_screen.dart';

/// Widget tests for the scan-area-full state (the fused voxel grid at its
/// hard cap): the visible marker pill under the status chip AND the
/// "Scan is full" guidance line — both driven ONLY by the native progress
/// event's `voxelCapReached`/`voxelFill`, so builds that never send the cap
/// state (iOS, older Android) never show either.
///
/// Same test discipline as capture_stall_guidance_test.dart: mocked method +
/// event channels, real event-loop windows (runAsync) so the events land.
void main() {
  const permissionChannel =
      MethodChannel('flutter.baseflow.com/permissions/methods');
  const platformViewsChannel = MethodChannel('flutter/platform_views');
  late Directory tmp;

  setUp(() {
    CaptureChannel.instance.simulate = false;
    ScanStore.setOverrideRoot(
      tmp = Directory.systemTemp.createTempSync('structura-cap-test'),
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

  /// Deliver one mocked event robustly: real event-loop windows alternating
  /// with pumps, so the event lands whether or not fake time has moved.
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
  /// `recording`. Never pumpAndSettle.
  Future<MockStreamHandlerEventSink> pumpCapture(WidgetTester tester) async {
    final sinks = <MockStreamHandlerEventSink>[];
    mockCaptureChannel((events) => sinks.add(events));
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
    return sinks.first;
  }

  /// A progress event in the recording state, with grid-fill keys.
  Map<Object?, Object?> progressEvent({
    int vertexCount = 100,
    double? voxelFill,
    bool? voxelCapReached,
  }) =>
      <Object?, Object?>{
        'vertexCount': vertexCount,
        'integrated': 12,
        'state': 'recording',
        if (voxelFill != null) 'voxelFill': voxelFill,
        if (voxelCapReached != null) 'voxelCapReached': voxelCapReached,
      };

  testWidgets('at the cap the marker and the full line show', (tester) async {
    final sink = await pumpCapture(tester);
    expect(find.byKey(const ValueKey('scan_area_full_marker')), findsNothing);

    await deliver(tester, sink, progressEvent(voxelFill: 1.0, voxelCapReached: true));

    expect(find.byKey(const ValueKey('scan_area_full_marker')), findsOneWidget);
    expect(find.text('Scan area full'), findsOneWidget);
    expect(find.textContaining('Scan is full'), findsOneWidget);
  });

  testWidgets('the marker is a left-aligned pill, not a full-width bar',
      (tester) async {
    final sink = await pumpCapture(tester);

    await deliver(tester, sink, progressEvent(voxelFill: 1.0, voxelCapReached: true));

    final markerRect = tester.getRect(
      find.byKey(const ValueKey('scan_area_full_marker')),
    );
    final width = tester.view.physicalSize.width / tester.view.devicePixelRatio;
    // The HUD column stretches its children; without the Align the pill's
    // Row would take the whole row width.
    expect(markerRect.width, lessThan(width));
    // Left-aligned: hugging the HUD's left edge, with free width to the
    // right (the same Align pattern as the details panel and mini-map).
    expect(markerRect.left, lessThan(width / 2));
    expect(width - markerRect.right, greaterThan(8.0));
  });

  testWidgets('below the cap neither the marker nor a warning shows',
      (tester) async {
    final sink = await pumpCapture(tester);

    await deliver(tester, sink, progressEvent(voxelFill: 0.5, voxelCapReached: false));

    expect(find.byKey(const ValueKey('scan_area_full_marker')), findsNothing);
    expect(find.textContaining('Scan is full'), findsNothing);
    expect(find.textContaining('Scan almost full'), findsNothing);
  });

  testWidgets('from 80% fill the almost-full line shows without the marker',
      (tester) async {
    final sink = await pumpCapture(tester);

    await deliver(tester, sink, progressEvent(voxelFill: 0.85, voxelCapReached: false));

    expect(find.byKey(const ValueKey('scan_area_full_marker')), findsNothing);
    expect(find.textContaining('Scan almost full'), findsOneWidget);
  });

  testWidgets('an event without cap keys invents nothing (iOS-like builds)',
      (tester) async {
    final sink = await pumpCapture(tester);

    await deliver(tester, sink, progressEvent());

    expect(find.byKey(const ValueKey('scan_area_full_marker')), findsNothing);
    expect(find.textContaining('Scan is full'), findsNothing);
    expect(find.textContaining('Scan almost full'), findsNothing);
  });

  testWidgets('the cap state persists for the session once delivered',
      (tester) async {
    final sink = await pumpCapture(tester);

    await deliver(tester, sink, progressEvent(voxelFill: 1.0, voxelCapReached: true));
    expect(find.byKey(const ValueKey('scan_area_full_marker')), findsOneWidget);

    // A later event that drops the keys (or reports fill only) must not
    // clear the state: the grid stays at its cap for the session.
    await deliver(tester, sink, progressEvent(vertexCount: 110));
    expect(find.byKey(const ValueKey('scan_area_full_marker')), findsOneWidget);
    expect(find.textContaining('Scan is full'), findsOneWidget);
  });
}
