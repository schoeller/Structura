import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/model/scan.dart';
import 'package:structura/storage/scan_store.dart';
import 'package:structura/ui/home_screen.dart';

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
      // Let the home screen's own async loads (recent scans, support) finish.
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();

    expect(find.text('Home test scan'), findsOneWidget);

    // The overflow affordance is VISIBLE on the card, not gesture-only.
    final menu = find.byWidgetPredicate((w) => w is PopupMenuButton);
    expect(menu, findsOneWidget);

    const expectedActions = ['Open', 'Rename', 'Delete'];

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
}
