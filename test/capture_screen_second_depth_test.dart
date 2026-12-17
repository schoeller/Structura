import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/capture/capture_channel.dart';
import 'package:structura/capture/capture_preset.dart';
import 'package:structura/storage/scan_store.dart';
import 'package:structura/ui/capture_screen.dart';

/// The Details-panel switch "Record the second depth map" (CONTRACT v2 items
/// D-1e / D-2, default OFF): one switch for both platforms — iOS sends
/// `recordSmoothedDepth` to `start`, Android sends `recordFullDepth` — and
/// the choice persists across sessions. It is a START ARGUMENT: the flip
/// never calls a live channel method and takes effect at the NEXT capture.
///
/// Driven exactly like capture_screen_camera_test.dart: real (non-simulate)
/// channel with mocked permissions and platform view, settings on a temp
/// disk root, never pumpAndSettle.
void main() {
  const permissionChannel =
      MethodChannel('flutter.baseflow.com/permissions/methods');
  const platformViewsChannel = MethodChannel('flutter/platform_views');
  const captureMethod = MethodChannel('structura/capture');
  const eventsChannel = EventChannel('structura/capture/events');
  late Directory tmp;

  setUp(() {
    ScanStore.setOverrideRoot(
      tmp = Directory.systemTemp.createTempSync('structura-second-depth-test'),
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
  /// recorded in [calls]; no events are delivered (the tests read the switch
  /// and the start arguments, not the frames).
  void mockCapture(List<MethodCall> calls) {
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
        onListen: (arguments, events) {},
      ),
    );
  }

  /// Opens the capture screen with a Room preset and drives it to
  /// `recording` (the pump loop of capture_screen_camera_test.dart).
  Future<void> pumpToRecording(WidgetTester tester) async {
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
    await tester.pump(); // permission granted → settings read in flight
    // Real I/O replies are event-loop events: alternate runAsync windows and
    // pumps until the Recording chip is up (see capture_screen_camera_test).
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

  Finder secondDepthSwitch() => find.ancestor(
        of: find.text('Record the second depth map'),
        matching: find.byType(SwitchListTile),
      );

  Iterable<MethodCall> startCalls(List<MethodCall> calls) =>
      calls.where((c) => c.method == 'start');

  /// Wraps [body] with the screen disposal and the platform-override reset
  /// (the test binding checks its "debug variable changed by the test"
  /// invariant when the body returns, so the override must be restored in a
  /// `finally` — tearDown runs too late).
  Future<void> withPlatform(
    TargetPlatform platform,
    WidgetTester tester,
    Future<void> Function() body,
  ) async {
    debugDefaultTargetPlatformOverride = platform;
    try {
      await body();
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
    await tester.pumpWidget(const SizedBox.shrink()); // dispose the screen
    await tester.pump(const Duration(milliseconds: 200)); // flush stream tick
  }

  testWidgets(
      'default OFF: the switch is offered, off, and start carries NO '
      'second-depth key (the wire of today)', (tester) async {
    await withPlatform(TargetPlatform.android, tester, () async {
      final calls = <MethodCall>[];
      mockCapture(calls);

      await pumpToRecording(tester);

      await tester.tap(find.byTooltip('Show details'));
      await tester.pump();
      expect(secondDepthSwitch(), findsOneWidget);
      expect(
        tester.widget<SwitchListTile>(secondDepthSwitch()).value,
        isFalse,
      );

      final args = startCalls(calls).single.arguments! as Map<Object?, Object?>;
      expect(args.containsKey('recordFullDepth'), isFalse);
      expect(args.containsKey('recordSmoothedDepth'), isFalse);
    });
  });

  testWidgets(
      'flipping ON persists the choice WITHOUT a live channel call; the '
      "NEXT capture's start carries recordFullDepth (Android)", (tester) async {
    await withPlatform(TargetPlatform.android, tester, () async {
      final calls = <MethodCall>[];
      mockCapture(calls);

      await pumpToRecording(tester);
      await tester.tap(find.byTooltip('Show details'));
      await tester.pump();
      expect(
        tester.widget<SwitchListTile>(secondDepthSwitch()).value,
        isFalse,
      );

      await tester.tap(secondDepthSwitch());
      // Real I/O for the settings write: alternate event-loop windows and
      // pumps until the file says ON.
      for (var attempt = 0;
          attempt < 20 &&
              !(await tester.runAsync(ScanStore.recordSecondDepthEnabled) ??
                  false);
          attempt++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
      }
      expect(
        tester.widget<SwitchListTile>(secondDepthSwitch()).value,
        isTrue,
      );
      expect(await tester.runAsync(ScanStore.recordSecondDepthEnabled), isTrue);

      // NO live channel call: the flip is a start argument only.
      expect(
        calls.where((c) => c.method.startsWith('set')).map((c) => c.method),
        isNot(contains('setRecordSecondDepth')),
      );

      // Tear the screen down and open a NEW capture: the persisted choice
      // now rides start as ANDROID's key.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 200));
      calls.clear();
      mockCapture(calls);
      await pumpToRecording(tester);

      final args = startCalls(calls).single.arguments! as Map<Object?, Object?>;
      expect(args['recordFullDepth'], isTrue);
      expect(args.containsKey('recordSmoothedDepth'), isFalse);
    });
  });

  testWidgets(
      'on iOS the same persisted choice rides start as recordSmoothedDepth',
      (tester) async {
    await withPlatform(TargetPlatform.iOS, tester, () async {
      final calls = <MethodCall>[];
      mockCapture(calls);

      // Switched on in a previous session: seed the settings file the screen
      // reads before anything can start (synchronous write).
      File('${tmp.path}/settings.json')
          .writeAsStringSync('{"recordSecondDepth": true}', flush: true);

      await pumpToRecording(tester);

      final args = startCalls(calls).single.arguments! as Map<Object?, Object?>;
      expect(args['recordSmoothedDepth'], isTrue);
      expect(args.containsKey('recordFullDepth'), isFalse);
    });
  });
}
