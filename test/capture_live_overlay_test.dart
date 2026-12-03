import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/capture/capture_channel.dart';
import 'package:structura/capture/capture_preset.dart';
import 'package:structura/capture/synthetic_scan.dart';
import 'package:structura/model/capture_report.dart';
import 'package:structura/storage/scan_store.dart';
import 'package:structura/ui/capture_screen.dart';
import 'package:structura/ui/review_screen.dart';
import 'package:structura/vectorize/live_fit.dart';
import 'package:structura/vectorize/live_fit_isolate.dart';
import 'package:structura/vectorize/live_overlay.dart';
import 'package:structura/vectorize/plane_objects.dart';
import 'package:vector_math/vector_math_64.dart';

/// Widget tests for the Phase 3 live overlay + drift handling on the capture
/// HUD: the overlay payload is sent once per live fit through the INJECTABLE
/// sender (never a real platform channel), cleared on pause/finish/dispose,
/// dimmed while tracking is lost or a large loop seam is open — with a clean
/// re-fit (no warm start) — and at finish the post-capture plane fit runs so
/// the saved scan's objects are authoritative.
///
/// Same test discipline as capture_screen_test.dart: the capture channel runs
/// NON-simulate with a mocked method channel + event stream, the camera
/// permission and platform-view channels are mocked, and real disk I/O gets
/// real event-loop windows (runAsync) between pumps.
void main() {
  const permissionChannel =
      MethodChannel('flutter.baseflow.com/permissions/methods');
  const platformViewsChannel = MethodChannel('flutter/platform_views');
  late Directory tmp;

  setUp(() {
    CaptureChannel.instance.simulate = false;
    ScanStore.setOverrideRoot(
      tmp = Directory.systemTemp.createTempSync('structura-overlay-test'),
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

  /// One provisional plane object with a triangle outline in the world
  /// frame — drawable by [buildLiveOverlay] (≥ 3 vertices).
  PrimitiveObject liveObj(
    VectorClass cls, {
    required Vector3 centroid,
    Vector3? normal,
    required String id,
    int inlierCount = 500,
  }) {
    final n = (normal ?? Vector3(0, 1, 0)).normalized();
    return PrimitiveObject(
      id: id,
      cls: cls,
      kind: PrimitiveKind.plane,
      normal: n,
      d: n.dot(centroid),
      frame: PrimitiveFrame.fromNormal(n, centroid),
      outline: [
        centroid + Vector3(1, 0, 0),
        centroid + Vector3(-1, 0, 0),
        centroid + Vector3(0, 0, 1),
      ],
      inlierCount: inlierCount,
      inlierRatio: 0.9,
      extentCovered: 0.9,
      rmsMm: 1,
      confidence: 0.9,
      provisional: true,
      sourcePass: FitSource.live,
      fittedMesh: FittedMesh.processed,
      bboxExtent: Vector3(2, 2, 0.01),
    );
  }

  /// Three stable-id provisional objects — a floor and two walls.
  List<PrimitiveObject> threeObjects({int groundInlierCount = 500}) => [
        liveObj(
          VectorClass.ground,
          centroid: Vector3(0, -1, 0),
          id: 'live-p0',
          inlierCount: groundInlierCount,
        ),
        liveObj(
          VectorClass.wall,
          centroid: Vector3(2, 0, 0),
          normal: Vector3(1, 0, 0),
          id: 'live-p1',
        ),
        liveObj(
          VectorClass.wall,
          centroid: Vector3(0, 0, 2),
          normal: Vector3(0, 0, 1),
          id: 'live-p2',
        ),
      ];

  /// The default fake runner: always [threeObjects].
  Future<List<PrimitiveObject>> fakeRunner(
    LiveFitInput input, {
    PlaneFitOptions? options,
    required double voxelSizeMeters,
  }) async =>
      threeObjects();

  Uint8List float32Bytes(List<double> values) {
    final bd = ByteData(values.length * 4);
    for (var i = 0; i < values.length; i++) {
      bd.setFloat32(i * 4, values[i], Endian.little);
    }
    return bd.buffer.asUint8List();
  }

  /// A live progress event (Phase 2 keys) with ordinary coverage values.
  Map<Object?, Object?> liveEvent(int seq) => <Object?, Object?>{
        'vertexCount': 900,
        'integrated': 12,
        'liveSeq': seq,
        'livePointCount': 3,
        'livePoints': float32Bytes(const [0, -1, 0, 1, -1, 0, 0, -1, 1]),
        'livePlaneCount': 1,
        'livePlanes': <Object?>[
          <Object?, Object?>{
            'nx': 0.0, 'ny': 1.0, 'nz': 0.0,
            'cx': 0.0, 'cy': -1.0, 'cz': 0.0,
          },
        ],
        'sectorCoverage': List<Object?>.filled(8, 0.5),
        'floorCoverage': 0.5,
        'ceilingCoverage': 0.5,
        'cameraYawDeg': 0.0,
      };

  /// Real-time wait helper (same discipline as capture_screen_test.dart):
  /// alternate real event-loop windows with pumped frames until [condition]
  /// holds — the finish path runs processing on a compute isolate and does
  /// real disk I/O.
  Future<void> pumpUntil(WidgetTester tester, bool Function() condition) async {
    for (var attempt = 0; attempt < 80 && !condition(); attempt++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
  }

  /// Mocks the capture plugin: `start` arguments are recorded into
  /// [startArgs], `resume` answers false, and the event channel hands its
  /// sink to the test via [onSink]. [respond] answers custom methods first
  /// (e.g. `checkpoint` in the finish test); null → the default. Registers
  /// its own teardowns.
  void mockCaptureChannel(
    List<Map<Object?, Object?>> startArgs,
    void Function(MockStreamHandlerEventSink sink) onSink, {
    Object? Function(MethodCall call)? respond,
  }) {
    CaptureChannel.instance.simulate = false;
    const captureMethod = MethodChannel('structura/capture');
    const eventsChannel = EventChannel('structura/capture/events');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(captureMethod, (call) async {
      if (call.method == 'start') {
        startArgs.add(call.arguments! as Map<Object?, Object?>);
      }
      final custom = respond?.call(call);
      if (custom != null) return custom;
      if (call.method == 'resume') return false;
      return null;
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockStreamHandler(
      eventsChannel,
      MockStreamHandler.inline(onListen: (arguments, events) {
        onSink(events);
      },),
    );
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(captureMethod, null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockStreamHandler(eventsChannel, null);
    });
  }

  /// Opens the capture screen with a Room + liveVectorize preset, the
  /// injected fit [runner] and the injected overlay [sender], and drives it
  /// to `recording` (same real-disk/permission discipline as
  /// capture_screen_test.dart's pumpLiveCapture). Never pumpAndSettle.
  Future<void> pumpLiveCapture(
    WidgetTester tester, {
    required LiveFitRunner runner,
    required LiveOverlaySender sender,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: FilledButton(
                onPressed: () => Navigator.of(context).push(
                  PageRouteBuilder<dynamic>(
                    pageBuilder: (_, __, ___) => CaptureScreen(
                      preset: const CapturePreset(
                        mode: CaptureMode.room,
                        liveVectorize: true,
                      ),
                      liveFitRunner: runner,
                      liveOverlaySender: sender,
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
  }

  testWidgets(
      'overlay sent once per fit with outlines, class codes and the '
      'confidence alpha; region changes are labelled "updated" in Details',
      (tester) async {
    final sent = <LiveOverlayPayload>[];
    var fits = 0;
    final warmStarts = <int>[];
    final startArgs = <Map<Object?, Object?>>[];
    MockStreamHandlerEventSink? sink;
    mockCaptureChannel(startArgs, (events) => sink = events);
    await pumpLiveCapture(
      tester,
      runner: (input, {options, required voxelSizeMeters}) async {
        fits++;
        warmStarts.add(input.previousObjects.length);
        // Fit 2 drops the ground object's inliers by 60% → "updated".
        return threeObjects(groundInlierCount: fits == 1 ? 500 : 200);
      },
      sender: (payload) async => sent.add(payload),
    );

    sink!.success(liveEvent(1));
    await tester.pump();
    sink!.success(liveEvent(2));
    await tester.pump();
    expect(fits, 2);
    // Throttle: exactly ONE overlay send per fit.
    expect(sent, hasLength(2));

    final p = sent.first;
    expect(p.isEmpty, isFalse);
    expect(p.counts, [3, 3, 3]);
    expect(p.classCodes, [0, 2, 2]); // ground, wall, wall
    expect(p.points, hasLength(27));
    // alpha = the raw fit confidence (0.9); the global dimmer (native
    // OVERLAY_ALPHA) is not part of this payload.
    for (final a in p.alphas) {
      expect(a, closeTo(0.9, 1e-6));
    }
    // The outline reaches the wire in the scan world frame.
    expect(p.points[0], closeTo(1, 1e-6)); // ground centroid.x + 1

    // The warm start was used (previous fit's three objects seeded fit 2).
    expect(warmStarts, [0, 3]);

    // Details: the region-changed object is disclosed, not dropped.
    await tester.tap(find.byTooltip('Show details'));
    await tester.pump();
    expect(
      find.textContaining(
        '1 of 3 updated since the last fit',
        findRichText: true,
      ),
      findsOneWidget,
    );

    await tester.pumpWidget(const SizedBox.shrink()); // dispose
    await tester.pump(const Duration(milliseconds: 200)); // flush stream
  });

  testWidgets('overlay cleared on pause and again on dispose', (tester) async {
    final sent = <LiveOverlayPayload>[];
    final startArgs = <Map<Object?, Object?>>[];
    MockStreamHandlerEventSink? sink;
    mockCaptureChannel(startArgs, (events) => sink = events);
    await pumpLiveCapture(
      tester,
      runner: fakeRunner,
      sender: (payload) async => sent.add(payload),
    );

    sink!.success(liveEvent(1));
    await tester.pump();
    expect(sent, hasLength(1));
    expect(sent.single.isEmpty, isFalse);

    // Pause clears: an empty (clearing) payload follows the drawn one.
    await tester.tap(find.text('Pause'));
    await tester.pump();
    expect(sent, hasLength(2));
    expect(sent.last.isEmpty, isTrue);

    await tester.pumpWidget(const SizedBox.shrink()); // dispose
    await tester.pump(const Duration(milliseconds: 200));
    expect(sent, hasLength(3)); // dispose sent another clear
    expect(sent.last.isEmpty, isTrue);
  });

  testWidgets(
      'tracking lost dims every object and Details says "provisional — '
      'tracking lost, refitting"; tracking regained forces a CLEAN re-fit '
      'and clears the staleness when it lands', (tester) async {
    final sent = <LiveOverlayPayload>[];
    final warmStarts = <int>[];
    final startArgs = <Map<Object?, Object?>>[];
    MockStreamHandlerEventSink? sink;
    mockCaptureChannel(startArgs, (events) => sink = events);
    await pumpLiveCapture(
      tester,
      runner: (input, {options, required voxelSizeMeters}) async {
        warmStarts.add(input.previousObjects.length);
        return threeObjects();
      },
      sender: (payload) async => sent.add(payload),
    );

    await tester.tap(find.byTooltip('Show details'));
    sink!.success(liveEvent(1));
    await tester.pump();
    expect(sent.single.isEmpty, isFalse);
    for (final a in sent.single.alphas) {
      expect(a, closeTo(0.9, 1e-6)); // not dimmed yet
    }

    // Tracking lost (typed state, no liveSeq → no fit): all objects dim.
    sink!.success({
      'vertexCount': 900,
      'integrated': 12,
      'state': 'trackingLost',
    });
    await tester.pump();
    expect(sent, hasLength(2));
    for (final a in sent.last.alphas) {
      expect(a, closeTo(0.9 * kLiveOverlayStaleAlphaFactor, 1e-6));
    }
    expect(
      find.textContaining(
        'provisional — tracking lost, refitting',
        findRichText: true,
      ),
      findsOneWidget,
    );

    // Tracking regained: the NEXT snapshot re-fits WITHOUT the warm start.
    sink!.success({
      'vertexCount': 900,
      'integrated': 12,
      'state': 'recording',
    });
    await tester.pump();
    sink!.success(liveEvent(2));
    await tester.pump();
    expect(
      warmStarts.last,
      0,
      reason: 'the stale objects must not seed the re-fit that replaces them',
    );
    // The fresh fit landed: staleness cleared, full alpha again.
    expect(sent.last.isEmpty, isFalse);
    for (final a in sent.last.alphas) {
      expect(a, closeTo(0.9, 1e-6));
    }
    expect(
      find.textContaining(
        'provisional — tracking lost, refitting',
        findRichText: true,
      ),
      findsNothing,
    );

    // The fit after that warm-starts normally again.
    sink!.success(liveEvent(3));
    await tester.pump();
    expect(warmStarts, [0, 0, 3]);

    await tester.pumpWidget(const SizedBox.shrink()); // dispose
    await tester.pump(const Duration(milliseconds: 200));
  });

  testWidgets(
      'loop closed with a LARGE seam: everything dims, the guidance line '
      'names the seam, one clean re-fit lands, the line clears',
      (tester) async {
    final sent = <LiveOverlayPayload>[];
    final warmStarts = <int>[];
    final startArgs = <Map<Object?, Object?>>[];
    MockStreamHandlerEventSink? sink;
    mockCaptureChannel(startArgs, (events) => sink = events);
    await pumpLiveCapture(
      tester,
      runner: (input, {options, required voxelSizeMeters}) async {
        warmStarts.add(input.previousObjects.length);
        return threeObjects();
      },
      sender: (payload) async => sent.add(payload),
    );

    sink!.success(liveEvent(1));
    await tester.pump();
    expect(sent, hasLength(1));

    sink!.success({
      'vertexCount': 900,
      'integrated': 12,
      'loopClosed': true,
      'driftMeters': 0.5,
      'pathMeters': 30.0,
    });
    await tester.pump();
    // The one-shot line, above the ordinary guidance.
    expect(find.textContaining('ends are 50 cm apart'), findsOneWidget);
    expect(
      find.textContaining('objects near the seam are being refitted'),
      findsOneWidget,
    );
    // Everything dims (detect + disclose — decision D3).
    expect(sent, hasLength(2));
    for (final a in sent.last.alphas) {
      expect(a, closeTo(0.9 * kLiveOverlayStaleAlphaFactor, 1e-6));
    }

    // The next snapshot re-fits WITHOUT the warm start; the line clears.
    sink!.success(liveEvent(2));
    await tester.pump();
    expect(warmStarts.last, 0);
    expect(
      find.textContaining('objects near the seam are being refitted'),
      findsNothing,
    );
    for (final a in sent.last.alphas) {
      expect(a, closeTo(0.9, 1e-6)); // undimmed
    }

    await tester.pumpWidget(const SizedBox.shrink()); // dispose
    await tester.pump(const Duration(milliseconds: 200));
  });

  testWidgets(
      'loop closed with a SMALL seam: nothing dims, nothing forces a '
      're-fit, no line', (tester) async {
    final sent = <LiveOverlayPayload>[];
    final warmStarts = <int>[];
    final startArgs = <Map<Object?, Object?>>[];
    MockStreamHandlerEventSink? sink;
    mockCaptureChannel(startArgs, (events) => sink = events);
    await pumpLiveCapture(
      tester,
      runner: (input, {options, required voxelSizeMeters}) async {
        warmStarts.add(input.previousObjects.length);
        return threeObjects();
      },
      sender: (payload) async => sent.add(payload),
    );

    sink!.success(liveEvent(1));
    await tester.pump();
    sink!.success({
      'vertexCount': 900,
      'integrated': 12,
      'loopClosed': true,
      'driftMeters': 0.05,
      'pathMeters': 30.0,
    });
    await tester.pump();
    // No seam line, no dim send — the closure rides the existing
    // Details/report rows alone.
    expect(
      find.textContaining('objects near the seam are being refitted'),
      findsNothing,
    );
    expect(sent, hasLength(1));

    // The next fit warm-starts normally and draws at full alpha.
    sink!.success(liveEvent(2));
    await tester.pump();
    expect(warmStarts.last, 3);
    for (final a in sent.last.alphas) {
      expect(a, closeTo(0.9, 1e-6));
    }

    await tester.pumpWidget(const SizedBox.shrink()); // dispose
    await tester.pump(const Duration(milliseconds: 200));
  });

  testWidgets('loop closed with a NULL drift is a no-op', (tester) async {
    final sent = <LiveOverlayPayload>[];
    final warmStarts = <int>[];
    final startArgs = <Map<Object?, Object?>>[];
    MockStreamHandlerEventSink? sink;
    mockCaptureChannel(startArgs, (events) => sink = events);
    await pumpLiveCapture(
      tester,
      runner: (input, {options, required voxelSizeMeters}) async {
        warmStarts.add(input.previousObjects.length);
        return threeObjects();
      },
      sender: (payload) async => sent.add(payload),
    );

    sink!.success(liveEvent(1));
    await tester.pump();
    expect(sent, hasLength(1));

    sink!.success({
      'vertexCount': 900,
      'integrated': 12,
      'loopClosed': true,
      'pathMeters': 30.0,
      // no driftMeters: nothing measured, nothing to act on
    });
    await tester.pump();
    // No dim send, no seam line, no snackbar — and no forced re-fit.
    expect(sent, hasLength(1));
    expect(
      find.textContaining('objects near the seam are being refitted'),
      findsNothing,
    );
    expect(
      find.textContaining('ends are'),
      findsNothing,
    );

    // The next fit warm-starts normally at full alpha.
    sink!.success(liveEvent(2));
    await tester.pump();
    expect(warmStarts.last, 3);
    for (final a in sent.last.alphas) {
      expect(a, closeTo(0.9, 1e-6));
    }

    await tester.pumpWidget(const SizedBox.shrink()); // dispose
    await tester.pump(const Duration(milliseconds: 200));
  });

  testWidgets(
      'a fit landing while tracking is STILL lost dims ALL its objects — '
      'including ids that first appear during the loss', (tester) async {
    final sent = <LiveOverlayPayload>[];
    var fits = 0;
    final startArgs = <Map<Object?, Object?>>[];
    MockStreamHandlerEventSink? sink;
    mockCaptureChannel(startArgs, (events) => sink = events);
    await pumpLiveCapture(
      tester,
      runner: (input, {options, required voxelSizeMeters}) async {
        fits++;
        // The second fit (while still lost) returns a BRAND-NEW object: a
        // frozen stale-id set would draw it at full opacity.
        return fits == 1
            ? threeObjects()
            : [
                liveObj(
                  VectorClass.ground,
                  centroid: Vector3(0, -1, 0),
                  id: 'live-new',
                ),
              ];
      },
      sender: (payload) async => sent.add(payload),
    );

    sink!.success(liveEvent(1));
    await tester.pump();
    expect(sent, hasLength(1));
    expect(sent.single.counts, [3, 3, 3]);
    for (final a in sent.single.alphas) {
      expect(a, closeTo(0.9, 1e-6));
    }

    // Tracking lost (no liveSeq → no fit): the transition send dims all.
    sink!.success({
      'vertexCount': 900,
      'integrated': 12,
      'state': 'trackingLost',
    });
    await tester.pump();
    expect(sent, hasLength(2));

    // A NEW snapshot fits while tracking is STILL lost: everything in the
    // landed fit's payload arrives dimmed — including 'live-new'.
    sink!.success(liveEvent(2));
    await tester.pump();
    expect(sent, hasLength(3));
    expect(sent.last.isEmpty, isFalse);
    expect(sent.last.counts, [3]); // the new object set reached the wire
    for (final a in sent.last.alphas) {
      expect(
        a,
        closeTo(0.9 * kLiveOverlayStaleAlphaFactor, 1e-6),
        reason: 'lost tracking dims every current object, however new',
      );
    }

    await tester.pumpWidget(const SizedBox.shrink()); // dispose
    await tester.pump(const Duration(milliseconds: 200));
  });

  testWidgets('cancel (Close → Discard) clears the overlay', (tester) async {
    final sent = <LiveOverlayPayload>[];
    final startArgs = <Map<Object?, Object?>>[];
    MockStreamHandlerEventSink? sink;
    mockCaptureChannel(startArgs, (events) => sink = events);
    await pumpLiveCapture(
      tester,
      runner: fakeRunner,
      sender: (payload) async => sent.add(payload),
    );

    sink!.success(liveEvent(1));
    await tester.pump();
    expect(sent, hasLength(1));
    expect(sent.single.isEmpty, isFalse);

    // Close with geometry on screen → the discard confirmation → Discard.
    await tester.tap(find.byTooltip('Close'));
    await tester.pump(); // the confirmation dialog is pushed
    expect(find.text('Discard scanned geometry?'), findsOneWidget);
    await tester.tap(find.text('Discard'));
    for (var i = 0;
        i < 40 && find.byType(CaptureScreen).evaluate().isNotEmpty;
        i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
    expect(find.byType(CaptureScreen), findsNothing);
    expect(find.text('open'), findsOneWidget);
    // The overlay was cleared before the native session went away: every
    // send after the drawn frame is an empty (clearing) one — the cancel's
    // clear, and (defensively) dispose's clear after the pop.
    expect(sent, hasLength(greaterThan(1)));
    for (final p in sent.skip(1)) {
      expect(p.isEmpty, isTrue, reason: 'cancel must clear the overlay');
    }
  });

  testWidgets(
      'checkpoint Continue resumes the overlay: the drift state does not '
      'leak across the review boundary, and the next fit draws again',
      (tester) async {
    final sent = <LiveOverlayPayload>[];
    final startArgs = <Map<Object?, Object?>>[];
    MockStreamHandlerEventSink? sink;
    mockCaptureChannel(
      startArgs,
      (events) => sink = events,
      respond: (call) {
        switch (call.method) {
          case 'resume':
            return true; // a live checkpoint session
          case 'checkpoint':
          case 'finish':
            final raw = SyntheticScan.room();
            return <Object?, Object?>{
              'id': 'overlay-continue-test',
              'quality': raw.quality.name,
              'mesh': MeshCodec.encodeMesh(raw.mesh),
            };
        }
        return null;
      },
    );
    await pumpLiveCapture(
      tester,
      runner: fakeRunner,
      sender: (payload) async => sent.add(payload),
    );

    await tester.tap(find.byTooltip('Show details'));
    sink!.success(liveEvent(1));
    await tester.pump();
    expect(sent, hasLength(1));
    expect(sent.single.isEmpty, isFalse);
    for (final a in sent.single.alphas) {
      expect(a, closeTo(0.9, 1e-6));
    }

    // Tracking lost just before Finish: everything dims and the note shows.
    sink!.success({
      'vertexCount': 900,
      'integrated': 12,
      'state': 'trackingLost',
    });
    await tester.pump();
    expect(sent, hasLength(2));
    for (final a in sent.last.alphas) {
      expect(a, closeTo(0.9 * kLiveOverlayStaleAlphaFactor, 1e-6));
    }
    expect(
      find.textContaining(
        'provisional — tracking lost, refitting',
        findRichText: true,
      ),
      findsOneWidget,
    );

    // Finish (a checkpoint — the session stays alive): the overlay is
    // cleared and the review opens with the Continue offer.
    await tester.tap(find.text('Finish'));
    await tester.pump(); // finishing phase
    await tester.pump(const Duration(milliseconds: 200)); // flush teardown
    await pumpUntil(
      tester,
      () => find.byType(ReviewScreen).evaluate().isNotEmpty,
    );
    expect(sent.last.isEmpty, isTrue);

    // Continue → back to recording on the SAME session. The drift state
    // reset: the tracking-lost note is gone without any fit landing.
    await tester.tap(
      find.descendant(
        of: find.byType(ReviewScreen),
        matching: find.text('Continue scanning'),
      ),
    );
    await tester.pump(); // review pop begins
    await tester.pump(const Duration(milliseconds: 600)); // pop finishes
    expect(find.byType(ReviewScreen), findsNothing);
    expect(
      find.textContaining(
        'provisional — tracking lost, refitting',
        findRichText: true,
      ),
      findsNothing,
    );

    // The next fit RESUMES the overlay at full alpha — nothing dimmed,
    // nothing left stale from before the checkpoint. (Four sends so far:
    // the drawn fit, the tracking-lost dim, the checkpoint clear, this one.)
    sink!.success(liveEvent(2));
    await tester.pump();
    expect(sent, hasLength(4));
    expect(sent.last.isEmpty, isFalse);
    for (final a in sent.last.alphas) {
      expect(a, closeTo(0.9, 1e-6));
    }

    await tester.pumpWidget(const SizedBox.shrink()); // dispose
    await tester.pump(const Duration(milliseconds: 200));
  });

  testWidgets(
      'finish with live fitting on: overlay cleared, the post-capture '
      'plane fit runs (authoritative objects persisted), and the report '
      'discloses the live objects were provisional', (tester) async {
    final sent = <LiveOverlayPayload>[];
    final startArgs = <Map<Object?, Object?>>[];
    MockStreamHandlerEventSink? sink;
    mockCaptureChannel(
      startArgs,
      (events) => sink = events,
      respond: (call) {
        switch (call.method) {
          case 'checkpoint':
          case 'finish':
            final raw = SyntheticScan.room();
            return <Object?, Object?>{
              'id': 'overlay-finish-test',
              'quality': raw.quality.name,
              'mesh': MeshCodec.encodeMesh(raw.mesh),
            };
        }
        return null;
      },
    );
    await pumpLiveCapture(
      tester,
      runner: fakeRunner,
      sender: (payload) async => sent.add(payload),
    );

    sink!.success(liveEvent(1));
    await tester.pump();
    expect(sent.single.isEmpty, isFalse);

    await tester.tap(find.text('Finish'));
    await tester.pump(); // finishing phase
    await tester.pump(const Duration(milliseconds: 200)); // flush teardown
    await pumpUntil(
      tester,
      () => find.byType(ReviewScreen).evaluate().isNotEmpty,
    );
    expect(find.text('Review scan'), findsOneWidget);

    // The overlay was cleared when the checkpoint started…
    expect(sent.last.isEmpty, isTrue);
    // …and the post-capture fit ran with vectorizePlanes: true — the
    // saved scan carries the AUTHORITATIVE objects (not provisional).
    await tester.runAsync(() async {
      final scan = await ScanStore.load('overlay-finish-test');
      expect(scan.primitives, isNotNull);
      expect(scan.primitives, isNotEmpty);
      for (final o in scan.primitives!) {
        expect(o.provisional, isFalse,
            reason: 'the final objects replace the provisional live ones',);
        expect(o.sourcePass, FitSource.finalPass);
      }
      // The report keeps saying the live objects were provisional.
      final report = CaptureReport.fromScan(scan);
      expect(report.liveFitActive, isTrue);
      expect(
        report.liveProvisionalSummary,
        CaptureReport.liveObjectsProvisionalNote,
      );
    });

    // Done closes review and the capture route — back at the base.
    await tester.tap(
      find.descendant(
        of: find.byType(ReviewScreen),
        matching: find.text('Done'),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byType(CaptureScreen), findsNothing);
  });
}
