import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/capture/capture_channel.dart';
import 'package:structura/capture/capture_preset.dart';
import 'package:structura/storage/scan_store.dart';
import 'package:structura/ui/capture_screen.dart';

/// Widget tests for the rebuilt capture HUD, driven fully in simulate mode:
/// `CaptureChannel.instance.simulate = true` makes start/pause/resume/cancel
/// no-ops and the event stream synthetic, so no platform plugin is needed.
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
  /// something) with a preset, and drive it to `recording`: permission mock →
  /// preset skips the chooser → simulate start. Never pumpAndSettle here: the
  /// one-second elapsed ticker and the synthetic event stream schedule frames
  /// forever.
  Future<void> pumpRecording(WidgetTester tester) async {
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

  testWidgets('pause freezes the elapsed clock; resume restarts it',
      (tester) async {
    await pumpRecording(tester);

    await tester.pump(const Duration(seconds: 2));
    expect(find.text('0:02'), findsOneWidget);

    await tester.tap(find.text('Pause'));
    await tester.pump();
    expect(find.text('Resume'), findsOneWidget);
    expect(find.text('Paused'), findsOneWidget); // chip label
    await tester.pump(const Duration(seconds: 3));
    expect(find.text('0:02'), findsOneWidget); // frozen while paused

    await tester.tap(find.text('Resume'));
    await tester.pump();
    expect(find.text('Pause'), findsOneWidget);
    expect(find.text('Recording'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('0:03'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink()); // dispose the screen
    await tester.pump(const Duration(milliseconds: 200)); // flush stream tick
  });
}
