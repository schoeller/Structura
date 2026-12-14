import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:structura/model/scan.dart';
import 'package:structura/storage/scan_store.dart';
import 'package:structura/ui/review_bundle_sheet.dart';
import 'package:structura/ui/theme.dart';
import 'package:structura/ui/viewer_screen.dart';

/// The review-bundle export sheet: honest defaults (empty notes, location
/// off), a GPS switch that is only offered when the scan actually has a
/// geotag, a "Measure in viewer" shortcut shown only while the scan has no
/// reference measurement, and no layout overflow at 360 dp / 1.6 text scale
/// in both themes.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('structura-bundle-sheet-test');
    ScanStore.setOverrideRoot(tmp);
  });

  tearDown(() async {
    ScanStore.setOverrideRoot(null);
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  Scan makeScan({bool geo = true, bool calibrated = false}) => Scan(
        id: 'bundle-sheet-1',
        createdAt: DateTime(2026, 1, 1, 12, 30),
        quality: CaptureQuality.depthFromMotion,
        name: 'Bundle sheet scan',
        mesh: MeshData(
          positions: Float32List.fromList(const [0, 0, 0, 1, 0, 0, 0, 1, 0]),
          indices: Uint32List.fromList(const [0, 1, 2]),
        ),
        geo: geo
            ? ScanGeo(
                latitude: 48.2,
                longitude: 16.3,
                altitude: 170,
                horizontalAccuracy: 3,
                headingDegrees: 90,
                worldYawOffsetDegrees: 90,
                capturedAt: DateTime(2026, 1, 1, 12, 30),
              )
            : null,
        calibration: calibrated
            ? ScanCalibration(
                referenceMeters: 0.9,
                measuredMeters: 0.89,
                factor: 0.9 / 0.89,
                createdAt: DateTime(2026, 1, 1, 12, 30),
              )
            : null,
      );

  /// Pumps a host whose only button opens the sheet for whatever [_Host.scan]
  /// was last set, capturing what it pops — [ReviewBundleDraft] or null on
  /// close. One host per test: a second `pumpWidget` of the same root type
  /// would PRESERVE the navigator (state survives) and leave the previous
  /// sheet open, so tests close and reopen instead.
  Future<_Host> pumpHost(
    WidgetTester tester, {
    ThemeData? theme,
    double textScale = 1.0,
    Size? screenSize,
    double keyboardInset = 0,
  }) async {
    final host = _Host();
    if (screenSize != null) {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = screenSize;
      addTearDown(tester.view.reset);
    }
    await tester.pumpWidget(
      MaterialApp(
        theme: theme ?? lightTheme,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(textScale),
            viewInsets: EdgeInsets.only(bottom: keyboardInset),
          ),
          child: child!,
        ),
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: FilledButton(
                onPressed: () async {
                  host.draft =
                      await ReviewBundleSheet.show(context, scan: host.scan!);
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    return host;
  }

  /// Opens the sheet for [scan] and waits for its entrance.
  Future<void> openSheet(WidgetTester tester, _Host host, Scan scan) async {
    host.scan = scan;
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  /// Closes the sheet through its close affordance (pops null).
  Future<void> closeSheet(WidgetTester tester) async {
    await tester.tap(find.byTooltip('Close'));
    await tester.pumpAndSettle();
  }

  testWidgets(
      'defaults: title, explanation, empty notes, location switch '
      'off (but offered) for a geotagged scan', (tester) async {
    final host = await pumpHost(tester);
    await openSheet(tester, host, makeScan());

    expect(find.text('Export review bundle'), findsOneWidget);
    expect(
      find.textContaining('Camera recordings are never included.'),
      findsOneWidget,
    );

    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.controller!.text, isEmpty);

    final tile = tester.widget<SwitchListTile>(find.byType(SwitchListTile));
    expect(tile.value, isFalse); // default OFF
    expect(tile.onChanged, isNotNull); // …and actually toggleable
    expect(find.text('Include GPS location'), findsOneWidget);
    expect(find.text('No reference length yet.'), findsOneWidget);
    expect(find.text('Measure in viewer'), findsOneWidget);

    // With a calibration already set there is no measure-mode hint.
    await closeSheet(tester);
    await openSheet(tester, host, makeScan(calibrated: true));
    expect(find.text('No reference length yet.'), findsNothing);
    expect(find.text('Measure in viewer'), findsNothing);
  });

  testWidgets(
      'typed notes and a toggled location switch come back in the '
      'draft; close pops null', (tester) async {
    final host = await pumpHost(tester);
    await openSheet(tester, host, makeScan(geo: true, calibrated: true));

    await tester.enterText(find.byType(TextField), 'far wall is doubled');
    await tester.tap(find.text('Include GPS location'));
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text('Choose folder and save'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Choose folder and save'));
    await tester.pumpAndSettle();

    expect(host.draft, isNotNull);
    expect(host.draft!.notes, 'far wall is doubled');
    expect(host.draft!.includeLocation, isTrue);
    expect(find.text('Choose folder and save'), findsNothing);

    // Closing without saving pops null.
    host.draft = null;
    await openSheet(tester, host, makeScan(geo: true, calibrated: true));
    await closeSheet(tester);
    expect(host.draft, isNull);
  });

  testWidgets(
      'the location switch is disabled with "No location recorded" '
      'for a scan without geo, enabled for one with geo', (tester) async {
    final host = await pumpHost(tester);
    await openSheet(tester, host, makeScan(geo: false));
    expect(find.text('No location recorded'), findsOneWidget);
    expect(
      tester.widget<SwitchListTile>(find.byType(SwitchListTile)).onChanged,
      isNull,
    );

    await closeSheet(tester);
    await openSheet(tester, host, makeScan(geo: true));
    expect(find.text('No location recorded'), findsNothing);
    expect(
      tester.widget<SwitchListTile>(find.byType(SwitchListTile)).onChanged,
      isNotNull,
    );
  });

  testWidgets(
      '"Measure in viewer" appears only without a reference '
      'measurement, and opens the viewer for this scan', (tester) async {
    final host = await pumpHost(tester);
    await openSheet(tester, host, makeScan(calibrated: false));
    expect(find.text('No reference length yet.'), findsOneWidget);
    expect(find.text('Measure in viewer'), findsOneWidget);

    // The hint's button opens the existing viewer (ruler icon → two taps →
    // true length → calibrated scale).
    await tester.ensureVisible(find.text('Measure in viewer'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Measure in viewer'));
    await tester.pumpAndSettle();
    expect(find.byType(ViewerScreen), findsOneWidget);

    // Back from the viewer, the sheet is still open.
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.byType(ViewerScreen), findsNothing);
    expect(find.text('Export review bundle'), findsOneWidget);

    // A calibrated scan doesn't need the hint at all.
    await closeSheet(tester);
    await openSheet(tester, host, makeScan(calibrated: true));
    expect(find.text('No reference length yet.'), findsNothing);
    expect(find.text('Measure in viewer'), findsNothing);
  });

  testWidgets(
      'no overflow at 360 dp with 1.6 text scale (busiest content: '
      'no geo, no calibration), scrolling to the bottom', (tester) async {
    final host = await pumpHost(
      tester,
      screenSize: const Size(360, 640),
      textScale: 1.6,
    );
    await openSheet(tester, host, makeScan(geo: false, calibrated: false));
    expect(tester.takeException(), isNull);

    await tester.drag(
      find.byType(SingleChildScrollView).first,
      const Offset(0, -500),
    );
    await tester.pumpAndSettle();
    expect(find.text('Choose folder and save'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('same cramped layout holds in the dark theme', (tester) async {
    final host = await pumpHost(
      tester,
      theme: structuraTheme,
      screenSize: const Size(360, 640),
      textScale: 1.6,
    );
    await openSheet(tester, host, makeScan(geo: false, calibrated: false));
    expect(tester.takeException(), isNull);

    await tester.drag(
      find.byType(SingleChildScrollView).first,
      const Offset(0, -500),
    );
    await tester.pumpAndSettle();
    expect(find.text('Choose folder and save'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'with the keyboard up, the save action stays visible above the '
      'inset (the sheet pads itself by viewInsets.bottom)', (tester) async {
    const screen = Size(390, 844); // iPhone 15 Pro-ish
    const inset = 336.0; // keyboard height
    final host = await pumpHost(
      tester,
      screenSize: screen,
      keyboardInset: inset,
    );
    await openSheet(tester, host, makeScan(calibrated: true));

    await tester.ensureVisible(find.text('Choose folder and save'));
    await tester.pumpAndSettle();

    final rect = tester.getRect(find.text('Choose folder and save'));
    expect(rect.bottom, lessThanOrEqualTo(screen.height - inset));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'tapping outside the notes field drops the focus, so the '
      'keyboard closes', (tester) async {
    final host = await pumpHost(tester);
    await openSheet(tester, host, makeScan(calibrated: true));

    final field = find.byType(TextField);
    await tester.enterText(field, 'far wall is doubled');
    await tester.pumpAndSettle();
    // The field's focus node is created internally; grab it while focused.
    final node = FocusManager.instance.primaryFocus!;
    expect(node.hasFocus, isTrue);

    // Tap elsewhere inside the sheet (the title) — unfocused, not closed.
    await tester.tap(find.text('Export review bundle'));
    await tester.pumpAndSettle();
    expect(node.hasFocus, isFalse);
    expect(find.text('Export review bundle'), findsOneWidget);
    expect(find.text('Choose folder and save'), findsOneWidget);

    // The typed notes survive the blur and still reach the draft.
    await tester.ensureVisible(find.text('Choose folder and save'));
    await tester.tap(find.text('Choose folder and save'));
    await tester.pumpAndSettle();
    expect(host.draft!.notes, 'far wall is doubled');
  });
}

class _Host {
  ReviewBundleDraft? draft;
  Scan? scan;
}
