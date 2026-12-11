import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/capture/capture_channel.dart';
import 'package:structura/model/scan.dart';
import 'package:structura/storage/scan_store.dart';
import 'package:structura/ui/capture_screen.dart';
import 'package:structura/ui/home_screen.dart';
import 'package:structura/ui/review_screen.dart';

/// Scan cards must surface their actions two ways — long-press sheet AND a
/// visible overflow menu — and both come from the same action list, so the
/// labels here are compared across the two entry points.
///
/// The store root is overridden (no platform channels); `querySupport()` fails
/// inside `CaptureChannel` on a test host and is honestly reported as
/// unsupported, which is exactly what the home screen is built to handle.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('structura-home-test');
    ScanStore.setOverrideRoot(tmp);
  });

  tearDown(() async {
    ScanStore.setOverrideRoot(null);
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  Scan makeScan() => Scan(
        id: 'home-test-1',
        createdAt: DateTime(2026, 1, 1, 12, 30),
        quality: CaptureQuality.depthFromMotion,
        mesh: MeshData(
          positions: Float32List.fromList([0, 0, 0, 1, 0, 0, 0, 1, 0]),
          indices: Uint32List.fromList([0, 1, 2]),
        ),
        name: 'Home test scan',
      );

  testWidgets(
      'scan cards show a visible overflow menu with the same actions as the '
      'long-press sheet', (tester) async {
    // Real file I/O under the override root needs runAsync — fake-clock pumps
    // cannot complete it (same pattern as recordings_panel_test).
    await tester.runAsync(() async {
      await ScanStore.save(makeScan());
      await tester.pumpWidget(const MaterialApp(home: HomeScreen()));
      // The home screen loads the recent list from real disk. A fixed wait
      // flakes on a busy machine (the load can outlast it), so poll — bounded
      // — until the card is up, as the card-action test below does.
      for (var attempt = 0;
          attempt < 40 && find.text('Home test scan').evaluate().isEmpty;
          attempt++) {
        await tester.pump(const Duration(milliseconds: 50));
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
    });
    await tester.pumpAndSettle();

    expect(find.text('Home test scan'), findsOneWidget);

    // The overflow affordance is VISIBLE on the card, not gesture-only.
    final menu = find.byWidgetPredicate((w) => w is PopupMenuButton);
    expect(menu, findsOneWidget);

    const expectedActions = [
      'Open',
      'Rename',
      'Export review bundle',
      'Delete',
    ];

    // Overflow menu offers exactly the card actions (scroll it into view —
    // the grid lives inside the home screen's scroll view).
    await tester.ensureVisible(menu);
    await tester.pumpAndSettle();
    await tester.tap(menu);
    await tester.pumpAndSettle();
    for (final label in expectedActions) {
      expect(find.text(label), findsOneWidget);
    }
    // Close the menu without firing an action (tap the modal barrier).
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();

    // Long-press still opens the sheet with the SAME actions.
    await tester.longPress(find.text('Home test scan'));
    await tester.pumpAndSettle();
    for (final label in expectedActions) {
      expect(find.text(label), findsOneWidget);
    }
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();

    // A menu item is wired to the real handler: Delete asks for confirmation
    // and cancelling keeps the scan.
    await tester.ensureVisible(menu);
    await tester.pumpAndSettle();
    await tester.tap(menu);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(find.text('Delete scan?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.text('Home test scan'), findsOneWidget);
  });

  testWidgets(
      'card action "Export review bundle" loads the scan and opens '
      'the review-bundle sheet', (tester) async {
    await tester.runAsync(() async {
      await ScanStore.save(makeScan());
      await tester.pumpWidget(const MaterialApp(home: HomeScreen()));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();

    final menu = find.byWidgetPredicate((w) => w is PopupMenuButton);
    await tester.ensureVisible(menu);
    await tester.pumpAndSettle();
    await tester.tap(menu);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Export review bundle'));

    // The action loads the full scan from the store (real file I/O) before
    // the sheet can open — pump with real-time windows until it does.
    await tester.runAsync(() async {
      var waited = 0;
      while (find.text('Choose folder and save').evaluate().isEmpty &&
          waited < 60) {
        await tester.pump(const Duration(milliseconds: 50));
        await Future<void>.delayed(const Duration(milliseconds: 25));
        waited++;
      }
    });
    await tester.pumpAndSettle();

    // The export sheet is up for the loaded scan.
    expect(find.text('Export review bundle'), findsOneWidget);
    expect(find.text('Choose folder and save'), findsOneWidget);
    expect(
      find.textContaining('Camera recordings are never included.'),
      findsOneWidget,
    );
  });

  testWidgets('"Scan Again" from review reopens the capture setup sheet',
      (tester) async {
    // The same channel mocks the capture screen tests use: camera permission
    // granted and the AR platform view creatable. querySupport stays
    // unmocked, so the home screen honestly reports no depth capture and
    // offers the simulated entry — which needs no plugin at all.
    const permissionChannel =
        MethodChannel('flutter.baseflow.com/permissions/methods');
    const platformViewsChannel = MethodChannel('flutter/platform_views');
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
    addTearDown(() {
      CaptureChannel.instance.simulate = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(platformViewsChannel, null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(permissionChannel, null);
    });

    await tester.runAsync(() async {
      await tester.pumpWidget(const MaterialApp(home: HomeScreen()));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();

    // Enter the simulated capture path (it sets the simulate flag itself).
    await tester.tap(find.text('Try a simulated scan'));
    await tester.pumpAndSettle();
    expect(find.text('New scan'), findsOneWidget); // the setup sheet

    await tester.ensureVisible(find.text('Start Scan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Start Scan'));
    await tester.pump(); // sheet pops, capture route pushes
    await tester.pump(const Duration(milliseconds: 400)); // route transitions
    // permission → geotag setting (real disk under the override root) →
    // simulated start → synthetic events; alternate windows and pumps until
    // the Recording chip is up (same pattern as capture_screen_test).
    for (var attempt = 0;
        attempt < 10 && find.text('Recording').evaluate().isEmpty;
        attempt++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
    await tester.pump(const Duration(milliseconds: 400)); // ticks → geometry

    await tester.tap(find.text('Finish'));
    await tester.pump(); // finishing phase
    // `_finish` first awaits the event-subscription teardown, whose
    // generator is suspended on its pending ~175 ms synthetic tick — only
    // fake-time advance can complete it.
    await tester.pump(const Duration(milliseconds: 200));
    // process on a compute isolate → simulate never saves → review opens.
    for (var attempt = 0;
        attempt < 40 && find.text('Review scan').evaluate().isEmpty;
        attempt++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
    expect(find.text('Review scan'), findsOneWidget);
    expect(find.byType(ReviewScreen), findsOneWidget);

    // "Scan Again" pops review, then the capture route with a scanAgain
    // result — the home flow must reopen the setup sheet immediately.
    await tester.tap(find.text('Scan Again'));
    for (var attempt = 0;
        attempt < 10 && find.text('New scan').evaluate().isEmpty;
        attempt++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
    expect(find.text('New scan'), findsOneWidget); // the sheet is back
    expect(find.text('Start Scan'), findsOneWidget);
    // Let both route exit transitions finish before asserting the screens
    // are really gone (MaterialPageRoute runs a 300 ms reverse animation).
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(CaptureScreen), findsNothing);
    expect(find.byType(ReviewScreen), findsNothing);
  });
}
