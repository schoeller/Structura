import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/capture/capture_channel.dart';
import 'package:structura/capture/capture_preset.dart';
import 'package:structura/storage/scan_store.dart';
import 'package:structura/ui/capture_screen.dart';

/// Widget tests for the scan screen's mini-map: a small top-down card of the
/// walked path and the fused grid's footprint, driven ONLY by the progress
/// event's `walkPathXZ`/`gridExtentMeters` — so builds that never send them
/// (iOS, older Android) never show the map or its toggle, and a malformed
/// payload never invents a map.
///
/// Same test discipline as capture_scan_area_full_test.dart: mocked method +
/// event channels, real event-loop windows (runAsync) so the events land.
void main() {
  const permissionChannel =
      MethodChannel('flutter.baseflow.com/permissions/methods');
  const platformViewsChannel = MethodChannel('flutter/platform_views');
  late Directory tmp;

  setUp(() {
    CaptureChannel.instance.simulate = false;
    ScanStore.setOverrideRoot(
      tmp = Directory.systemTemp.createTempSync('structura-map-test'),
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

  /// A progress event in the recording state, with mini-map keys.
  Map<Object?, Object?> progressEvent({
    int vertexCount = 100,
    List<double>? walkPathXZ,
    List<double>? gridExtentMeters,
  }) =>
      <Object?, Object?>{
        'vertexCount': vertexCount,
        'integrated': 12,
        'state': 'recording',
        if (walkPathXZ != null) 'walkPathXZ': walkPathXZ,
        if (gridExtentMeters != null) 'gridExtentMeters': gridExtentMeters,
      };

  testWidgets('map data draws the map and the toggle; toggling hides it',
      (tester) async {
    final sink = await pumpCapture(tester);
    expect(find.byKey(const ValueKey('mini_map')), findsNothing);

    await deliver(
      tester,
      sink,
      progressEvent(
        walkPathXZ: [0, 0, 1.5, 0, 1.5, 2],
        gridExtentMeters: [-1, 0, -1, 2.5, 2, 3],
      ),
    );

    expect(find.byKey(const ValueKey('mini_map')), findsOneWidget);
    // The toggle reads "Hide map" while open.
    await tester.tap(find.byTooltip('Hide map'));
    await tester.pump();
    expect(find.byKey(const ValueKey('mini_map')), findsNothing);
    // Hidden, it reads "Show map" and brings the map back.
    await tester.tap(find.byTooltip('Show map'));
    await tester.pump();
    expect(find.byKey(const ValueKey('mini_map')), findsOneWidget);
  });

  testWidgets('an event without map keys invents nothing (iOS-like builds)',
      (tester) async {
    final sink = await pumpCapture(tester);

    await deliver(tester, sink, progressEvent());

    expect(find.byKey(const ValueKey('mini_map')), findsNothing);
    expect(find.byTooltip('Hide map'), findsNothing);
    expect(find.byTooltip('Show map'), findsNothing);
  });

  testWidgets('a malformed path never invents a map', (tester) async {
    final sink = await pumpCapture(tester);

    // Odd length (truncated pair) — not drawable, no map, no toggle.
    await deliver(tester, sink, progressEvent(walkPathXZ: [0, 0, 1.5]));

    expect(find.byKey(const ValueKey('mini_map')), findsNothing);
    expect(find.byTooltip('Hide map'), findsNothing);
  });

  testWidgets('a five-value extent is dropped, the map still draws',
      (tester) async {
    final sink = await pumpCapture(tester);

    // Five doubles is not a [minX,minY,minZ,maxX,maxY,maxZ] sextet: the
    // payload must be dropped, never half-interpreted as a footprint.
    await deliver(
      tester,
      sink,
      progressEvent(
        walkPathXZ: [0, 0, 1.5, 0],
        gridExtentMeters: [-1, 0, -1, 2.5, 2],
      ),
    );

    expect(find.byKey(const ValueKey('mini_map')), findsOneWidget);
    final dropped = tester.widget<CustomPaint>(
      find.descendant(
        of: find.byKey(const ValueKey('mini_map')),
        matching: find.byType(CustomPaint),
      ),
    );
    expect((dropped.painter as dynamic).extentMeters, isNull);

    // Control: the well-formed sextet DOES reach the painter.
    await deliver(
      tester,
      sink,
      progressEvent(
        walkPathXZ: [0, 0, 1.5, 0],
        gridExtentMeters: [-1, 0, -1, 2.5, 2, 3],
      ),
    );
    final kept = tester.widget<CustomPaint>(
      find.descendant(
        of: find.byKey(const ValueKey('mini_map')),
        matching: find.byType(CustomPaint),
      ),
    );
    expect((kept.painter as dynamic).extentMeters, [-1, 0, -1, 2.5, 2, 3]);
  });

  testWidgets('the map grows with the walk and survives keyless events',
      (tester) async {
    final sink = await pumpCapture(tester);

    await deliver(tester, sink, progressEvent(walkPathXZ: [0, 0, 1, 0]));
    expect(find.byKey(const ValueKey('mini_map')), findsOneWidget);

    // Later events without the keys (short throttled payloads) must not
    // clear the map: the last known walk stays drawn.
    await deliver(tester, sink, progressEvent(vertexCount: 110));
    expect(find.byKey(const ValueKey('mini_map')), findsOneWidget);
  });
}
