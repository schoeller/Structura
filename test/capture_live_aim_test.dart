import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/capture/capture_channel.dart';
import 'package:structura/capture/capture_preset.dart';
import 'package:structura/capture/synthetic_scan.dart';
import 'package:structura/storage/scan_store.dart';
import 'package:structura/ui/capture_screen.dart';
import 'package:structura/ui/review_screen.dart';
import 'package:structura/vectorize/live_fit.dart';
import 'package:structura/vectorize/live_fit_isolate.dart' show LiveFitRunner;
import 'package:structura/vectorize/live_overlay.dart';
import 'package:structura/vectorize/plane_objects.dart';
import 'package:vector_math/vector_math_64.dart';

/// Widget tests for the aim-to-fit preview and the stabilising phase on the
/// capture HUD:
///
///   • a live event carrying a camera pose + feature points recognises the
///     surface instantly: the aim line (class · RMS · extents) shows, the
///     Details panel logs "Aim fit: N points, X ms", and the overlay payload
///     carries the aim object APPENDED to the fitted objects at the fixed
///     strong alpha (a preview, never a replacement);
///   • nothing in the aim cylinder → the prompt line, and the overlay drops
///     the aim again;
///   • a build without the aim keys shows no aim line at all;
///   • the stabilising guidance shows for the first kStabilisationDuration
///     and the elapsed clock starts only afterwards (fake clock); tracking
///     loss inside the window restarts it; the stabilised moment reaches the
///     process metrics as `stabilisedSeconds`.
///
/// Same test discipline as capture_live_overlay_test.dart: mocked method +
/// event channels, injected fit runner and overlay sender, fake-clock pumps
/// for the timers, and real event-loop windows (runAsync) for disk I/O.
void main() {
  const permissionChannel =
      MethodChannel('flutter.baseflow.com/permissions/methods');
  const platformViewsChannel = MethodChannel('flutter/platform_views');
  late Directory tmp;

  setUp(() {
    CaptureChannel.instance.simulate = false;
    ScanStore.setOverrideRoot(
      tmp = Directory.systemTemp.createTempSync('structura-aim-test'),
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

  /// Pack a few float32 LE values (the decimated livePoints fixture).
  Uint8List float32Bytes(List<double> values) {
    final bd = ByteData(values.length * 4);
    for (var i = 0; i < values.length; i++) {
      bd.setFloat32(i * 4, values[i], Endian.little);
    }
    return bd.buffer.asUint8List();
  }

  /// 81 float32-exact points on the plane z = −2 (a wall facing a camera at
  /// the origin looking down −z) — inside the selection cylinder, so the aim
  /// fit reads Wall with ~0 RMS and a 32-vertex convex hull.
  Uint8List wallFeatureBytes() {
    final pts = <double>[];
    for (var x = -0.8; x <= 0.8 + 1e-9; x += 0.2) {
      for (var y = -0.8; y <= 0.8 + 1e-9; y += 0.2) {
        pts.addAll([x, y, -2.0]);
      }
    }
    final bd = ByteData(pts.length * 4);
    for (var i = 0; i < pts.length; i++) {
      bd.setFloat32(i * 4, pts[i], Endian.little);
    }
    return bd.buffer.asUint8List();
  }

  /// 81 points behind the camera — nothing in the aim cylinder.
  Uint8List behindCameraBytes() {
    final bd = ByteData(81 * 3 * 4);
    for (var i = 0; i < 81; i++) {
      bd.setFloat32(i * 12 + 8, 5.0, Endian.little); // z = +5
    }
    return bd.buffer.asUint8List();
  }

  /// A live progress event with the aim keys: camera at the origin looking
  /// down −z at the wall.
  Map<Object?, Object?> aimEvent(int seq, {Uint8List? featurePoints}) =>
      <Object?, Object?>{
        'vertexCount': 900,
        'integrated': 12,
        'liveSeq': seq,
        'livePointCount': 3,
        'livePoints': float32Bytes(const [0, -1, 0, 1, -1, 0, 0, -1, 1]),
        'cameraPosition': <Object?>[0.0, 0.0, 0.0],
        'cameraForward': <Object?>[0.0, 0.0, -1.0],
        'liveFeatureCount': 81,
        'liveFeaturePoints': featurePoints ?? wallFeatureBytes(),
      };

  /// Three stable-id provisional objects from the injected fit runner.
  List<PrimitiveObject> threeObjects() => [
        for (var i = 0; i < 3; i++)
          PrimitiveObject(
            id: 'live-p$i',
            cls: i == 0 ? VectorClass.ground : VectorClass.wall,
            kind: PrimitiveKind.plane,
            normal: Vector3(0, 1, 0),
            d: -1,
            frame: PrimitiveFrame.fromNormal(Vector3(0, 1, 0), Vector3(0, -1, 0)),
            outline: [
              Vector3(1, -1, 0),
              Vector3(-1, -1, 0),
              Vector3(0, -1, 1),
            ],
            inlierCount: 500,
            inlierRatio: 0.9,
            extentCovered: 0.9,
            rmsMm: 1,
            confidence: 0.9,
            provisional: true,
            sourcePass: FitSource.live,
            fittedMesh: FittedMesh.processed,
            bboxExtent: Vector3(2, 2, 0.01),
          ),
      ];

  /// Default injected fit runner: an empty fit (the stabilising and metrics
  /// tests send no live snapshots that need objects).
  Future<List<PrimitiveObject>> fakeRunner(
    LiveFitInput input, {
    PlaneFitOptions? options,
    required double voxelSizeMeters,
  }) async =>
      const [];

  /// Real-time wait helper (same discipline as capture_live_overlay_test).
  Future<void> pumpUntil(WidgetTester tester, bool Function() condition) async {
    for (var attempt = 0; attempt < 80 && !condition(); attempt++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
  }

  /// Deliver one mocked event robustly: real event-loop windows alternating
  /// with pumps, so the event lands whether or not fake time has moved
  /// (a timed `tester.pump(Duration)` puts mock-channel deliveries on the
  /// real event loop — a plain pump no longer flushes them).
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

  /// Mocks the capture plugin (start recorded, resume answers [resume],
  /// checkpoint/finish answer via [respond]) and hands the event sink over.
  void mockCaptureChannel(
    List<Map<Object?, Object?>> startArgs,
    void Function(MockStreamHandlerEventSink sink) onSink, {
    Object? Function(MethodCall call)? respond,
    bool resume = false,
  }) {
    const captureMethod = MethodChannel('structura/capture');
    const eventsChannel = EventChannel('structura/capture/events');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(captureMethod, (call) async {
      if (call.method == 'start') {
        startArgs.add(call.arguments! as Map<Object?, Object?>);
      }
      final custom = respond?.call(call);
      if (custom != null) return custom;
      if (call.method == 'resume') return resume;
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
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(captureMethod, null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockStreamHandler(eventsChannel, null);
    });
  }

  /// Opens the capture screen with [preset] and drives it to `recording`.
  /// Never pumpAndSettle; no fake time passes here (the stabilising window
  /// is still open when this returns).
  Future<MockStreamHandlerEventSink> pumpCapture(
    WidgetTester tester, {
    required CapturePreset preset,
    LiveFitRunner? runner,
    LiveOverlaySender? sender,
    Object? Function(MethodCall call)? respond,
  }) async {
    final sinkCompleter = <MockStreamHandlerEventSink>[];
    final startArgs = <Map<Object?, Object?>>[];
    mockCaptureChannel(
      startArgs,
      (events) => sinkCompleter.add(events),
      respond: respond,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: FilledButton(
                onPressed: () => Navigator.of(context).push(
                  PageRouteBuilder<dynamic>(
                    pageBuilder: (_, __, ___) => CaptureScreen(
                      preset: preset,
                      liveFitRunner: runner ?? fakeRunner,
                      liveOverlaySender:
                          sender ?? (payload) async {},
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

  testWidgets(
      'a live event with a camera pose + feature points recognises the '
      'surface instantly: aim line, Details row, and the aim APPENDED to the '
      'overlay payload at the fixed strong alpha', (tester) async {
    final sent = <LiveOverlayPayload>[];
    final sink = await pumpCapture(
      tester,
      preset: const CapturePreset(
        mode: CaptureMode.room,
        liveVectorize: true,
      ),
      runner: (input, {options, required voxelSizeMeters}) async =>
          threeObjects(),
      sender: (payload) async => sent.add(payload),
    );

    await deliver(tester, sink, aimEvent(1));
    // The aim line: class · RMS · outline extents (float32-exact grid).
    expect(
      find.text('Wall · flat within 0 mm · 1.6 × 1.6 m'),
      findsOneWidget,
    );

    // Two overlay sends: the aim appearing pushed one immediately, the fit
    // landing pushed the routine one — and the aim is APPENDED to the
    // fitted objects (a preview, never a replacement), at the fixed alpha.
    expect(sent, hasLength(2));
    expect(
      sent.first.counts,
      hasLength(1),
      reason: 'the aim alone — the user was pointing at a surface before '
          'the first fit landed',
    );
    final p = sent.last;
    expect(p.counts, hasLength(4));
    expect(
      p.counts.last,
      4,
      reason: 'the grid wall\'s strictly convex hull — its four corners',
    );
    expect(p.classCodes.last, 2); // wall
    expect(p.alphas.last, closeTo(kLiveOverlayAimAlpha, 1e-6));
    for (var i = 0; i < 3; i++) {
      expect(
        p.alphas[i],
        closeTo(0.9, 1e-6),
        reason: 'fitted objects keep their confidence alpha',
      );
    }

    // Details: the aim fit's diagnostics.
    await tester.tap(find.byTooltip('Show details'));
    await tester.pump();
    expect(
      find.textContaining('81 points,', findRichText: true),
      findsOneWidget,
    );
    expect(find.textContaining('Aim fit', findRichText: true), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink()); // dispose
    await tester.pump(const Duration(milliseconds: 200));
  });

  testWidgets(
      'nothing in the aim cylinder → the prompt line; the aim vanishing '
      'drops it from the overlay again', (tester) async {
    final sent = <LiveOverlayPayload>[];
    final sink = await pumpCapture(
      tester,
      preset: const CapturePreset(
        mode: CaptureMode.room,
        liveVectorize: true,
      ),
      runner: (input, {options, required voxelSizeMeters}) async =>
          threeObjects(),
      sender: (payload) async => sent.add(payload),
    );

    // First snapshot: the wall under the crosshair → recognised.
    await deliver(tester, sink, aimEvent(1));
    expect(find.textContaining('flat within'), findsOneWidget);

    // Second snapshot: the points are behind the camera → nothing to
    // recognise: the prompt replaces the line, and the aim left the payload.
    await deliver(tester, sink, aimEvent(2, featurePoints: behindCameraBytes()));
    expect(find.text('Point at a surface to recognise it'), findsOneWidget);
    expect(find.textContaining('flat within'), findsNothing);
    final last = sent.last;
    expect(
      last.counts,
      hasLength(3),
      reason: 'the fitted objects only — the vanished aim was dropped from '
          'the overlay',
    );
    expect(
      last.counts,
      everyElement(isNot(4)),
      reason: 'no 4-vertex outline — the aim\'s hull is gone',
    );
  });

  testWidgets(
      'a build without the aim keys (iOS / older native): no aim line, no '
      'Details row — the live fit works exactly as before', (tester) async {
    final sent = <LiveOverlayPayload>[];
    final sink = await pumpCapture(
      tester,
      preset: const CapturePreset(
        mode: CaptureMode.room,
        liveVectorize: true,
      ),
      runner: (input, {options, required voxelSizeMeters}) async =>
          threeObjects(),
      sender: (payload) async => sent.add(payload),
    );

    await deliver(tester, sink, <Object?, Object?>{
      'vertexCount': 900,
      'integrated': 12,
      'liveSeq': 1,
      'livePointCount': 3,
      'livePoints': float32Bytes(const [0, -1, 0, 1, -1, 0, 0, -1, 1]),
    });
    expect(find.text('Point at a surface to recognise it'), findsNothing);
    expect(find.textContaining('flat within'), findsNothing);

    await tester.tap(find.byTooltip('Show details'));
    await tester.pump();
    expect(find.textContaining('Aim fit', findRichText: true), findsNothing);
    // The routine per-fit overlay send is unchanged (no aim appended).
    expect(sent, hasLength(1));
    expect(sent.single.counts, hasLength(3));

    await tester.pumpWidget(const SizedBox.shrink()); // dispose
    await tester.pump(const Duration(milliseconds: 200));
  });

  testWidgets(
      'stabilising: the guidance line shows for the first '
      'kStabilisationDuration and the elapsed clock starts only afterwards '
      '(fake clock)', (tester) async {
    await pumpCapture(
      tester,
      preset: const CapturePreset(
        mode: CaptureMode.room,
        liveVectorize: true,
      ),
    );

    expect(find.text(kStabilisingGuidance), findsOneWidget);
    expect(find.text('0:00'), findsOneWidget);

    // 0.9 s in: still stabilising, clock still at 0:00.
    await tester.pump(const Duration(milliseconds: 900));
    expect(find.text(kStabilisingGuidance), findsOneWidget);
    expect(find.text('0:00'), findsOneWidget);

    // Past the 1.5 s window: the guidance hands back to the recording line
    // and the clock starts ticking (its first tick lands at the 2.0 s mark).
    await tester.pump(const Duration(milliseconds: 700));
    expect(find.text(kStabilisingGuidance), findsNothing);
    expect(find.text('0:00'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('0:01'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink()); // dispose
    await tester.pump(const Duration(milliseconds: 200));
  });

  testWidgets(
      'tracking loss inside the stabilising window restarts it: the clock '
      'only starts after kStabilisationDuration of CONTINUOUS recording',
      (tester) async {
    final sink = await pumpCapture(
      tester,
      preset: const CapturePreset(
        mode: CaptureMode.room,
        liveVectorize: true,
      ),
    );

    await tester.pump(const Duration(milliseconds: 900));
    await deliver(tester, sink, <Object?, Object?>{
      'vertexCount': 100,
      'integrated': 1,
      'state': 'trackingLost',
    }); // the window restarts now (t ≈ 0.9 s)

    // 1.2 s later (t ≈ 2.1 s): more than 1.5 s since START, but only 1.2 s
    // since the restart — still stabilising, clock still frozen.
    await tester.pump(const Duration(milliseconds: 1200));
    expect(find.text(kStabilisingGuidance), findsOneWidget);
    expect(find.text('0:00'), findsOneWidget);

    // Tracking holds from here: the window completes at t ≈ 2.4 s.
    await deliver(tester, sink, <Object?, Object?>{
      'vertexCount': 100,
      'integrated': 1,
      'state': 'recording',
    });
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text(kStabilisingGuidance), findsNothing);
    await tester.pump(const Duration(milliseconds: 600)); // first tick
    expect(find.text('0:01'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink()); // dispose
    await tester.pump(const Duration(milliseconds: 200));
  });

  testWidgets(
      'the stabilised moment reaches the process metrics as '
      '`stabilisedSeconds` (plain capture, live fitting off)', (tester) async {
    final sink = await pumpCapture(
      tester,
      preset: const CapturePreset(mode: CaptureMode.room),
      // A checkpoint mock that answers like the real plugin: a synthetic
      // raw scan (the same wire shape simulate mode produces).
      respond: (call) {
        switch (call.method) {
          case 'checkpoint':
          case 'finish':
            final raw = SyntheticScan.room();
            return <Object?, Object?>{
              'id': 'aim-metrics-test',
              'quality': raw.quality.name,
              'mesh': MeshCodec.encodeMesh(raw.mesh),
            };
        }
        return null;
      },
    );
    // Stabilise (the window completes 1.5 s in; the session clock ticked
    // once at 1.0 s → stabilisedSeconds == 1).
    await tester.pump(const Duration(milliseconds: 1600));

    await deliver(
      tester,
      sink,
      <Object?, Object?>{'vertexCount': 900, 'integrated': 12},
    );
    await tester.tap(find.text('Finish'));
    await tester.pump(); // finishing phase
    await tester.pump(const Duration(milliseconds: 200)); // flush teardown
    await pumpUntil(
      tester,
      () => find.byType(ReviewScreen).evaluate().isNotEmpty,
    );
    expect(find.text('Review scan'), findsOneWidget);

    await tester.runAsync(() async {
      final scan = await ScanStore.load('aim-metrics-test');
      final metrics =
          json.decode(scan.processMetricsJson!) as Map<String, dynamic>;
      expect(metrics['stabilisedSeconds'], 1);
    });

    await tester.pumpWidget(const SizedBox.shrink()); // dispose
    await tester.pump(const Duration(milliseconds: 200));
  });
}
