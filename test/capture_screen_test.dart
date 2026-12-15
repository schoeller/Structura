import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:structura/capture/capture_channel.dart';
import 'package:structura/capture/capture_preset.dart';
import 'package:structura/capture/synthetic_scan.dart';
import 'package:structura/storage/scan_store.dart';
import 'package:structura/ui/capture_screen.dart';
import 'package:structura/ui/capture_setup_sheet.dart'
    show accessDeniedSnackBarDuration;
import 'package:structura/ui/coverage_compass.dart';
import 'package:structura/ui/review_screen.dart';
import 'package:structura/ui/viewer_screen.dart';
import 'package:structura/vectorize/live_fit.dart';
import 'package:structura/vectorize/live_fit_isolate.dart';
import 'package:structura/vectorize/plane_objects.dart';
import 'package:vector_math/vector_math_64.dart';

/// Widget tests for the rebuilt capture HUD, driven fully in simulate mode:
/// `CaptureChannel.instance.simulate = true` makes start/pause/cancel
/// no-ops, resume a false probe, and the event stream synthetic, so no
/// platform plugin is needed.
/// Two platform channels are mocked instead: the camera-permission channel
/// (permission_handler — `_prepare()` requests it before anything else can
/// happen) and `flutter/platform_views` (the AR surface's Android view).
void main() {
  const permissionChannel =
      MethodChannel('flutter.baseflow.com/permissions/methods');
  const platformViewsChannel = MethodChannel('flutter/platform_views');
  late Directory tmp;

  setUp(() {
    CaptureChannel.instance.simulate = true;
    // ScanStore needs a real base directory: start consults the geotag
    // setting before opening the camera, and without an override root that
    // lookup waits on path_provider's channel, which no test answers here.
    ScanStore.setOverrideRoot(
      tmp = Directory.systemTemp.createTempSync('structura-capture-test'),
    );
    // The camera surface creates an Android platform view. No test host has
    // one; answering 'create' with a texture id keeps the real widget under
    // test (the same AndroidViewSurface path a device takes) instead of
    // substituting a placeholder. Every other call ('dispose', 'touch', …)
    // answers null, so the widget lifetime never throws.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(platformViewsChannel, (call) async {
      return call.method == 'create' ? 1 : null;
    });
    // permission_handler encodes each requested permission's int value and
    // decodes {permissionValue: statusValue} from the reply; 1 == granted.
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

  /// Open the capture screen over a base route (so Close can pop back to
  /// something) with a preset; the permission request is then in flight.
  /// [preset] and [documentsDirectoryProvider] exist for the recording
  /// tests: the recording root must be a real temporary directory for the
  /// recording folder's lifetime to be provable against real disk.
  Future<void> openCapture(
    WidgetTester tester, {
    CapturePreset? preset,
    DocumentsDirectoryProvider? documentsDirectoryProvider,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: FilledButton(
                onPressed: () => Navigator.of(context).push(
                  // Zero transition: with a MaterialPageRoute the 300 ms
                  // slide would hold this screen one surface-width off-screen
                  // during zero-duration test pumps, and taps would miss it.
                  PageRouteBuilder<dynamic>(
                    pageBuilder: (_, __, ___) => CaptureScreen(
                      preset:
                          preset ?? const CapturePreset(mode: CaptureMode.room),
                      documentsDirectoryProvider: documentsDirectoryProvider,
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
  }

  /// Open the screen with [openCapture] and drive it to `recording`:
  /// permission mock → preset skips the chooser → simulate start. Never
  /// pumpAndSettle here: the one-second elapsed ticker and the synthetic event
  /// stream schedule frames forever.
  Future<void> pumpRecording(
    WidgetTester tester, {
    CapturePreset? preset,
    DocumentsDirectoryProvider? documentsDirectoryProvider,
  }) async {
    await openCapture(
      tester,
      preset: preset,
      documentsDirectoryProvider: documentsDirectoryProvider,
    );
    await tester.pump(); // permission granted → geotag setting check in flight
    // That check reads settings.json from real disk before capture starts
    // (one directory create + one exists round trip). Real I/O replies are
    // event-loop events: they are only delivered while the REAL event loop
    // runs — i.e. inside runAsync — and the pump right after each window
    // flushes the continuation that issues the next request. So alternate
    // windows and pumps until the Recording chip is up: two round trips in
    // practice; the cap just keeps a pathologically slow disk honest. Fake
    // time never advances here, so the elapsed clock still reads 0:00.
    for (var attempt = 0;
        attempt < 8 && find.text('Recording').evaluate().isEmpty;
        attempt++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
    await tester.pump(); // flush the remaining start microtasks
  }

  testWidgets(
      'simulate HUD: elapsed label + Pause control, no coverage percentage, '
      'and Close with zero geometry pops without a dialog', (tester) async {
    await pumpRecording(tester);

    expect(find.text('Recording'), findsOneWidget); // chip label
    expect(find.byKey(const ValueKey('capture_elapsed')), findsOneWidget);
    expect(find.text('0:00'), findsOneWidget);
    expect(find.text('Pause'), findsOneWidget);
    expect(find.text('Finish'), findsOneWidget);
    // The coverage percentage is deliberately gone from the HUD entirely.
    expect(find.textContaining('%'), findsNothing);

    // No geometry yet: Close pops immediately, without a discard dialog. The
    // pop follows the event-subscription teardown, whose generator only exits
    // after its pending ~175 ms synthetic tick — so let fake time pass.
    await tester.tap(find.byIcon(Icons.close));
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byType(CaptureScreen), findsNothing);
  });

  testWidgets(
      'iOS: a refused camera request says where to allow it, offers '
      '"Open Settings" and pops back without scanning', (tester) async {
    const captureMethod = MethodChannel('structura/capture');
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(captureMethod, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'requestAccess':
          return <Object?, Object?>{'status': 'denied'};
        case 'openAppSettings':
          return true;
      }
      return null;
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(captureMethod, null);
    });

    await withTargetPlatform(TargetPlatform.iOS, () async {
      await openCapture(tester);
      await tester.pump(); // the native refusal lands
      await tester.pump(); // the snackbar comes up and the screen pops

      // No scan was ever started; the screen went straight back.
      expect(find.byType(CaptureScreen), findsNothing);
      expect(find.text('open'), findsOneWidget);
      final methods = calls.map((c) => c.method).toList();
      expect(methods, ['requestAccess']);
      expect(calls.single.arguments, <Object?, Object?>{'kind': 'camera'});

      // The refusal names the iOS Settings path, and the old vague line
      // is gone.
      expect(
        find.text(
          'Camera access is required to scan. Allow access in '
          'Settings → Privacy → Camera → Structura, then try again.',
        ),
        findsOneWidget,
      );
      expect(find.text('Camera permission is required to scan.'), findsNothing);

      // The action is the shortcut to the app's settings page. Tapped once
      // the snackbar has finished sliding in (a zero-duration pump leaves
      // it below the screen).
      expect(find.text('Open Settings'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      await tester.tap(find.text('Open Settings'));
      await tester.pump();
      expect(calls.map((c) => c.method), ['requestAccess', 'openAppSettings']);

      // The refusal stays long enough to be read and acted on; let it
      // time out so no snackbar timer outlives the test.
      await tester.pump(accessDeniedSnackBarDuration);
      await tester.pumpAndSettle();
      expect(find.text('Open Settings'), findsNothing);
    });
  });

  testWidgets(
      'a refused camera request outside iOS names the Android '
      'permissions page and never consults the native method', (tester) async {
    // The setUp mock grants; this refusal re-answers permission_handler.
    const permissionChannel =
        MethodChannel('flutter.baseflow.com/permissions/methods');
    final captureCalls = <MethodCall>[];
    const captureMethod = MethodChannel('structura/capture');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(captureMethod, (call) async {
      captureCalls.add(call);
      return null;
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(captureMethod, null);
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(permissionChannel, (call) async {
      if (call.method != 'requestPermissions') return null;
      final requested = call.arguments! as List<Object?>;
      return <Object?, Object?>{for (final value in requested) value: 0};
    });

    await openCapture(tester);
    await tester.pump(); // the refusal lands
    await tester.pump(); // the snackbar comes up and the screen pops

    expect(find.byType(CaptureScreen), findsNothing);
    expect(
      find.text(
        'Camera access is required to scan. Allow access in '
        'Settings → Apps → Structura → Permissions, then try again.',
      ),
      findsOneWidget,
    );
    expect(find.text('Open Settings'), findsOneWidget);
    expect(
      captureCalls.where((c) => c.method == 'requestAccess'),
      isEmpty,
    );

    await tester.pump(accessDeniedSnackBarDuration);
    await tester.pumpAndSettle();
  });

  testWidgets(
      'iOS: the camera surface is the native `structura/ar_view` UiKitView — '
      'the same view type Android embeds, never the placeholder',
      (tester) async {
    await withTargetPlatform(TargetPlatform.iOS, () async {
      // Same simulate-mode flow as above; the setUp's `flutter/platform_views`
      // mock answers the 'create' call the UiKitView makes (both platform
      // view kinds speak the same method), so the real widget builds.
      await pumpRecording(tester);

      expect(find.byType(UiKitView), findsOneWidget);
      // No hybrid-composition Android surface, no honest fallback either.
      expect(find.byType(AndroidViewSurface), findsNothing);
      expect(find.text('AR depth view\n(native plugin surface)'), findsNothing);

      // Close before the test ends: the one-second elapsed ticker must be
      // cancelled with the screen, or the binding's no-pending-timers
      // invariant fails (same discipline as the simulate HUD test above).
      await tester.tap(find.byIcon(Icons.close));
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byType(CaptureScreen), findsNothing);
    });
  });

  testWidgets(
      'the inline chooser (no preset) offers Room, Object and Outdoor; '
      'picking Outdoor shows its real settings and starts an outdoor scan',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        // Worst-case layout: narrow screen, 1.6× text scale — the three
        // options must wrap, never clip.
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: const TextScaler.linear(1.6)),
          child: child!,
        ),
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: FilledButton(
                onPressed: () => Navigator.of(context).push(
                  PageRouteBuilder<dynamic>(
                    pageBuilder: (_, __, ___) =>
                        const CaptureScreen(), // NO preset → chooser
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
    await tester.pump(); // permission granted → chooser dispatch
    // The permission round trip lands through the real event loop, same as
    // pumpRecording: alternate windows and pumps until the chooser is up.
    for (var attempt = 0;
        attempt < 8 && find.text('What are you scanning?').evaluate().isEmpty;
        attempt++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
    expect(find.text('Room'), findsOneWidget);
    expect(find.text('Object'), findsOneWidget);
    expect(find.text('Outdoor'), findsOneWidget);

    // Outdoor's caption names its honest settings, not Room's or Object's.
    await tester.tap(find.text('Outdoor'));
    await tester.pumpAndSettle();
    expect(find.textContaining('50 mm voxels'), findsOneWidget);
    expect(find.textContaining('up to 2.5 m'), findsNothing);

    // Starting from the Outdoor selection reaches recording (simulate mode).
    // At this surface size and text scale the chooser card scrolls — bring
    // the start control into view first.
    await tester.ensureVisible(find.text('Start scanning'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Start scanning'));
    for (var attempt = 0;
        attempt < 8 && find.text('Recording').evaluate().isEmpty;
        attempt++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
    expect(find.text('Recording'), findsOneWidget);
    expect(find.text('What are you scanning?'), findsNothing);

    // Close before the test ends: the one-second elapsed ticker must be
    // cancelled with the screen, or the binding's no-pending-timers
    // invariant fails. Zero geometry → Close pops without a dialog; the pop
    // follows the event teardown's pending synthetic tick, so let fake time
    // pass.
    await tester.tap(find.byIcon(Icons.close));
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byType(CaptureScreen), findsNothing);
  });

  testWidgets('pause freezes the elapsed clock; resume restarts it',
      (tester) async {
    await pumpRecording(tester);

    // The stabilising window (1.5 s) runs first: the elapsed clock stays at
    // 0:00 until tracking has held continuously, then starts from zero.
    await tester.pump(const Duration(milliseconds: 1600));
    expect(find.text('0:00'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('0:01'), findsOneWidget);

    await tester.tap(find.text('Pause'));
    await tester.pump();
    expect(find.text('Resume'), findsOneWidget);
    expect(find.text('Paused'), findsOneWidget); // chip label
    await tester.pump(const Duration(seconds: 3));
    expect(find.text('0:01'), findsOneWidget); // frozen while paused

    await tester.tap(find.text('Resume'));
    await tester.pump();
    expect(find.text('Pause'), findsOneWidget);
    expect(find.text('Recording'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('0:02'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink()); // dispose the screen
    await tester.pump(const Duration(milliseconds: 200)); // flush stream tick
  });

  /// Drive a NON-simulate capture into the unsaved state: the store root is
  /// an existing FILE (every `ScanStore.save` throws with a real
  /// FileSystemException — no mocks involved), the mocked native channel
  /// answers start/checkpoint/finish like a real plugin (checkpoint hands
  /// back the same realistic wire scan simulate mode produces), and the
  /// mocked event stream delivers one integrated frame so Finish is enabled.
  /// `resume` stays unanswered → the probe reads false → the review (after a
  /// Retry) offers no Continue. Returns without asserting; callers check the
  /// unsaved panel.
  Future<void> pumpUnsavedSaveFailure(WidgetTester tester) async {
    final blocker = File('${tmp.path}/blocker')..createSync();
    ScanStore.setOverrideRoot(Directory(blocker.path));
    CaptureChannel.instance.simulate = false;
    const captureMethod = MethodChannel('structura/capture');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(captureMethod, (call) async {
      switch (call.method) {
        case 'start':
        case 'cancel':
          return null;
        case 'checkpoint':
        case 'finish':
          final raw = SyntheticScan.room();
          return <Object?, Object?>{
            'id': 'unsaved-test',
            'quality': raw.quality.name,
            'mesh': MeshCodec.encodeMesh(raw.mesh),
          };
      }
      return null;
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockStreamHandler(
      const EventChannel('structura/capture/events'),
      MockStreamHandler.inline(
        onListen: (arguments, sink) => sink.success(<Object?, Object?>{
          'vertexCount': 900,
          'integrated': 12,
        }),
      ),
    );
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(captureMethod, null);
    });

    await pumpRecording(tester);
    expect(find.text('900 pts'), findsOneWidget); // the event landed

    await tester.tap(find.text('Finish'));
    await tester.pump(); // finishing phase
    // finish (mocked, immediate) → process on a compute isolate (needs real
    // event-loop windows, like the disk I/O below) → save throws → unsaved.
    for (var attempt = 0;
        attempt < 40 && find.text('Scan could not be saved').evaluate().isEmpty;
        attempt++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
  }

  testWidgets(
      'a failed save shows the explicit unsaved panel and never navigates; '
      'a Retry that saves reaches review', (tester) async {
    await pumpUnsavedSaveFailure(tester);

    // The whole scan sits in an explicit UNSAVED state — not a snackbar
    // followed by navigation.
    expect(find.text('Scan could not be saved'), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);
    expect(find.text('Export'), findsOneWidget);
    expect(find.text('Discard'), findsOneWidget);
    expect(find.byType(CaptureScreen), findsOneWidget);
    expect(find.byType(ReviewScreen), findsNothing);
    expect(find.byType(ViewerScreen), findsNothing);

    // Make the store healthy again and Retry: the scan must reach review,
    // exactly like a first-attempt save would have.
    final good = Directory('${tmp.path}/good')..createSync(recursive: true);
    ScanStore.setOverrideRoot(good);
    await tester.tap(find.text('Retry'));
    for (var attempt = 0;
        attempt < 64 && find.byType(ReviewScreen).evaluate().isEmpty;
        attempt++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
    expect(find.text('Review scan'), findsOneWidget);
    expect(find.text('3D'), findsOneWidget);
    expect(find.text('Report'), findsOneWidget);
    expect(
      File(p.join(good.path, 'unsaved-test', 'scan.json')).existsSync(),
      isTrue, // the Retry really persisted the scan
    );
  });

  testWidgets(
      'Export on the unsaved panel opens the format sheet over the '
      'in-memory scan', (tester) async {
    await pumpUnsavedSaveFailure(tester);
    expect(find.text('Scan could not be saved'), findsOneWidget);

    await tester.tap(find.text('Export'));
    await tester.pumpAndSettle();
    expect(find.text('Export unsaved scan to…'), findsOneWidget);
    expect(find.text('PLY (point cloud / MeshLab)'), findsOneWidget);
    expect(find.text('GLB (web, single file)'), findsOneWidget);

    // Close the sheet without exporting (the share sheet itself needs a
    // platform channel no test host answers): the unsaved state must remain.
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    expect(find.text('Export unsaved scan to…'), findsNothing);
    expect(find.text('Scan could not be saved'), findsOneWidget);
  });

  testWidgets('Discard on the unsaved panel confirms and pops without saving',
      (tester) async {
    await pumpUnsavedSaveFailure(tester);

    // Point the store at a healthy root: a save WOULD succeed now, and the
    // discard path must still not write anything.
    final good = Directory('${tmp.path}/good')..createSync(recursive: true);
    ScanStore.setOverrideRoot(good);

    await tester.tap(find.text('Discard'));
    await tester.pumpAndSettle();
    expect(find.text('Discard unsaved scan?'), findsOneWidget);

    // Keep scan → the unsaved state stays on screen.
    await tester.tap(find.text('Keep scan'));
    await tester.pumpAndSettle();
    expect(find.text('Scan could not be saved'), findsOneWidget);

    // Open the dialog again; its Discard (not the panel's) confirms → pops
    // back, nothing saved. The discard now also cleans up any half-written
    // scan directory (real disk I/O), so — like every disk-bound wait in
    // this file — alternate event-loop windows and pumps until the pop.
    await tester.tap(find.text('Discard'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text('Discard'),
      ),
    );
    for (var i = 0;
        i < 40 && find.byType(CaptureScreen).evaluate().isNotEmpty;
        i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
    expect(find.byType(CaptureScreen), findsNothing);
    expect(find.text('open'), findsOneWidget); // back at the base route
    expect(good.listSync(), isEmpty); // nothing was persisted
  });

  testWidgets(
      'simulate finish opens the review screen (not the viewer); Done '
      'returns to the library', (tester) async {
    await pumpRecording(tester);
    await tester.pump(
      const Duration(milliseconds: 200),
    ); // one synthetic tick → geometry

    await tester.tap(find.text('Finish'));
    await tester.pump(); // finishing phase
    // `_finish` first awaits the event-subscription teardown, whose
    // generator is suspended on its pending ~175 ms synthetic tick — only
    // fake-time advance can complete it.
    await tester.pump(const Duration(milliseconds: 200));
    // Simulated scans never save — review opens directly. Processing runs
    // on a compute isolate, so alternate real event-loop windows and pumps.
    for (var attempt = 0;
        attempt < 40 && find.byType(ReviewScreen).evaluate().isEmpty;
        attempt++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
    expect(find.text('Review scan'), findsOneWidget);
    expect(find.text('3D'), findsOneWidget);
    expect(find.text('Report'), findsOneWidget);
    expect(find.byType(ViewerScreen), findsNothing);

    // The simulate flow is UNCHANGED by the checkpoint feature: resume()
    // answers false in simulate mode, so the review offers no "Continue
    // scanning" action and no checkpoint line at all.
    expect(find.text('Continue scanning'), findsNothing);
    expect(
      find.text('The camera stays on until you choose Done or Discard.'),
      findsNothing,
    );

    // Done closes review, then the capture route itself — the library is
    // back, having received a plain done result. (Two "Done" texts are up:
    // the review button and the capture screen's finished processing stage
    // label underneath — tap the review's.)
    await tester.tap(
      find.descendant(
        of: find.byType(ReviewScreen),
        matching: find.text('Done'),
      ),
    );
    await tester.pump(); // review pop begins
    await tester.pump(const Duration(milliseconds: 600)); // both pops finish
    expect(find.byType(ReviewScreen), findsNothing);
    expect(find.byType(CaptureScreen), findsNothing);
    expect(find.text('open'), findsOneWidget);

    // Simulated scans never persist — exactly as before the checkpoint
    // feature. (The mocked real-channel test below is where "the continued
    // scan replaces the checkpoint" is proven against the real ScanStore.)
    await tester.runAsync(() async {
      expect(await ScanStore.list(), isEmpty);
    });
  });

  /// Real-time wait helper: alternate real event-loop windows with pumped
  /// frames until [condition] holds — processing runs on a compute isolate
  /// and saves do real disk I/O, and neither completes while the fake-clock
  /// test loop owns the event loop (same pattern as pumpRecording).
  Future<void> pumpUntil(WidgetTester tester, bool Function() condition) async {
    for (var attempt = 0; attempt < 80 && !condition(); attempt++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
  }

  /// Mocks the real (non-simulate) capture plugin for checkpoint-flow tests:
  /// flips simulate OFF, makes start/pause/cancel no-ops, `checkpoint` /
  /// `finish` hand back the same realistic wire scan simulate produces (id
  /// `cp-first` on the first checkpoint, `cp-second` afterwards), `resume`
  /// answers true — a live checkpoint session — and the event channel
  /// delivers one integrated frame per subscription, so Finish is enabled
  /// right after start and again after a continue. Every call is counted in
  /// the returned map so tests can assert exactly which channel methods ran;
  /// the arguments of every `resume` land in [resumeArgs] when given, and
  /// the arguments of `start` in [startArgs] when given (the recording
  /// tests read the session's `recordDir` from there). [finishRecordingPath]
  /// is returned as the closing `finish`'s `recordingPath` — a checkpoint
  /// never carries one, exactly like the native writer. [resumeAnswers]
  /// overrides the always-true probe: answers are consumed in order, the
  /// last one sticks (a probe sequence the background-death tests need —
  /// live at the checkpoint, gone after the app was backgrounded).
  Map<String, int> mockRealCheckpointChannel({
    List<Map<Object?, Object?>>? resumeArgs,
    List<Map<Object?, Object?>>? startArgs,
    String? finishRecordingPath,
    List<bool>? resumeAnswers,
    bool checkpointNotImplemented = false,
    String? checkpointDiagnostics,
    String? finishDiagnostics,
  }) {
    CaptureChannel.instance.simulate = false;
    final calls = <String, int>{
      'start': 0,
      'checkpoint': 0,
      'resume': 0,
      'finish': 0,
      'cancel': 0,
    };
    const captureMethod = MethodChannel('structura/capture');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(captureMethod, (call) async {
      calls[call.method] = (calls[call.method] ?? 0) + 1;
      switch (call.method) {
        case 'start':
          startArgs?.add(call.arguments! as Map<Object?, Object?>);
        case 'checkpoint':
        case 'finish':
          if (call.method == 'checkpoint' && checkpointNotImplemented) {
            throw MissingPluginException();
          }
          final raw = SyntheticScan.room();
          return <Object?, Object?>{
            'id': calls['checkpoint'] == 1 ? 'cp-first' : 'cp-second',
            'quality': raw.quality.name,
            'mesh': MeshCodec.encodeMesh(raw.mesh),
            if (call.method == 'checkpoint' && checkpointDiagnostics != null)
              'diagnostics': checkpointDiagnostics,
            if (call.method == 'finish' && finishDiagnostics != null)
              'diagnostics': finishDiagnostics,
            // Only the CLOSING finish produces the closed recording's path.
            if (call.method == 'finish' && finishRecordingPath != null)
              'recordingPath': finishRecordingPath,
          };
        case 'resume':
          resumeArgs?.add(call.arguments! as Map<Object?, Object?>);
          if (checkpointNotImplemented) return false;
          if (resumeAnswers != null && resumeAnswers.isNotEmpty) {
            return resumeAnswers.removeAt(0);
          }
          return true;
      }
      return null;
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockStreamHandler(
      const EventChannel('structura/capture/events'),
      MockStreamHandler.inline(
        onListen: (arguments, sink) => sink.success(<Object?, Object?>{
          'vertexCount': 900,
          'integrated': 12,
        }),
      ),
    );
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(captureMethod, null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockStreamHandler(
        const EventChannel('structura/capture/events'),
        null,
      );
    });
    return calls;
  }

  testWidgets(
      'continue scanning returns to recording on the SAME session (no new '
      'start) and the next checkpoint replaces the saved scan; Done '
      'finalizes exactly once', (tester) async {
    final calls = mockRealCheckpointChannel();
    await pumpRecording(tester);
    expect(find.text('900 pts'), findsOneWidget); // the event landed
    expect(calls['start'], 1);

    // Finish #1 → checkpoint #1 → auto-saved and reviewed, with the honest
    // Continue offer (resume() answered true).
    await tester.tap(find.text('Finish'));
    await tester.pump(); // finishing phase
    await tester.pump(const Duration(milliseconds: 200)); // flush teardown
    await pumpUntil(
      tester,
      () => find.byType(ReviewScreen).evaluate().isNotEmpty,
    );
    expect(find.text('Review scan'), findsOneWidget);
    expect(find.text('Continue scanning'), findsOneWidget);
    expect(
      find.text('The camera stays on until you choose Done or Discard.'),
      findsOneWidget,
    );
    await tester.runAsync(() async {
      expect(await ScanStore.list(), hasLength(1)); // auto-saved checkpoint
    });

    // Continue → back to recording on the SAME session.
    await tester.tap(find.text('Continue scanning'));
    await tester.pump(); // review pop begins
    await tester.pump(const Duration(milliseconds: 600)); // pop finishes
    expect(find.byType(ReviewScreen), findsNothing);
    expect(find.text('Recording'), findsOneWidget); // chip — not re-starting
    expect(find.text('900 pts'), findsOneWidget); // live metrics survive
    expect(find.text('Pause'), findsOneWidget);
    expect(calls['start'], 1); // NO new start generation

    // Finish #2 → checkpoint #2: the saved scan is REPLACED, not duplicated.
    await tester.tap(find.text('Finish'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await pumpUntil(
      tester,
      () => find.byType(ReviewScreen).evaluate().isNotEmpty,
    );
    expect(find.text('Continue scanning'), findsOneWidget);
    await tester.runAsync(() async {
      final scans = await ScanStore.list();
      expect(scans, hasLength(1)); // one library entry, not two
      expect(scans.single.id, 'cp-first'); // the FIRST checkpoint's id reused
    });
    expect(
      File(p.join(tmp.path, 'cp-second')).existsSync(),
      isFalse, // no second directory was ever created
    );
    expect(calls['checkpoint'], 2);
    expect(calls['resume'], 3); // after each checkpoint + the continue re-probe

    // Done → native finish finalizes ONCE, then the library.
    await tester.tap(
      find.descendant(
        of: find.byType(ReviewScreen),
        matching: find.text('Done'),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byType(ReviewScreen), findsNothing);
    expect(find.byType(CaptureScreen), findsNothing);
    expect(find.text('open'), findsOneWidget);
    expect(calls['start'], 1);
    expect(calls['finish'], 1); // the finalization, exactly once
    expect(calls['cancel'], 0); // nothing was discarded
  });

  testWidgets(
      'REGRESSION: checkpoint → Done links the closed recording to the '
      'already-saved scan, so deleting the scan deletes the recording',
      (tester) async {
    // Sync creation: real async I/O in a widget-test body only progresses
    // inside tester.runAsync (see pumpRecording), and an un-awaited real
    // future here would hang the test forever.
    final docs = Directory.systemTemp.createTempSync('structura-rec-docs');
    addTearDown(() => docs.deleteSync(recursive: true));
    // The closed recording the finish will report. It exists only because
    // the native writer renamed its `.partial` into it — here the test
    // stands in for the native side by creating the file up front.
    final recordingPath = p.join(docs.path, 'recordings', '42', 'frames.str1');
    File(recordingPath)
      ..createSync(recursive: true)
      ..writeAsBytesSync([1, 2, 3]);
    const openDiagnostics =
        '{"recording":{"framesWritten":10,"bytesWritten":100,'
        '"complete":true}}';
    const closedDiagnostics =
        '{"recording":{"framesWritten":20,"bytesWritten":204,'
        '"appendFailures":0,"closeFailures":0,"complete":true}}';
    final calls = mockRealCheckpointChannel(
      finishRecordingPath: recordingPath,
      checkpointDiagnostics: openDiagnostics,
      finishDiagnostics: closedDiagnostics,
    );
    await pumpRecording(
      tester,
      preset: const CapturePreset(mode: CaptureMode.room, record: true),
      documentsDirectoryProvider: () async => docs,
    );

    // Checkpoint #1 → saved with NO recording path (a checkpoint result
    // never carries one — the recording is still an open `.partial`).
    await tester.tap(find.text('Finish'));
    await tester.pump(); // finishing phase
    await tester.pump(const Duration(milliseconds: 200)); // flush teardown
    await pumpUntil(
      tester,
      () => find.byType(ReviewScreen).evaluate().isNotEmpty,
    );
    await tester.runAsync(() async {
      final saved = await ScanStore.load('cp-first');
      expect(saved.recordingPath, isNull);
      expect(saved.diagnosticsJson, openDiagnostics);
      expect(
        File(p.join(tmp.path, 'cp-first', 'recording.json')).existsSync(),
        isFalse,
      );
    });
    // Android's existing checkpoint/Continue behaviour is unchanged.
    expect(calls['checkpoint'], 1);
    expect(calls['finish'], 0);
    expect(find.text('Continue scanning'), findsOneWidget);

    // Done → the closing finish, then the recording is attached to the
    // already-saved scan — the exact linkage save() writes.
    await tester.tap(
      find.descendant(
        of: find.byType(ReviewScreen),
        matching: find.text('Done'),
      ),
    );
    for (var i = 0; i < 80 && find.text('open').evaluate().isEmpty; i++) {
      // The attach does real disk I/O between the finish and the pop, so
      // alternate real windows with pumped (fake) frame time for the pops.
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.byType(ReviewScreen), findsNothing);
    expect(find.byType(CaptureScreen), findsNothing);
    expect(find.text('open'), findsOneWidget);
    expect(calls['finish'], 1);
    expect(calls['cancel'], 0); // Done never cancels

    await tester.runAsync(() async {
      final loaded = await ScanStore.load('cp-first');
      expect(loaded.recordingPath, recordingPath);
      expect(loaded.diagnosticsJson, closedDiagnostics);
      expect(
        File(p.join(tmp.path, 'cp-first', 'recording.json')).existsSync(),
        isTrue,
      );

      // The retention policy now reaches the recording: deleting the scan
      // deletes the closed recording with it (the P2 leak: full-colour
      // frames stayed on the phone forever).
      await ScanStore.delete('cp-first');
      expect(
        Directory(p.join(docs.path, 'recordings', '42')).existsSync(),
        isFalse,
      );
      expect(Directory(p.join(tmp.path, 'cp-first')).existsSync(), isFalse);
    });
  });

  testWidgets(
      'iOS recording save uses the finish fallback, links the session file '
      'with closed counters, and Done does not finish twice', (tester) async {
    await withTargetPlatform(TargetPlatform.iOS, () async {
      final docs = Directory.systemTemp.createTempSync('structura-rec-docs');
      addTearDown(() => docs.deleteSync(recursive: true));
      final startArgs = <Map<Object?, Object?>>[];
      const closedDiagnostics =
          '{"recording":{"framesWritten":20,"bytesWritten":204,'
          '"appendFailures":0,"closeFailures":0,"complete":true}}';
      final calls = mockRealCheckpointChannel(
        startArgs: startArgs,
        checkpointNotImplemented: true,
        finishDiagnostics: closedDiagnostics,
        // Deliberately no finishRecordingPath: Dart must use the recordDir it
        // gave this session when an older iOS plugin omits the result key.
      );
      await pumpRecording(
        tester,
        preset: const CapturePreset(mode: CaptureMode.room, record: true),
        documentsDirectoryProvider: () async => docs,
      );
      final recordDir = startArgs.single['recordDir']! as String;
      final recordingPath = p.join(recordDir, 'frames.str1');
      File(recordingPath)
        ..createSync(recursive: true)
        ..writeAsBytesSync([1, 2, 3]);

      await tester.tap(find.text('Finish'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await pumpUntil(
        tester,
        () => find.byType(ReviewScreen).evaluate().isNotEmpty,
      );

      expect(calls['checkpoint'], 1);
      expect(calls['finish'], 1); // the fallback closed it BEFORE the save
      expect(find.text('Continue scanning'), findsNothing);
      await tester.runAsync(() async {
        final saved = await ScanStore.load('cp-first');
        expect(saved.recordingPath, recordingPath);
        expect(saved.diagnosticsJson, closedDiagnostics);
        expect(File(recordingPath).existsSync(), isTrue);
        // Cleanup after the save cannot remove the recording the scan needs.
        await ScanStore.deleteOrphanRecording(recordingPath);
        expect(File(recordingPath).existsSync(), isTrue);
      });

      // MaterialApp uses an iOS slide for the review route; let it finish so
      // Done is on-screen (the Android tests' immediate tap needs no such wait).
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(
        find.descendant(
          of: find.byType(ReviewScreen),
          matching: find.text('Done'),
        ),
      );
      for (var i = 0; i < 40 && find.text('open').evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(find.text('open'), findsOneWidget);
      expect(calls['finish'], 1); // no second finish on the closed session
      expect(calls['cancel'], 0);
    });
  });

  testWidgets('iOS never saves a requested recording as an open partial',
      (tester) async {
    await withTargetPlatform(TargetPlatform.iOS, () async {
      final docs = Directory.systemTemp.createTempSync('structura-rec-docs');
      addTearDown(() => docs.deleteSync(recursive: true));
      final startArgs = <Map<Object?, Object?>>[];
      mockRealCheckpointChannel(
        startArgs: startArgs,
        checkpointNotImplemented: true,
      );
      await pumpRecording(
        tester,
        preset: const CapturePreset(mode: CaptureMode.room, record: true),
        documentsDirectoryProvider: () async => docs,
      );
      final recordDir = startArgs.single['recordDir']! as String;
      Directory(recordDir).createSync(recursive: true);
      File(p.join(recordDir, 'frames.str1.partial'))
          .writeAsBytesSync([1, 2, 3]);

      await tester.tap(find.text('Finish'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await pumpUntil(
        tester,
        () => find.textContaining('Frame recording did not close')
            .evaluate()
            .isNotEmpty,
      );

      expect(find.byType(ReviewScreen), findsNothing);
      await tester.runAsync(() async {
        expect(await ScanStore.list(), isEmpty);
        expect(File(p.join(recordDir, 'frames.str1')).existsSync(), isFalse);
      });
    });
  });

  testWidgets(
      'REGRESSION: checkpoint → Discard (review) removes the session '
      'recording folder no saved scan links anymore', (tester) async {
    // Sync creation: real async I/O in a widget-test body only progresses
    // inside tester.runAsync (see pumpRecording), and an un-awaited real
    // future here would hang the test forever.
    final docs = Directory.systemTemp.createTempSync('structura-rec-docs');
    addTearDown(() => docs.deleteSync(recursive: true));
    final startArgs = <Map<Object?, Object?>>[];
    final calls = mockRealCheckpointChannel(startArgs: startArgs);
    await pumpRecording(
      tester,
      preset: const CapturePreset(mode: CaptureMode.room, record: true),
      documentsDirectoryProvider: () async => docs,
    );
    // The session's recording directory comes straight from the start
    // arguments; mid-session the native writer holds an open `.partial`
    // there (a checkpoint deliberately never closes it). The mock native
    // never creates the directory — the test stands in for it.
    final recordDir = startArgs.single['recordDir']! as String;
    Directory(recordDir).createSync(recursive: true);
    File(p.join(recordDir, 'frames.str1.partial')).writeAsBytesSync([1, 2, 3]);

    // Checkpoint #1 → saved and reviewed.
    await tester.tap(find.text('Finish'));
    await tester.pump(); // finishing phase
    await tester.pump(const Duration(milliseconds: 200)); // flush teardown
    await pumpUntil(
      tester,
      () => find.byType(ReviewScreen).evaluate().isNotEmpty,
    );
    await tester.runAsync(() async {
      expect(await ScanStore.list(), hasLength(1));
    });

    // Discard in the review: confirm, the review deletes the saved scan.
    // The review's discard control is an icon button (label only in the
    // tooltip/semantics).
    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pump(); // confirmation dialog appears
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text('Discard'),
      ),
    );
    for (var i = 0;
        i < 80 &&
            (find.byType(ReviewScreen).evaluate().isNotEmpty ||
                find.byType(CaptureScreen).evaluate().isNotEmpty);
        i++) {
      // The delete + cancel + recording cleanup do real disk I/O between
      // the pops; alternate real windows with pumped (fake) frame time.
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.byType(ReviewScreen), findsNothing);
    expect(find.byType(CaptureScreen), findsNothing);
    expect(find.text('open'), findsOneWidget);
    expect(calls['cancel'], 1); // the discard closed the native session

    // The saved checkpoint scan is gone (the review deleted it), and the
    // session's recording folder is gone with it (the P1 leak: the
    // `.partial` sat under recordings/<ts>/ forever as an incomplete
    // entry).
    await tester.runAsync(() async {
      expect(await ScanStore.list(), isEmpty);
      expect(Directory(recordDir).existsSync(), isFalse);
    });
  });

  testWidgets(
      'REGRESSION: a continued session that died in the background — '
      'Continue scanning tapped after the app returns — removes the session '
      'recording folder no scan links', (tester) async {
    // Sync creation: real async I/O in a widget-test body only progresses
    // inside tester.runAsync (see pumpRecording), and an un-awaited real
    // future here would hang the test forever.
    final docs = Directory.systemTemp.createTempSync('structura-rec-docs');
    addTearDown(() => docs.deleteSync(recursive: true));
    final startArgs = <Map<Object?, Object?>>[];
    // The probe is honest at the checkpoint (the Continue offer shows) and
    // dead on the review's re-probe: the app was backgrounded in between
    // and the native session died with the backgrounding.
    final calls = mockRealCheckpointChannel(
      startArgs: startArgs,
      resumeAnswers: [true, false],
    );
    await pumpRecording(
      tester,
      preset: const CapturePreset(mode: CaptureMode.room, record: true),
      documentsDirectoryProvider: () async => docs,
    );
    // The session's recording directory comes straight from the start
    // arguments; mid-session the native writer holds an open `.partial`
    // there (a checkpoint deliberately never closes it). The mock native
    // never creates the directory — the test stands in for it.
    final recordDir = startArgs.single['recordDir']! as String;
    Directory(recordDir).createSync(recursive: true);
    File(p.join(recordDir, 'frames.str1.partial')).writeAsBytesSync([1, 2, 3]);

    // Checkpoint #1 → saved and reviewed with the honest Continue offer.
    await tester.tap(find.text('Finish'));
    await tester.pump(); // finishing phase
    await tester.pump(const Duration(milliseconds: 200)); // flush teardown
    await pumpUntil(
      tester,
      () => find.byType(ReviewScreen).evaluate().isNotEmpty,
    );
    await tester.runAsync(() async {
      expect(await ScanStore.list(), hasLength(1));
    });

    // The app goes to the background and returns while the review is up.
    // Nothing tears down here: the capture phase is `finishing`, which the
    // lifecycle guard does not cover, so the open `.partial` survives the
    // backgrounding — exactly the path under test.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(find.byType(ReviewScreen), findsOneWidget);
    expect(calls['cancel'], 0); // no cancel ran on the backgrounding

    // Continue scanning: the re-probe answers false — the Dart side treats
    // the session as dead, tells the user, and leaves the capture screen.
    // The recording folder (a never-closed `.partial` linked to no scan)
    // must go with it — and only AFTER the cancel that closes the native
    // writer, so no frame can land in a deleted directory.
    await tester.tap(find.text('Continue scanning'));
    for (var i = 0;
        i < 80 &&
            (find.byType(ReviewScreen).evaluate().isNotEmpty ||
                find.byType(CaptureScreen).evaluate().isNotEmpty);
        i++) {
      // The cancel and the recording cleanup do real disk I/O between the
      // pops; alternate real windows with pumped (fake) frame time.
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.byType(ReviewScreen), findsNothing);
    expect(find.byType(CaptureScreen), findsNothing);
    expect(find.text('open'), findsOneWidget);
    expect(calls['cancel'], 1); // the dead session was closed for good
    expect(
      find.textContaining('The capture session has ended'),
      findsOneWidget,
    );

    // The saved checkpoint scan stands; the session's recording folder is
    // gone (the `.partial` would have sat under recordings/<ts>/ forever
    // as an incomplete entry, linked to no scan).
    await tester.runAsync(() async {
      expect(await ScanStore.list(), hasLength(1));
      expect(Directory(recordDir).existsSync(), isFalse);
    });
  });

  testWidgets(
      'REGRESSION: the same background-death path keeps the session '
      'recording folder while a saved scan links it', (tester) async {
    final docs = Directory.systemTemp.createTempSync('structura-rec-docs');
    addTearDown(() => docs.deleteSync(recursive: true));
    final startArgs = <Map<Object?, Object?>>[];
    final calls = mockRealCheckpointChannel(
      startArgs: startArgs,
      resumeAnswers: [true, false],
    );
    await pumpRecording(
      tester,
      preset: const CapturePreset(mode: CaptureMode.room, record: true),
      documentsDirectoryProvider: () async => docs,
    );
    final recordDir = startArgs.single['recordDir']! as String;
    Directory(recordDir).createSync(recursive: true);
    File(p.join(recordDir, 'frames.str1.partial')).writeAsBytesSync([1, 2, 3]);

    await tester.tap(find.text('Finish'));
    await tester.pump(); // finishing phase
    await tester.pump(const Duration(milliseconds: 200)); // flush teardown
    await pumpUntil(
      tester,
      () => find.byType(ReviewScreen).evaluate().isNotEmpty,
    );

    // A saved scan that LINKS the recording (the state a closing finish
    // leaves behind via attachRecording): the folder must survive the same
    // background-death exit untouched.
    await tester.runAsync(() async {
      File(p.join(tmp.path, 'cp-first', 'recording.json')).writeAsStringSync(
        jsonEncode(<String, String>{
          'recordingPath': p.join(recordDir, 'frames.str1'),
        }),
      );
    });

    // Background + return, then the dead-session Continue: same as above.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await tester.tap(find.text('Continue scanning'));
    for (var i = 0;
        i < 80 &&
            (find.byType(ReviewScreen).evaluate().isNotEmpty ||
                find.byType(CaptureScreen).evaluate().isNotEmpty);
        i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.byType(CaptureScreen), findsNothing);
    // The linkage wins: the scan and its recording stay. (The exit also
    // closed the dead native session on the way — asserted after, since a
    // missing cancel must not mask the linkage verdict.)
    await tester.runAsync(() async {
      expect(await ScanStore.list(), hasLength(1));
      expect(Directory(recordDir).existsSync(), isTrue);
    });
    expect(calls['cancel'], 1);
  });

  testWidgets(
      'the same background-death path with recording OFF leaves nothing to '
      'clean: no recordings directory appears and the scan stands',
      (tester) async {
    final docs = Directory.systemTemp.createTempSync('structura-rec-docs');
    addTearDown(() => docs.deleteSync(recursive: true));
    final calls = mockRealCheckpointChannel(resumeAnswers: [true, false]);
    await pumpRecording(tester); // default preset: record: false
    expect(find.text('900 pts'), findsOneWidget);

    await tester.tap(find.text('Finish'));
    await tester.pump(); // finishing phase
    await tester.pump(const Duration(milliseconds: 200)); // flush teardown
    await pumpUntil(
      tester,
      () => find.byType(ReviewScreen).evaluate().isNotEmpty,
    );

    // Background + return, then the dead-session Continue: the exit (and
    // its cleanup) must change nothing about recordings — there is none.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await tester.tap(find.text('Continue scanning'));
    for (var i = 0;
        i < 80 &&
            (find.byType(ReviewScreen).evaluate().isNotEmpty ||
                find.byType(CaptureScreen).evaluate().isNotEmpty);
        i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.byType(CaptureScreen), findsNothing);
    expect(find.text('open'), findsOneWidget);
    // Recording was OFF: the exit (and its cleanup) changes nothing about
    // recordings — there is no recordings directory at all — while the
    // saved scan stands. (The dead session's close is asserted last: it is
    // part of the same fix, but never masks the recording verdict.)
    await tester.runAsync(() async {
      expect(await ScanStore.list(), hasLength(1));
      expect(Directory(p.join(docs.path, 'recordings')).existsSync(), isFalse);
    });
    expect(calls['cancel'], 1);
  });

  testWidgets(
      'REGRESSION: backgrounding a CONTINUED session (after Continue '
      'scanning) cancels it and removes the recording folder no scan links',
      (tester) async {
    final docs = Directory.systemTemp.createTempSync('structura-rec-docs');
    addTearDown(() => docs.deleteSync(recursive: true));
    final startArgs = <Map<Object?, Object?>>[];
    final calls = mockRealCheckpointChannel(startArgs: startArgs);
    await pumpRecording(
      tester,
      preset: const CapturePreset(mode: CaptureMode.room, record: true),
      documentsDirectoryProvider: () async => docs,
    );
    final recordDir = startArgs.single['recordDir']! as String;
    Directory(recordDir).createSync(recursive: true);
    File(p.join(recordDir, 'frames.str1.partial')).writeAsBytesSync([1, 2, 3]);

    // Checkpoint #1 → review → Continue: back in recording on the SAME
    // session, with the open `.partial` still recording under the hood.
    await tester.tap(find.text('Finish'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await pumpUntil(
      tester,
      () => find.byType(ReviewScreen).evaluate().isNotEmpty,
    );
    await tester.tap(find.text('Continue scanning'));
    await tester.pump(); // review pop begins
    await tester.pump(const Duration(milliseconds: 600)); // pop finishes
    expect(find.byType(ReviewScreen), findsNothing);
    expect(find.text('Recording'), findsOneWidget);

    // The app goes to the background: the lifecycle guard fires `_cancel`
    // (the phase is `recording`). The saved checkpoint scan does NOT link
    // the session's recording — the finalizing finish never ran — so the
    // folder must not survive the exit as an incomplete orphan. The
    // deletion is ordered after the cancel that closes the native writer.
    // While `paused`, the widget test binds no frames (SchedulerBinding
    // disables them), so the teardown gets one real event-loop window and
    // the route finishes leaving only after the RETURN turns frames on.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 25)),
    );
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    for (var i = 0;
        i < 40 && find.byType(CaptureScreen).evaluate().isNotEmpty;
        i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.byType(CaptureScreen), findsNothing);
    expect(find.text('open'), findsOneWidget);
    expect(calls['cancel'], 1);
    expect(calls['finish'], 0);

    await tester.runAsync(() async {
      expect(await ScanStore.list(), hasLength(1)); // the scan stands
      expect(Directory(recordDir).existsSync(), isFalse); // recording gone
    });
  });

  testWidgets(
      'a capture screen disposed while a checkpoint is live closes the '
      'native session (dispose guard)', (tester) async {
    final calls = mockRealCheckpointChannel();
    await pumpRecording(tester);
    expect(find.text('900 pts'), findsOneWidget);

    await tester.tap(find.text('Finish'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await pumpUntil(
      tester,
      () => find.byType(ReviewScreen).evaluate().isNotEmpty,
    );
    expect(find.byType(ReviewScreen), findsOneWidget);
    expect(calls['cancel'], 0);

    // Tearing the whole tree down with the review undecided — the
    // pathological path the review's PopScope normally prevents — must not
    // leak a live native session: dispose cancels, fire-and-forget.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 100));
    expect(calls['cancel'], 1);
  });

  testWidgets(
      'REGRESSION: checkpoint saved → Continue → second checkpoint fails → '
      'Retry starts a FRESH generation — the next saved scan gets a NEW id '
      'and the first checkpoint\'s directory is untouched', (tester) async {
    CaptureChannel.instance.simulate = false;
    final calls = <String, int>{
      'start': 0,
      'checkpoint': 0,
      'resume': 0,
      'finish': 0,
      'cancel': 0,
    };
    const captureMethod = MethodChannel('structura/capture');
    const eventsChannel = EventChannel('structura/capture/events');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(captureMethod, (call) async {
      calls[call.method] = (calls[call.method] ?? 0) + 1;
      switch (call.method) {
        case 'checkpoint':
          // The SECOND checkpoint fails (the native session is torn down),
          // the first and third succeed with DIFFERENT ids.
          if (calls['checkpoint'] == 2) {
            throw PlatformException(code: 'extract-failed', message: 'boom');
          }
          final raw = SyntheticScan.room();
          return <Object?, Object?>{
            'id': calls['checkpoint'] == 1 ? 'cp-first' : 'cp-second',
            'quality': raw.quality.name,
            'mesh': MeshCodec.encodeMesh(raw.mesh),
          };
        case 'resume':
          // Live only while exactly one (successful) checkpoint is the
          // latest state: after the failed second one the session is gone.
          return (calls['checkpoint'] ?? 0) <= 1;
        case 'finish':
          final raw = SyntheticScan.room();
          return <Object?, Object?>{
            'id': 'cp-final',
            'quality': raw.quality.name,
            'mesh': MeshCodec.encodeMesh(raw.mesh),
          };
      }
      return null; // start / cancel succeed
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockStreamHandler(
      eventsChannel,
      MockStreamHandler.inline(
        onListen: (arguments, sink) => sink.success(<Object?, Object?>{
          'vertexCount': 900,
          'integrated': 12,
        }),
      ),
    );
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(captureMethod, null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockStreamHandler(eventsChannel, null);
    });

    await pumpRecording(tester);
    expect(find.text('900 pts'), findsOneWidget);
    expect(calls['start'], 1);

    // Checkpoint #1 → saved as cp-first, reviewed with the Continue offer.
    await tester.tap(find.text('Finish'));
    await tester.pump(); // finishing phase
    await tester.pump(const Duration(milliseconds: 200)); // flush teardown
    await pumpUntil(
      tester,
      () => find.byType(ReviewScreen).evaluate().isNotEmpty,
    );
    expect(find.text('Continue scanning'), findsOneWidget);
    final cpFirstJson = <String>[];
    await tester.runAsync(() async {
      cpFirstJson.add(
        await File(p.join(tmp.path, 'cp-first', 'scan.json')).readAsString(),
      );
      expect(await ScanStore.list(), hasLength(1));
    });

    // Continue → back to recording on the SAME session.
    await tester.tap(find.text('Continue scanning'));
    await tester.pump(); // review pop begins
    await tester.pump(const Duration(milliseconds: 600)); // pop finishes
    expect(find.byType(ReviewScreen), findsNothing);
    expect(find.text('Recording'), findsOneWidget);
    expect(calls['start'], 1); // still no new start generation

    // Checkpoint #2 FAILS → the error panel (the native session is gone).
    await tester.tap(find.text('Finish'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    for (var i = 0;
        i < 40 && find.text('Capture failed').evaluate().isEmpty;
        i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
    expect(find.text('Capture failed'), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);

    // Retry → a fresh generation. The stale checkpoint identity (cp-first)
    // must be cleared here: the resume probe answers false (session gone),
    // so only the identity is dropped — no orphaned session to cancel.
    await tester.tap(find.text('Retry'));
    for (var i = 0;
        i < 16 && find.text('Recording').evaluate().isEmpty;
        i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
    expect(find.text('Recording'), findsOneWidget);
    expect(find.text('900 pts'), findsOneWidget); // a fresh event arrived
    expect(calls['start'], 2); // the fresh generation really restarted
    expect(calls['cancel'], 0); // nothing live was left to cancel

    // Finish #2 → checkpoint #3 → saved under its OWN new id.
    await tester.tap(find.text('Finish'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await pumpUntil(
      tester,
      () => find.byType(ReviewScreen).evaluate().isNotEmpty,
    );
    await tester.runAsync(() async {
      final scans = await ScanStore.list();
      expect(scans.map((s) => s.id).toSet(), {'cp-first', 'cp-second'});
      expect(scans, hasLength(2));
      // The first checkpoint's directory is byte-for-byte untouched: the
      // fresh generation did NOT re-attach cp-first's id and overwrite it.
      expect(
        await File(p.join(tmp.path, 'cp-first', 'scan.json')).readAsString(),
        cpFirstJson.single,
      );
      expect(
        File(p.join(tmp.path, 'cp-second', 'scan.json')).existsSync(),
        isTrue,
      );
    });

    // Done → the finalizing finish runs exactly once; back at the library.
    await tester.tap(
      find.descendant(
        of: find.byType(ReviewScreen),
        matching: find.text('Done'),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byType(ReviewScreen), findsNothing);
    expect(find.byType(CaptureScreen), findsNothing);
    expect(find.text('open'), findsOneWidget);
    expect(calls['finish'], 1);
  });

  testWidgets('a Retry resets the scan-area-full marker and the mini-map',
      (tester) async {
    CaptureChannel.instance.simulate = false;
    final calls = <String, int>{
      'start': 0,
      'checkpoint': 0,
      'resume': 0,
      'finish': 0,
      'cancel': 0,
    };
    const captureMethod = MethodChannel('structura/capture');
    const eventsChannel = EventChannel('structura/capture/events');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(captureMethod, (call) async {
      calls[call.method] = (calls[call.method] ?? 0) + 1;
      if (call.method == 'checkpoint') {
        // Every finish fails (the native session is gone): the error panel
        // with Retry is the screen under test.
        throw PlatformException(code: 'extract-failed', message: 'boom');
      }
      if (call.method == 'resume') return false;
      return null; // start / cancel succeed
    });
    // Only the FIRST session delivers cap + map data; the fresh generation
    // after the Retry deliberately gets a plain event — whatever the screen
    // shows then is what the reset left, not a re-delivery.
    var listens = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockStreamHandler(
      eventsChannel,
      MockStreamHandler.inline(
        onListen: (arguments, sink) {
          listens++;
          sink.success(listens == 1
              ? <Object?, Object?>{
                  'vertexCount': 900,
                  'integrated': 12,
                  'state': 'recording',
                  'voxelFill': 1.0,
                  'voxelCapReached': true,
                  'walkPathXZ': <double>[0, 0, 1.5, 0],
                  'gridExtentMeters': <double>[-1, 0, -1, 2.5, 2, 3],
                }
              : <Object?, Object?>{
                  'vertexCount': 910,
                  'integrated': 12,
                  'state': 'recording',
                },
          );
        },
      ),
    );
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(captureMethod, null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockStreamHandler(eventsChannel, null);
    });

    await pumpRecording(tester);
    // The first session reached the cap and carries map data…
    for (var i = 0;
        i < 16 &&
            find.byKey(const ValueKey('scan_area_full_marker'))
                .evaluate()
                .isEmpty;
        i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
    expect(
      find.byKey(const ValueKey('scan_area_full_marker')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('mini_map')), findsOneWidget);

    // …a failed finish (the native session is gone) puts up the error panel.
    await tester.tap(find.text('Finish'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    for (var i = 0;
        i < 40 && find.text('Capture failed').evaluate().isEmpty;
        i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
    expect(find.text('Capture failed'), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);

    // Retry starts a FRESH generation: the dead session's cap state and
    // walk/extent must never leak into it — the marker and the map stay
    // gone even though the screen is live again.
    await tester.tap(find.text('Retry'));
    for (var i = 0;
        i < 16 && find.text('Recording').evaluate().isEmpty;
        i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
    expect(find.text('Recording'), findsOneWidget);
    expect(find.text('910 pts'), findsOneWidget); // the fresh event arrived
    expect(calls['start'], 2); // the fresh generation really restarted
    expect(
      find.byKey(const ValueKey('scan_area_full_marker')),
      findsNothing,
    );
    expect(find.byKey(const ValueKey('mini_map')), findsNothing);
  });

  testWidgets(
      'a failed finalizing finish (Done) still pops, and the possibly-open '
      'session is cancelled by the dispose guard', (tester) async {
    CaptureChannel.instance.simulate = false;
    final calls = <String, int>{
      'start': 0,
      'checkpoint': 0,
      'resume': 0,
      'finish': 0,
      'cancel': 0,
    };
    const captureMethod = MethodChannel('structura/capture');
    const eventsChannel = EventChannel('structura/capture/events');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(captureMethod, (call) async {
      calls[call.method] = (calls[call.method] ?? 0) + 1;
      switch (call.method) {
        case 'checkpoint':
          final raw = SyntheticScan.room();
          return <Object?, Object?>{
            'id': 'cp-a',
            'quality': raw.quality.name,
            'mesh': MeshCodec.encodeMesh(raw.mesh),
          };
        case 'resume':
          return true; // a live checkpoint session after the saved scan
        case 'finish':
          // The finalization fails — the session may still be open.
          throw PlatformException(code: 'finish-failed', message: 'boom');
      }
      return null;
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockStreamHandler(
      eventsChannel,
      MockStreamHandler.inline(
        onListen: (arguments, sink) => sink.success(<Object?, Object?>{
          'vertexCount': 900,
          'integrated': 12,
        }),
      ),
    );
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(captureMethod, null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockStreamHandler(eventsChannel, null);
    });

    await pumpRecording(tester);
    expect(find.text('900 pts'), findsOneWidget);

    await tester.tap(find.text('Finish'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await pumpUntil(
      tester,
      () => find.byType(ReviewScreen).evaluate().isNotEmpty,
    );

    // Done: finish throws, but the user's choice must still pop — reported
    // by a snackbar, never swallowed.
    await tester.tap(
      find.descendant(
        of: find.byType(ReviewScreen),
        matching: find.text('Done'),
      ),
    );
    for (var i = 0;
        i < 40 &&
            (find.textContaining('Could not close the capture session')
                    .evaluate()
                    .isEmpty ||
                find.text('open').evaluate().isEmpty);
        i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
    expect(
      find.textContaining('Could not close the capture session'),
      findsOneWidget,
    );
    expect(find.byType(CaptureScreen), findsNothing);
    expect(find.text('open'), findsOneWidget);

    // The route popped with the flag still claiming a live session: the
    // dispose guard cancelled the possibly-open native session exactly once.
    for (var i = 0; i < 16 && (calls['cancel'] ?? 0) < 1; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
    expect(calls['cancel'], 1);
  });

  testWidgets(
      'a double tap on Start (chooser) runs exactly one native start — no '
      'distanceWeight key, also after a Retry', (tester) async {
    CaptureChannel.instance.simulate = false;
    final calls = <String, int>{};
    final startArgs = <Map<Object?, Object?>>[];
    const captureMethod = MethodChannel('structura/capture');
    const eventsChannel = EventChannel('structura/capture/events');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(captureMethod, (call) async {
      calls[call.method] = (calls[call.method] ?? 0) + 1;
      switch (call.method) {
        case 'start':
          startArgs.add(call.arguments! as Map<Object?, Object?>);
        case 'pause':
          // The first pause throws → the error panel with Retry, so the
          // retried generation's start arguments can be pinned too.
          throw PlatformException(code: 'pauseFailed', message: 'boom');
        case 'resume':
          return false;
      }
      return null; // cancel succeeds
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockStreamHandler(
      eventsChannel,
      MockStreamHandler.inline(
        onListen: (arguments, sink) => sink.success(<Object?, Object?>{
          'vertexCount': 900,
          'integrated': 12,
        }),
      ),
    );
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(captureMethod, null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockStreamHandler(eventsChannel, null);
    });

    // No preset → the inline chooser with its Start control.
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: FilledButton(
                onPressed: () => Navigator.of(context).push(
                  PageRouteBuilder<dynamic>(
                    pageBuilder: (_, __, ___) => const CaptureScreen(),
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
    await tester.pump(); // permission granted → chooser dispatch
    for (var attempt = 0;
        attempt < 8 && find.text('What are you scanning?').evaluate().isEmpty;
        attempt++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
    expect(find.text('Start scanning'), findsOneWidget);

    // Two rapid taps in the same frame: the re-entrancy guard drops the
    // second start.
    await tester.tap(find.text('Start scanning'));
    await tester.tap(find.text('Start scanning'));
    for (var attempt = 0;
        attempt < 16 && find.text('Recording').evaluate().isEmpty;
        attempt++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
    expect(find.text('Recording'), findsOneWidget);
    expect(calls['start'], 1);

    // A scan started WITHOUT a preset carries no distanceWeight key: the
    // field default is ON (the native default), which sends nothing — the
    // exact wire format of a capture made before the switch existed.
    expect(startArgs.single.containsKey('distanceWeight'), isFalse);

    // The first pause throws → the error panel; Retry starts a fresh
    // generation from the same untouched state: still no distanceWeight key.
    await tester.tap(find.text('Pause'));
    for (var i = 0;
        i < 8 && find.text('Capture failed').evaluate().isEmpty;
        i++) {
      await tester.pump(const Duration(milliseconds: 25));
    }
    expect(find.text('Capture failed'), findsOneWidget);
    await tester.tap(find.text('Retry'));
    for (var i = 0;
        i < 16 && find.text('Recording').evaluate().isEmpty;
        i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
    expect(find.text('Recording'), findsOneWidget);
    expect(calls['start'], 2);
    expect(startArgs.length, 2);
    expect(startArgs.last.containsKey('distanceWeight'), isFalse);

    await tester.pumpWidget(const SizedBox.shrink()); // dispose the screen
    await tester.pump(const Duration(milliseconds: 100)); // flush stream tick
  });

  testWidgets(
      'a double tap on Finish with no geometry opens exactly ONE '
      'empty-finish dialog (Finish is disabled while it is up)',
      (tester) async {
    await pumpRecording(tester); // no geometry yet — the first synthetic
    // event (~175 ms away) has not been pumped.
    expect(find.text('Finish'), findsOneWidget);

    await tester.tap(find.text('Finish'));
    await tester.tap(find.text('Finish'));
    await tester.pump();
    await tester.pump();
    expect(find.text('Nothing has been captured yet'), findsOneWidget);
    expect(find.text('Keep scanning'), findsOneWidget);

    // Keep scanning closes the dialog; the session stays and Finish is
    // re-armed (the flag releases on the dialog's every exit path).
    await tester.tap(find.text('Keep scanning'));
    await tester.pump(const Duration(milliseconds: 400)); // dialog pop
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byType(CaptureScreen), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink()); // dispose the screen
    await tester.pump(const Duration(milliseconds: 200)); // flush stream tick
  });

  testWidgets(
      'a double tap on Finish sends exactly ONE checkpoint',
      (tester) async {
    final calls = mockRealCheckpointChannel();
    await pumpRecording(tester);
    expect(find.text('900 pts'), findsOneWidget); // geometry → Finish is live

    // Two taps with no pump between them: the phase moved to `finishing`
    // but Finish is still on screen until the next build, so the second
    // tap really reaches the same control. The in-flight guard must drop
    // it — one native checkpoint, not two.
    await tester.tap(find.text('Finish'));
    await tester.tap(find.text('Finish'));
    await tester.pump(); // finishing phase
    await tester.pump(const Duration(milliseconds: 200)); // flush teardown
    await pumpUntil(
      tester,
      () => find.byType(ReviewScreen).evaluate().isNotEmpty,
    );
    expect(find.text('Review scan'), findsOneWidget);
    expect(calls['checkpoint'], 1);
    expect(calls['resume'], 1); // the one probe after the one checkpoint
    expect(calls['finish'], 0);

    // The guard is released again: Done closes the session for good.
    await tester.tap(
      find.descendant(
        of: find.byType(ReviewScreen),
        matching: find.text('Done'),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byType(ReviewScreen), findsNothing);
    expect(find.byType(CaptureScreen), findsNothing);
    expect(find.text('open'), findsOneWidget);
    expect(calls['finish'], 1);
  });

  testWidgets(
      'Resume asks native to un-pause the session; the checkpoint probe '
      'does not', (tester) async {
    final resumeArgs = <Map<Object?, Object?>>[];
    mockRealCheckpointChannel(resumeArgs: resumeArgs);
    await pumpRecording(tester);

    // The explicit user Resume.
    await tester.tap(find.text('Pause'));
    await tester.pump();
    expect(find.text('Resume'), findsOneWidget);
    await tester.tap(find.text('Resume'));
    await tester.pump();
    expect(find.text('Recording'), findsOneWidget);
    expect(resumeArgs, [
      {'unpause': true},
    ]);

    // The probe after a saved checkpoint: the same wire method, but a pure
    // probe — it must never un-pause anything.
    await tester.tap(find.text('Finish'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await pumpUntil(
      tester,
      () => find.byType(ReviewScreen).evaluate().isNotEmpty,
    );
    expect(find.text('Continue scanning'), findsOneWidget);
    expect(resumeArgs, [
      {'unpause': true},
      {'unpause': false},
    ]);

    // Close the live checkpoint session (the route's dispose guard would
    // otherwise cancel it fire-and-forget at test end).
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

  testWidgets(
      'system back during a live scan asks before discarding: Keep stays, '
      'Discard cancels the session and leaves',
      (tester) async {
    final calls = mockRealCheckpointChannel();
    await pumpRecording(tester);
    expect(find.text('900 pts'), findsOneWidget); // geometry → ask first

    // The back gesture is intercepted: the same question the Close button
    // asks, in the same words, and nothing is cancelled yet.
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(find.text('Discard scanned geometry?'), findsOneWidget);
    expect(
      find.text('Closing now discards everything captured in this session.'),
      findsOneWidget,
    );
    expect(find.byType(CaptureScreen), findsOneWidget);
    expect(calls['cancel'], 0);

    // Keep scanning: the dialog closes, the scan goes on, nothing cancelled.
    await tester.tap(find.text('Keep scanning'));
    await tester.pump(const Duration(milliseconds: 400)); // dialog pop
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byType(CaptureScreen), findsOneWidget);
    expect(find.text('Recording'), findsOneWidget);
    expect(calls['cancel'], 0);

    // Back again, then confirm: the session is cancelled and the screen
    // is left (the teardown awaits the mocked channel, so alternate
    // event-loop windows and pumps like the other exit paths).
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(find.text('Discard scanned geometry?'), findsOneWidget);
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text('Discard'),
      ),
    );
    for (var i = 0;
        i < 40 && find.byType(CaptureScreen).evaluate().isNotEmpty;
        i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byType(CaptureScreen), findsNothing);
    expect(find.text('open'), findsOneWidget); // back at the library
    expect(calls['cancel'], 1);
    expect(calls['finish'], 0);
  });

  testWidgets(
      'system back after Continue scanning (a live checkpoint session) '
      'keeps the saved checkpoint and cancels the session',
      (tester) async {
    final calls = mockRealCheckpointChannel();
    await pumpRecording(tester);

    // Finish → saved checkpoint → review → Continue: back in the capture
    // screen with the checkpoint session still live behind it.
    await tester.tap(find.text('Finish'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await pumpUntil(
      tester,
      () => find.byType(ReviewScreen).evaluate().isNotEmpty,
    );
    expect(find.text('Continue scanning'), findsOneWidget);
    await tester.tap(find.text('Continue scanning'));
    await tester.pump(); // review pop begins
    await tester.pump(const Duration(milliseconds: 600)); // pop finishes
    expect(find.byType(ReviewScreen), findsNothing);
    expect(find.text('Recording'), findsOneWidget);

    // Back asks the checkpoint variant of the same question.
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(find.text('Discard scanned geometry?'), findsOneWidget);
    expect(
      find.text(
        "Closing now discards this session's new geometry. The saved "
        'checkpoint scan stays in your library.',
      ),
      findsOneWidget,
    );
    expect(calls['cancel'], 0);

    // Confirmed: only the session is cancelled — the saved scan stays.
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text('Discard'),
      ),
    );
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
    expect(calls['cancel'], 1);
    expect(calls['finish'], 0);
    await tester.runAsync(() async {
      expect(await ScanStore.list(), hasLength(1));
    });
  });

  testWidgets(
      'system back on an unsaved scan asks before discarding it: Keep scan '
      'stays, Discard leaves without saving',
      (tester) async {
    await pumpUnsavedSaveFailure(tester);
    expect(find.text('Scan could not be saved'), findsOneWidget);

    // Point the store at a healthy root: a save WOULD succeed now, and the
    // back gesture must still not write anything.
    final good = Directory('${tmp.path}/good')..createSync(recursive: true);
    ScanStore.setOverrideRoot(good);

    // Intercepted: the unsaved scan is never dropped by a back gesture.
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(find.text('Discard unsaved scan?'), findsOneWidget);
    expect(find.byType(CaptureScreen), findsOneWidget);

    // Keep scan: the unsaved state stays on screen.
    await tester.tap(find.text('Keep scan'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('Scan could not be saved'), findsOneWidget);
    expect(find.byType(CaptureScreen), findsOneWidget);

    // Back again, then confirm the discard: the screen is left, nothing
    // saved (real disk I/O on the way out — alternate windows and pumps).
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(find.text('Discard unsaved scan?'), findsOneWidget);
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text('Discard'),
      ),
    );
    for (var i = 0;
        i < 40 && find.byType(CaptureScreen).evaluate().isNotEmpty;
        i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
    expect(find.byType(CaptureScreen), findsNothing);
    expect(find.text('open'), findsOneWidget); // back at the base route
    expect(good.listSync(), isEmpty); // nothing was persisted
  });

  testWidgets(
      'backgrounding with the discard dialog open exits capture entirely — '
      'the dialog must not eat the pop and leave a dead Recording HUD',
      (tester) async {
    final calls = mockRealCheckpointChannel();
    await pumpRecording(tester);
    expect(find.text('900 pts'), findsOneWidget); // geometry → Close confirms

    await tester.tap(find.byIcon(Icons.close));
    await tester.pump(); // the confirmation dialog is pushed
    expect(find.text('Discard scanned geometry?'), findsOneWidget);
    expect(find.byType(CaptureScreen), findsOneWidget);

    // The defect: the lifecycle cancel popped the TOPMOST route — the
    // dialog — leaving the capture screen (a dead "Recording" HUD) up.
    // The exit must pop until the capture route itself is gone. The
    // teardown awaits real platform-channel round trips (subscription +
    // native cancel), so alternate event-loop windows and pumps, like the
    // other mocked-channel paths in this file.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    for (var i = 0;
        i < 16 && find.byType(CaptureScreen).evaluate().isNotEmpty;
        i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byType(CaptureScreen), findsNothing);
    expect(find.text('open'), findsOneWidget); // back at the library
    expect(calls['cancel'], 1); // the native session was still cancelled

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  });

  testWidgets(
      'Retry starts a fresh generation: no compass (and no stale point '
      'count) until a new event arrives', (tester) async {
    CaptureChannel.instance.simulate = false;
    final calls = <String, int>{};
    MockStreamHandlerEventSink? sink;
    const captureMethod = MethodChannel('structura/capture');
    const eventsChannel = EventChannel('structura/capture/events');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(captureMethod, (call) async {
      calls[call.method] = (calls[call.method] ?? 0) + 1;
      switch (call.method) {
        case 'pause':
          // The first pause throws → the error panel with Retry.
          throw PlatformException(code: 'pauseFailed', message: 'boom');
        case 'resume':
          return false;
      }
      return null; // start / cancel succeed
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockStreamHandler(
      eventsChannel,
      MockStreamHandler.inline(onListen: (arguments, events) {
        sink = events;
        // Only the FIRST session delivers coverage; a retried generation
        // shows nothing until genuinely new values arrive.
        if ((calls['start'] ?? 0) == 1) {
          events.success(<Object?, Object?>{
            'vertexCount': 900,
            'integrated': 12,
            'sectorCoverage': List<Object?>.filled(8, 0.5),
            'floorCoverage': 0.5,
            'ceilingCoverage': 0.5,
            'cameraYawDeg': 0.0,
          });
        }
      },),
    );
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(captureMethod, null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockStreamHandler(eventsChannel, null);
    });

    await pumpRecording(tester);
    expect(find.text('900 pts'), findsOneWidget);
    expect(find.byType(CoverageCompass), findsOneWidget); // live coverage

    // Pause → the (mocked) channel throws → the error panel with Retry.
    await tester.tap(find.text('Pause'));
    for (var i = 0;
        i < 8 && find.text('Capture failed').evaluate().isEmpty;
        i++) {
      await tester.pump(const Duration(milliseconds: 25));
    }
    expect(find.text('Capture failed'), findsOneWidget);

    // Retry: a fresh start generation (real-disk geotag check inside, so
    // alternate event-loop windows and pumps, like pumpRecording).
    await tester.tap(find.text('Retry'));
    for (var i = 0;
        i < 16 && find.text('Recording').evaluate().isEmpty;
        i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
    expect(find.text('Recording'), findsOneWidget);
    expect(find.byType(CoverageCompass), findsNothing); // sectors were reset
    expect(find.text('0 pts'), findsOneWidget);

    // A new event WITHOUT coverage: points return, still no compass.
    sink!.success(<Object?, Object?>{'vertexCount': 700, 'integrated': 3});
    await tester.pump();
    expect(find.text('700 pts'), findsOneWidget);
    expect(find.byType(CoverageCompass), findsNothing);

    // Coverage arrives: the compass is back.
    sink!.success(<Object?, Object?>{
      'vertexCount': 700,
      'sectorCoverage': List<Object?>.filled(8, 0.5),
      'floorCoverage': 0.5,
      'ceilingCoverage': 0.5,
      'cameraYawDeg': 0.0,
    });
    await tester.pump();
    expect(find.byType(CoverageCompass), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink()); // dispose the screen
    await tester.pump(const Duration(milliseconds: 100));
  });

  testWidgets(
      'voxel-grid warning: hidden below 0.8, almost-full from 0.85, full '
      'message when the cap is hit — replacing the coverage guidance line',
      (tester) async {
    // Real (non-simulate) channel with a mock: the synthetic event stream
    // never carries voxel keys, and the warning keys may be absent on
    // iOS/older builds anyway — absent keys must simply never warn.
    CaptureChannel.instance.simulate = false;
    MockStreamHandlerEventSink? sink;
    const captureMethod = MethodChannel('structura/capture');
    const eventsChannel = EventChannel('structura/capture/events');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(captureMethod, (call) async {
      switch (call.method) {
        case 'resume':
          return false;
      }
      return null; // start / cancel succeed
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockStreamHandler(
      eventsChannel,
      MockStreamHandler.inline(onListen: (arguments, events) {
        sink = events;
        events.success(<Object?, Object?>{
          'vertexCount': 900,
          'integrated': 12,
          'voxelFill': 0.5, // comfortably below the threshold
        });
      },),
    );
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(captureMethod, null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockStreamHandler(eventsChannel, null);
    });

    await pumpRecording(tester);
    // The event lands through the real event loop (same as every mocked-
    // stream wait in this file): alternate windows and pumps until it does.
    for (var attempt = 0;
        attempt < 16 && find.text('900 pts').evaluate().isEmpty;
        attempt++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
    expect(find.text('900 pts'), findsOneWidget);

    // Let the stabilising window run out (the clock's first 1.5 s): the
    // ordinary recording guidance takes over afterwards. Fake time moves
    // here, so every LATER event must be delivered through real event-loop
    // windows again — the same discipline as the wait above.
    await tester.pump(const Duration(milliseconds: 1600));
    Future<void> deliver() async {
      for (var attempt = 0; attempt < 16; attempt++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
      }
    }

    // Below 0.8: no warning — the normal recording guidance shows.
    expect(find.textContaining('Scan almost full'), findsNothing);
    expect(find.textContaining('Scan is full'), findsNothing);
    expect(
      find.text('Move slowly sideways to cover every surface'),
      findsOneWidget,
    );

    // 0.85: the almost-full warning REPLACES the coverage guidance line —
    // one message at a time.
    sink!.success(<Object?, Object?>{'vertexCount': 900, 'voxelFill': 0.85});
    await deliver();
    expect(find.textContaining('Scan almost full'), findsOneWidget);
    expect(
      find.text('Move slowly sideways to cover every surface'),
      findsNothing,
    );

    // Cap reached: the full message takes over (both conditions hold, one
    // line shows).
    sink!.success(<Object?, Object?>{
      'vertexCount': 900,
      'voxelFill': 1.0,
      'voxelCapReached': true,
    });
    await deliver();
    expect(find.textContaining('Scan is full'), findsOneWidget);
    expect(find.textContaining('Scan almost full'), findsNothing);

    // A later event WITHOUT the voxel keys (an iOS-style event on the same
    // stream) keeps the last known state — the grid cannot un-fill.
    sink!.success(<Object?, Object?>{'vertexCount': 950});
    await deliver();
    expect(find.textContaining('Scan is full'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink()); // dispose the screen
    await tester.pump(const Duration(milliseconds: 200)); // flush stream tick
  });

  test('voxelGridWarning picks exactly one line, or none', () {
    // Pure picker: absent fill and no cap (iOS / older builds) → quiet.
    expect(voxelGridWarning(voxelFill: null, voxelCapReached: false), isNull);
    // Below the threshold → quiet.
    expect(voxelGridWarning(voxelFill: 0.0, voxelCapReached: false), isNull);
    expect(voxelGridWarning(voxelFill: 0.79, voxelCapReached: false), isNull);
    // From 0.8 (inclusive): almost full.
    expect(
      voxelGridWarning(voxelFill: 0.8, voxelCapReached: false),
      'Scan almost full — distant or new areas may be missed. '
      'Finish soon or scan a smaller area.',
    );
    expect(
      voxelGridWarning(voxelFill: 0.85, voxelCapReached: false),
      isNotNull,
    );
    // Cap wins when both hold — one message at a time.
    expect(
      voxelGridWarning(voxelFill: 1.0, voxelCapReached: true),
      'Scan is full — new geometry is no longer being added. '
      'Finish the scan.',
    );
  });

  // ── live object fitting (Phase 2) ─────────────────────────────────────────

  /// One provisional plane object for the fake runner's output.
  PrimitiveObject fakePlane(
    VectorClass cls, {
    Vector3? normal,
    required Vector3 centroid,
  }) {
    final n = (normal ?? Vector3(0, 1, 0)).normalized();
    return PrimitiveObject(
      id: 'live-test-p${cls.name}',
      cls: cls,
      kind: PrimitiveKind.plane,
      normal: n,
      d: n.dot(centroid),
      frame: PrimitiveFrame.fromNormal(n, centroid),
      outline: const [],
      inlierCount: 500,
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

  /// The fake runner's stand-in fit: a floor and two captured walls — the
  /// verdict then says exactly one thing: the ceiling is missing.
  Future<List<PrimitiveObject>> fakeFit(
    LiveFitInput input, {
    PlaneFitOptions? options,
    required double voxelSizeMeters,
  }) async =>
      [
        fakePlane(VectorClass.ground, centroid: Vector3(0, -1, 0)),
        fakePlane(
          VectorClass.wall,
          normal: Vector3(1, 0, 0),
          centroid: Vector3(2, 0, 0),
        ),
        fakePlane(
          VectorClass.wall,
          normal: Vector3(0, 0, 1),
          centroid: Vector3(0, 0, 2),
        ),
      ];

  Uint8List float32Bytes(List<double> values) {
    final bd = ByteData(values.length * 4);
    for (var i = 0; i < values.length; i++) {
      bd.setFloat32(i * 4, values[i], Endian.little);
    }
    return bd.buffer.asUint8List();
  }

  /// A live progress event with the Phase 2 keys (a snapshot of one floor
  /// plane: three XYZ points) plus ordinary coverage values.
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

  /// Mocks the real (non-simulate) capture plugin for live-fit HUD tests:
  /// start arguments are recorded into [startArgs], resume answers false,
  /// and the event channel hands its sink to the test via [onSink].
  /// Registers its own teardowns.
  void mockLiveChannel(
    List<Map<Object?, Object?>> startArgs,
    void Function(MockStreamHandlerEventSink sink) onSink,
  ) {
    CaptureChannel.instance.simulate = false;
    const captureMethod = MethodChannel('structura/capture');
    const eventsChannel = EventChannel('structura/capture/events');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(captureMethod, (call) async {
      if (call.method == 'start') {
        startArgs.add(call.arguments! as Map<Object?, Object?>);
      }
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

  /// Opens the capture screen with a preset + live-fit runner and drives it
  /// to `recording` (same real-disk/permission discipline as
  /// [pumpRecording]). Never pumpAndSettle: timers and the event stream
  /// schedule frames forever.
  Future<void> pumpLiveCapture(
    WidgetTester tester, {
    required CapturePreset preset,
    required LiveFitRunner runner,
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
                      preset: preset,
                      liveFitRunner: runner,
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
      'live fitting on: live events drive fits, the verdict becomes the '
      'guidance line, and Details lists the provisional objects',
      (tester) async {
    final startArgs = <Map<Object?, Object?>>[];
    MockStreamHandlerEventSink? sink;
    mockLiveChannel(startArgs, (events) => sink = events);
    var fits = 0;
    Future<List<PrimitiveObject>> countingFit(
      LiveFitInput input, {
      PlaneFitOptions? options,
      required double voxelSizeMeters,
    }) async {
      fits++;
      return fakeFit(input, voxelSizeMeters: voxelSizeMeters);
    }

    await pumpLiveCapture(
      tester,
      preset: const CapturePreset(
        mode: CaptureMode.room,
        liveVectorize: true,
      ),
      runner: countingFit,
    );

    // Two snapshots ~1 s apart: the first fit arms the verdict, the second
    // repeat lets the guidance stabilizer adopt its sentence.
    sink!.success(liveEvent(1));
    await tester.pump();
    sink!.success(liveEvent(2));
    await tester.pump();
    expect(fits, 2);
    expect(startArgs.single['liveVectorize'], isTrue);

    // The stabilising window runs out before the verdict line leads the HUD.
    await tester.pump(const Duration(milliseconds: 1600));

    // The verdict IS the guidance line (voxel warning absent). The event
    // reports ceiling coverage 0.5 but no ceiling plane has been fitted, so
    // the verdict says the ceiling has not resolved yet.
    expect(
      find.text('The ceiling has not resolved into a plane yet — keep '
          'moving slowly.'),
      findsOneWidget,
    );
    expect(find.textContaining('%'), findsNothing);

    // A repeated liveSeq is a stale snapshot: dropped, not re-fit.
    sink!.success(liveEvent(2));
    await tester.pump();
    expect(fits, 2);

    // Details: the provisional objects summary and the last fit's moment
    // (the detail lines are Text.rich — match rich text too).
    await tester.tap(find.byTooltip('Show details'));
    await tester.pump();
    expect(
      find.textContaining(
        '3 planes fitted live: 1 ground, 2 walls, 0 other',
        findRichText: true,
      ),
      findsOneWidget,
    );
    expect(
      find.textContaining('at 0:00 elapsed', findRichText: true),
      findsOneWidget,
    );

    await tester.pumpWidget(const SizedBox.shrink()); // dispose the screen
    await tester.pump(const Duration(milliseconds: 200)); // flush stream tick
  });

  testWidgets(
      'live fitting off: events carrying live keys are ignored — '
      'no fits, no verdict line, no provisional details; the flag never '
      'reaches the wire', (tester) async {
    final startArgs = <Map<Object?, Object?>>[];
    MockStreamHandlerEventSink? sink;
    mockLiveChannel(startArgs, (events) => sink = events);
    var fits = 0;
    Future<List<PrimitiveObject>> countingFit(
      LiveFitInput input, {
      PlaneFitOptions? options,
      required double voxelSizeMeters,
    }) async {
      fits++;
      return fakeFit(input, voxelSizeMeters: voxelSizeMeters);
    }

    await pumpLiveCapture(
      tester,
      // The SAME events arrive — with the flag off the native side never
      // sends them, and the Dart side must not react either.
      preset: const CapturePreset(mode: CaptureMode.room),
      runner: countingFit,
    );

    sink!.success(liveEvent(1));
    await tester.pump();
    sink!.success(liveEvent(2));
    await tester.pump();

    expect(fits, 0, reason: 'no live fitting without the flag');
    expect(startArgs.single.containsKey('liveVectorize'), isFalse,
        reason: 'flag-off captures keep the exact wire format',);
    expect(find.text('No ceiling captured yet — tilt the phone up.'),
        findsNothing,);
    // The stabilising window runs out first; the ordinary coverage guidance
    // leads instead afterwards (sectors uniform, floor and ceiling covered →
    // the default chip guidance).
    await tester.pump(const Duration(milliseconds: 1600));
    expect(find.text('Move slowly sideways to cover every surface'),
        findsOneWidget,);

    // No provisional-objects lines in Details either.
    await tester.tap(find.byTooltip('Show details'));
    await tester.pump();
    expect(find.textContaining('planes fitted live'), findsNothing);
    expect(find.text('at 0:00 elapsed'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink()); // dispose the screen
    await tester.pump(const Duration(milliseconds: 200)); // flush stream tick
  });

  testWidgets(
      'the far-depth weight ON (the default preset) sends NO '
      'distanceWeight key on start', (tester) async {
    final startArgs = <Map<Object?, Object?>>[];
    mockRealCheckpointChannel(startArgs: startArgs);
    await pumpRecording(tester);

    // ON is the native default: nothing travels, so captures made with the
    // default preset keep the exact wire format of before the switch.
    expect(startArgs.single.containsKey('distanceWeight'), isFalse,
        reason: 'default captures keep the exact wire format',);
  });

  testWidgets(
      'the far-depth weight switched OFF sends distanceWeight: false on '
      'start', (tester) async {
    final startArgs = <Map<Object?, Object?>>[];
    mockRealCheckpointChannel(startArgs: startArgs);
    await pumpRecording(
      tester,
      preset: const CapturePreset(
        mode: CaptureMode.room,
        distanceWeight: false,
      ),
    );

    expect(startArgs.single['distanceWeight'], isFalse);
  });
}

/// Runs [body] with the debug target platform pinned to [platform], ALWAYS
/// restoring the override before the body ends: the test binding checks its
/// "foundation debug variable changed by the test" invariant when the test
/// body returns — before `addTearDown` teardowns run — so the reset has to
/// happen here.
Future<void> withTargetPlatform(
  TargetPlatform platform,
  Future<void> Function() body,
) async {
  debugDefaultTargetPlatformOverride = platform;
  try {
    await body();
  } finally {
    debugDefaultTargetPlatformOverride = null;
  }
}
