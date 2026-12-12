import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/capture/capture_channel.dart';
import 'package:structura/capture/capture_preset.dart';
import 'package:structura/storage/scan_store.dart';
import 'package:structura/ui/capture_screen.dart';

/// Widget tests for the Details-panel switch "Show camera image" (default
/// OFF): toggling it flips the persisted setting AND calls the native channel
/// (`setShowCamera`), the persisted choice is re-sent after every successful
/// start (the native side re-arms its default HIDDEN at start), and the calm
/// hint over the neutral background appears while the camera is hidden and
/// nothing has been measured yet — retiring at the first integrated frame.
///
/// Driven like capture_screen_test.dart's live-fit tests, but with the REAL
/// (non-simulate) channel: permissions and the Android platform view are
/// mocked, the capture plugin is a recording stand-in, and the settings file
/// lives on a temp disk root. Never pumpAndSettle: timers run forever.
void main() {
  const permissionChannel =
      MethodChannel('flutter.baseflow.com/permissions/methods');
  const platformViewsChannel = MethodChannel('flutter/platform_views');
  const captureMethod = MethodChannel('structura/capture');
  const eventsChannel = EventChannel('structura/capture/events');
  final hintFinder = find.text('Point the phone at a surface and move slowly');
  late Directory tmp;

  setUp(() {
    ScanStore.setOverrideRoot(
      tmp = Directory.systemTemp.createTempSync('structura-camera-test'),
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
  /// recorded in [calls]; the event channel hands its sink to [onSink].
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
  /// pumpAndSettle: the elapsed ticker schedules frames forever.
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
    // That check reads settings.json from real disk before capture starts
    // (create + exists (+ read) round trips, thrice now: the preview, the
    // occlusion and the camera-image setting). Real I/O replies are
    // event-loop events: they are only delivered while the REAL event loop
    // runs — i.e. inside runAsync — and the pump right after each window
    // flushes the continuation that issues the next request. Alternate
    // windows and pumps until the Recording chip is up; the cap just keeps a
    // pathologically slow disk honest.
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

  /// The setShowCamera calls recorded so far, in order.
  Iterable<MethodCall> cameraCalls(List<MethodCall> calls) =>
      calls.where((c) => c.method == 'setShowCamera');

  testWidgets(
      'default OFF: the channel is told to hide the camera, the switch is '
      'off and the nothing-measured hint is up', (tester) async {
    final calls = <MethodCall>[];
    mockCapture(calls, (_) {});

    await pumpToRecording(tester);

    // Default OFF: the follow-up send right after start carries false.
    expect(
      cameraCalls(calls).single.arguments,
      <Object?, Object?>{'enabled': false},
    );
    expect(await tester.runAsync(ScanStore.cameraImageEnabled), isFalse);

    // Nothing measured yet (no events in this test): the calm hint sits over
    // the neutral background.
    expect(hintFinder, findsOneWidget);

    // Open Details: the switch is there, and off. (Three switches live in
    // the panel now — pick the camera one by its title.)
    await tester.tap(find.byTooltip('Show details'));
    await tester.pump();
    expect(find.text('Show camera image'), findsOneWidget);
    final switchFinder = find.ancestor(
      of: find.text('Show camera image'),
      matching: find.byType(SwitchListTile),
    );
    expect(switchFinder, findsOneWidget);
    expect(tester.widget<SwitchListTile>(switchFinder).value, isFalse);

    await tester.pumpWidget(const SizedBox.shrink()); // dispose the screen
    await tester.pump(const Duration(milliseconds: 200)); // flush stream tick
  });

  testWidgets(
      'flipping the switch ON calls the channel, persists the choice and '
      'retires the hint', (tester) async {
    final calls = <MethodCall>[];
    mockCapture(calls, (_) {});

    await pumpToRecording(tester);

    await tester.tap(find.byTooltip('Show details'));
    await tester.pump();
    final switchFinder = find.ancestor(
      of: find.text('Show camera image'),
      matching: find.byType(SwitchListTile),
    );
    expect(tester.widget<SwitchListTile>(switchFinder).value, isFalse);

    // Flip it ON: the channel is called immediately AND the choice persists.
    // The handler writes the settings file (real I/O) before calling the
    // channel, so alternate real-event-loop windows and pumps until the
    // second camera send has landed.
    await tester.tap(switchFinder);
    for (var attempt = 0;
        attempt < 20 && cameraCalls(calls).length < 2;
        attempt++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
    expect(
      cameraCalls(calls).last.arguments,
      <Object?, Object?>{'enabled': true},
    );
    expect(tester.widget<SwitchListTile>(switchFinder).value, isTrue);
    expect(await tester.runAsync(ScanStore.cameraImageEnabled), isTrue);

    // Camera shown → no hint, even with nothing measured.
    expect(hintFinder, findsNothing);

    await tester.pumpWidget(const SizedBox.shrink()); // dispose the screen
    await tester.pump(const Duration(milliseconds: 200)); // flush stream tick
  });

  testWidgets(
      'the persisted ON choice is re-sent after start succeeds '
      '(start first, then setShowCamera)', (tester) async {
    final calls = <MethodCall>[];
    mockCapture(calls, (_) {});

    // The user switched the camera image on in a previous session: seed the
    // settings file the screen is about to read (synchronous write — real
    // async I/O in the test body would need a runAsync window, and the
    // capture screen itself must see this file from its very first read).
    File('${tmp.path}/settings.json')
        .writeAsStringSync('{"cameraImage": true}', flush: true);

    await pumpToRecording(tester);

    final methods = calls.map((c) => c.method).toList();
    expect(methods, contains('start'));
    expect(methods, contains('setShowCamera'));
    // The persisted ON choice wins over the native default HIDDEN — and the
    // send lands AFTER start (the start resets the native flag).
    expect(
      methods.indexOf('setShowCamera'),
      greaterThan(methods.indexOf('start')),
    );
    expect(
      cameraCalls(calls).single.arguments,
      <Object?, Object?>{'enabled': true},
    );

    await tester.pumpWidget(const SizedBox.shrink()); // dispose the screen
    await tester.pump(const Duration(milliseconds: 200)); // flush stream tick
  });

  testWidgets(
      'the first integrated frame retires the hint while the camera stays '
      'hidden', (tester) async {
    final calls = <MethodCall>[];
    MockStreamHandlerEventSink? sink;
    mockCapture(calls, (events) => sink = events);

    await pumpToRecording(tester);
    expect(hintFinder, findsOneWidget);

    // One integrated frame with geometry arrives (a plain progress event is
    // enough — only the counters matter here): the surface is measured, the
    // hint steps aside for the real content.
    sink!.success(<Object?, Object?>{'vertexCount': 42, 'integrated': 3});
    await tester.pump();
    expect(hintFinder, findsNothing);

    await tester.pumpWidget(const SizedBox.shrink()); // dispose the screen
    await tester.pump(const Duration(milliseconds: 200)); // flush stream tick
  });
}
