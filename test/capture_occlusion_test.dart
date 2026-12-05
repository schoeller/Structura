import 'dart:io';

import 'package:flutter/foundation.dart' show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/capture/capture_channel.dart';
import 'package:structura/capture/capture_preset.dart';
import 'package:structura/storage/scan_store.dart';
import 'package:structura/ui/capture_screen.dart';

/// The "Hide points behind nearer objects (experimental)" switch of the
/// capture screen's Details panel and its plumbing:
///
///  - [CaptureChannel.setPointOcclusion] sends the method name and the
///    boolean `enabled` argument, is a no-op in simulate mode, and swallows
///    [MissingPluginException] (iOS has no implementation) and
///    [PlatformException];
///  - the persisted preference defaults FALSE and round-trips beside the
///    surface-preview and geotag keys it shares the settings file with;
///  - the Details-panel switch exists on Android only, sits under the
///    surface-preview switch, is disabled while that preview is off, and
///    toggling it persists the choice AND calls the channel;
///  - the persisted ON choice is re-sent after start succeeds (the native
///    side re-arms its default OFF at start).
///
/// Driven like capture_screen_preview_test.dart: the REAL (non-simulate)
/// channel with a recording plugin stand-in, permissions and the Android
/// platform view mocked, and the settings file on a temp disk root. Never
/// pumpAndSettle: timers run forever.
void main() {
  const permissionChannel =
      MethodChannel('flutter.baseflow.com/permissions/methods');
  const platformViewsChannel = MethodChannel('flutter/platform_views');
  const captureMethod = MethodChannel('structura/capture');
  const eventsChannel = EventChannel('structura/capture/events');
  late Directory tmp;

  setUp(() {
    ScanStore.setOverrideRoot(
      tmp = Directory.systemTemp.createTempSync('structura-occlusion-test'),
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

  // ── channel contract ──────────────────────────────────────────────────────

  test('sends setPointOcclusion with the boolean enabled argument', () async {
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(captureMethod, (call) async {
      calls.add(call);
      return null;
    });

    await CaptureChannel.instance.setPointOcclusion(true);

    expect(calls, hasLength(1));
    expect(calls.single.method, 'setPointOcclusion');
    expect(calls.single.arguments, <Object?, Object?>{'enabled': true});

    await CaptureChannel.instance.setPointOcclusion(false);
    expect(calls, hasLength(2));
    expect(calls.last.arguments, <Object?, Object?>{'enabled': false});
  });

  test('simulate mode is a no-op: the channel is never invoked', () async {
    CaptureChannel.instance.simulate = true;
    addTearDown(() => CaptureChannel.instance.simulate = false);
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(captureMethod, (call) async {
      calls.add(call);
      return null;
    });

    await CaptureChannel.instance.setPointOcclusion(true);

    expect(calls, isEmpty);
  });

  test('MissingPluginException (iOS) is swallowed', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(captureMethod, (call) async {
      throw MissingPluginException('setPointOcclusion not implemented');
    });

    await CaptureChannel.instance.setPointOcclusion(true);
    // Nothing rethrown: the statement above completing IS the assertion.
  });

  test('PlatformException is swallowed', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(captureMethod, (call) async {
      throw PlatformException(
        code: 'invalid-argument',
        message: 'setPointOcclusion needs a boolean enabled.',
      );
    });

    await CaptureChannel.instance.setPointOcclusion(true);
  });

  // ── the persisted preference ──────────────────────────────────────────────

  test('the persisted preference defaults FALSE and round-trips', () async {
    // Default FALSE: experimental, so nothing turns it on but the user.
    expect(await ScanStore.pointOcclusionEnabled(), isFalse);

    await ScanStore.setPointOcclusionEnabled(true);
    expect(await ScanStore.pointOcclusionEnabled(), isTrue);

    await ScanStore.setPointOcclusionEnabled(false);
    expect(await ScanStore.pointOcclusionEnabled(), isFalse);

    // The keys it shares the settings file with survive untouched.
    await ScanStore.setLiveSurfacePreviewEnabled(false);
    await ScanStore.setGeotagEnabled(true);
    await ScanStore.setPointOcclusionEnabled(true);
    expect(await ScanStore.liveSurfacePreviewEnabled(), isFalse);
    expect(await ScanStore.geotagEnabled(), isTrue);
    expect(await ScanStore.pointOcclusionEnabled(), isTrue);
  });

  test('a corrupt settings file reads as off', () async {
    File('${tmp.path}/settings.json').writeAsStringSync('{not json');
    expect(await ScanStore.pointOcclusionEnabled(), isFalse);
  });

  // ── the Details-panel switch ──────────────────────────────────────────────

  /// Mocks the real capture plugin: every method call is recorded.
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
      MockStreamHandler.inline(onListen: (arguments, events) {}),
    );
  }

  /// Opens the capture screen with a Room preset and drives it to
  /// `recording`. Real I/O replies arrive only inside runAsync windows.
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

  Finder occlusionTile() => find.ancestor(
        of: find.text('Hide points behind nearer objects (experimental)'),
        matching: find.byType(SwitchListTile),
      );

  Finder previewTile() => find.ancestor(
        of: find.text('Show scanned surface in camera view'),
        matching: find.byType(SwitchListTile),
      );

  Iterable<MethodCall> occlusionCalls(List<MethodCall> calls) =>
      calls.where((c) => c.method == 'setPointOcclusion');

  /// Alternates real-event-loop windows and pumps until the settings write
  /// and the channel send of a toggle have landed.
  Future<void> settle(WidgetTester tester, bool Function() done) async {
    for (var attempt = 0; attempt < 20 && !done(); attempt++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
  }

  testWidgets(
      'on Android the switch sits under the preview switch, off by default, '
      'and toggling it persists and calls the channel', (tester) async {
    final calls = <MethodCall>[];
    mockCapture(calls);

    await pumpToRecording(tester);

    // Default OFF: the follow-up send right after start carries false.
    expect(
      occlusionCalls(calls).single.arguments,
      <Object?, Object?>{'enabled': false},
    );

    await tester.tap(find.byTooltip('Show details'));
    await tester.pump();

    expect(occlusionTile(), findsOneWidget);
    expect(tester.widget<SwitchListTile>(occlusionTile()).value, isFalse);
    expect(tester.widget<SwitchListTile>(occlusionTile()).onChanged, isNotNull);
    expect(
      tester.getBottomLeft(previewTile()).dy,
      lessThanOrEqualTo(tester.getTopLeft(occlusionTile()).dy),
      reason: 'the occlusion switch sits directly under the preview switch',
    );

    // Flip it ON: the channel is called AND the choice persists.
    await tester.tap(occlusionTile());
    await settle(
      tester,
      () => occlusionCalls(calls).length >= 2,
    );
    expect(
      occlusionCalls(calls).last.arguments,
      <Object?, Object?>{'enabled': true},
    );
    expect(tester.widget<SwitchListTile>(occlusionTile()).value, isTrue);
    expect(await tester.runAsync(ScanStore.pointOcclusionEnabled), isTrue);

    await tester.pumpWidget(const SizedBox.shrink()); // dispose the screen
    await tester.pump(const Duration(milliseconds: 200)); // flush stream tick
  });

  testWidgets('the switch is disabled while the surface preview is off',
      (tester) async {
    final calls = <MethodCall>[];
    mockCapture(calls);

    await pumpToRecording(tester);

    await tester.tap(find.byTooltip('Show details'));
    await tester.pump();
    // Preview on (default): the occlusion switch is enabled.
    expect(tester.widget<SwitchListTile>(occlusionTile()).onChanged, isNotNull);

    // Preview OFF: the occlusion switch greys out.
    await tester.tap(previewTile());
    await tester.pump();
    expect(tester.widget<SwitchListTile>(previewTile()).value, isFalse);
    expect(tester.widget<SwitchListTile>(occlusionTile()).onChanged, isNull);

    // A tap on the disabled switch sends nothing.
    final before = occlusionCalls(calls).length;
    await tester.tap(occlusionTile(), warnIfMissed: false);
    await settle(tester, () => occlusionCalls(calls).length > before);
    expect(occlusionCalls(calls).length, before);

    // Preview back ON: the occlusion switch is enabled again.
    await tester.tap(previewTile());
    await tester.pump();
    expect(tester.widget<SwitchListTile>(occlusionTile()).onChanged, isNotNull);

    await tester.pumpWidget(const SizedBox.shrink()); // dispose the screen
    await tester.pump(const Duration(milliseconds: 200)); // flush stream tick
  });

  testWidgets('on iOS the switch is not offered', (tester) async {
    final calls = <MethodCall>[];
    mockCapture(calls);

    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    try {
      await pumpToRecording(tester);
      await tester.tap(find.byTooltip('Show details'));
      await tester.pump();

      expect(previewTile(), findsOneWidget);
      expect(occlusionTile(), findsNothing);
      expect(
        find.text('Hide points behind nearer objects (experimental)'),
        findsNothing,
      );
    } finally {
      // Restored before the body ends: the test binding checks its "debug
      // variable changed by the test" invariant when the body returns.
      debugDefaultTargetPlatformOverride = null;
    }

    await tester.pumpWidget(const SizedBox.shrink()); // dispose the screen
    await tester.pump(const Duration(milliseconds: 200)); // flush stream tick
  });

  testWidgets(
      'the persisted ON choice is re-sent after start succeeds '
      '(start first, then setPointOcclusion)', (tester) async {
    final calls = <MethodCall>[];
    mockCapture(calls);

    // The user switched the occlusion on in a previous session: seed the
    // settings file the screen is about to read (synchronous write — the
    // capture screen must see this file from its very first read).
    File('${tmp.path}/settings.json')
        .writeAsStringSync('{"pointOcclusion": true}', flush: true);

    await pumpToRecording(tester);

    final methods = calls.map((c) => c.method).toList();
    expect(methods, contains('start'));
    expect(methods, contains('setPointOcclusion'));
    // The persisted ON choice wins over the native default OFF — and the
    // send lands AFTER start (the start resets the native flag).
    expect(
      methods.indexOf('setPointOcclusion'),
      greaterThan(methods.indexOf('start')),
    );
    expect(
      occlusionCalls(calls).single.arguments,
      <Object?, Object?>{'enabled': true},
    );

    await tester.tap(find.byTooltip('Show details'));
    await tester.pump();
    expect(tester.widget<SwitchListTile>(occlusionTile()).value, isTrue);

    await tester.pumpWidget(const SizedBox.shrink()); // dispose the screen
    await tester.pump(const Duration(milliseconds: 200)); // flush stream tick
  });
}
