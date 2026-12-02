import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/capture/capture_channel.dart';
import 'package:structura/capture/capture_preset.dart';
import 'package:structura/model/scan.dart';
import 'package:structura/ui/capture_setup_sheet.dart';

/// The pre-capture setup sheet: the Room/Object/Outdoor choice and the record
/// switch must reach `Start Scan` as a real [CapturePreset]; the capability
/// line is honest; and the layout survives a narrow screen with large text.
///
/// The capability query and geotag toggle are injected (the sheet takes both
/// as constructor handlers, like `RecordingsPanel`), so no platform channel
/// is ever touched. The harness also uses the DEFAULT light `MaterialApp`
/// theme on purpose: the sheet must be theme-agnostic.
void main() {
  CaptureSupport support(CaptureQuality q) => CaptureSupport(
        supported: q != CaptureQuality.unknown,
        quality: q,
      );

  /// Pumps a host app whose only button opens the sheet, opens it, and hands
  /// back the host so tests can read the popped result.
  Future<_SheetHost> pumpSheet(
    WidgetTester tester, {
    required Future<CaptureSupport> Function() querySupport,
    Future<GeotagToggleResult> Function()? toggleGeotag,
    double textScale = 1.0,
  }) async {
    final host = _SheetHost();
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: FilledButton(
                onPressed: () async {
                  host.result = await showModalBottomSheet<CapturePreset>(
                    context: context,
                    isScrollControlled: true,
                    builder: (_) => CaptureSetupSheet(
                      querySupport: querySupport,
                      toggleGeotag: toggleGeotag,
                    ),
                  );
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    return host;
  }

  testWidgets('Room is the default and Start Scan pops a Room preset',
      (tester) async {
    final host = await pumpSheet(
      tester,
      querySupport: () async => support(CaptureQuality.depthFromMotion),
    );

    await tester.tap(find.text('Start Scan'));
    await tester.pumpAndSettle();

    expect(host.result, const CapturePreset(mode: CaptureMode.room));
    expect(host.result?.record, isFalse);
  });

  testWidgets('picking Object pops an Object preset', (tester) async {
    final host = await pumpSheet(
      tester,
      querySupport: () async => support(CaptureQuality.depthFromMotion),
    );

    await tester.tap(find.text('Object'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Start Scan'));
    await tester.pumpAndSettle();

    expect(host.result, const CapturePreset(mode: CaptureMode.object));
  });

  testWidgets('the record switch is off by default and flips preset.record',
      (tester) async {
    final host = await pumpSheet(
      tester,
      querySupport: () async => support(CaptureQuality.depthFromMotion),
    );

    final recordTile = find.ancestor(
      of: find.text('Record frames'),
      matching: find.byType(SwitchListTile),
    );
    expect(tester.widget<SwitchListTile>(recordTile).value, isFalse);

    await tester.tap(find.text('Record frames'));
    await tester.pump();
    await tester.tap(find.text('Start Scan'));
    await tester.pumpAndSettle();

    expect(
      host.result,
      const CapturePreset(mode: CaptureMode.room, record: true),
    );
  });

  testWidgets('closing the sheet pops null — no capture starts',
      (tester) async {
    final host = await pumpSheet(
      tester,
      querySupport: () async => support(CaptureQuality.depthFromMotion),
    );

    await tester.tap(find.byTooltip('Close'));
    await tester.pumpAndSettle();

    expect(host.result, isNull);
  });

  testWidgets('capability label renders for LiDAR', (tester) async {
    await pumpSheet(
      tester,
      querySupport: () async => support(CaptureQuality.lidar),
    );
    expect(find.text('LiDAR'), findsOneWidget);
  });

  testWidgets('depth-from-motion is honestly labelled approximate',
      (tester) async {
    await pumpSheet(
      tester,
      querySupport: () async => support(CaptureQuality.depthFromMotion),
    );
    expect(
      find.text('Depth from motion — approximate geometry'),
      findsOneWidget,
    );
  });

  testWidgets('a failed capability query shows "Capability unknown"',
      (tester) async {
    await pumpSheet(
      tester,
      querySupport: () async => throw StateError('no channel in tests'),
    );
    expect(find.text('Capability unknown'), findsOneWidget);
  });

  testWidgets('geotag control reflects and flips the stored state',
      (tester) async {
    var calls = 0;
    await pumpSheet(
      tester,
      querySupport: () async => support(CaptureQuality.depthFromMotion),
      toggleGeotag: () async {
        calls++;
        return GeotagToggleResult.enabled;
      },
    );

    expect(find.text('Geotagging off'), findsOneWidget);
    await tester.tap(find.text('Geotagging off'));
    await tester.pumpAndSettle();

    expect(calls, 1);
    expect(find.text('Geotagging on'), findsOneWidget);
  });

  testWidgets('denied location permission keeps geotagging off, honestly',
      (tester) async {
    await pumpSheet(
      tester,
      querySupport: () async => support(CaptureQuality.depthFromMotion),
      toggleGeotag: () async => GeotagToggleResult.permissionDenied,
    );

    await tester.tap(find.text('Geotagging off'));
    await tester.pumpAndSettle();

    expect(find.text('Geotagging off'), findsOneWidget);
    expect(
      find.text('Location permission denied — geotagging stays off.'),
      findsOneWidget,
    );
  });

  testWidgets('the expandable details row shows the real per-mode settings',
      (tester) async {
    await pumpSheet(
      tester,
      querySupport: () async => support(CaptureQuality.depthFromMotion),
    );

    // Collapsed by default.
    expect(find.textContaining('30 mm voxels'), findsNothing);

    await tester.tap(find.text('Room settings'));
    await tester.pumpAndSettle();
    expect(
      find.text('Walls, floors, corners · 30 mm voxels · up to 12 m'),
      findsOneWidget,
    );

    // Details follow the mode selection.
    await tester.tap(find.text('Object'));
    await tester.pumpAndSettle();
    expect(
      find.text('Small objects · 5 mm voxels · up to 2.5 m'),
      findsOneWidget,
    );
    expect(
      find.text('Walls, floors, corners · 30 mm voxels · up to 12 m'),
      findsNothing,
    );
  });

  testWidgets('no overflow at 360 dp wide with 1.6× text scale',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final host = await pumpSheet(
      tester,
      querySupport: () async => support(CaptureQuality.depthFromMotion),
      textScale: 1.6,
    );

    // Exercise the tallest state: details expanded.
    await tester.tap(find.text('Room settings'));
    await tester.pumpAndSettle();

    // The Start button is below the fold at this scale — reachable by
    // scrolling, and it still pops the preset.
    await tester.ensureVisible(find.text('Start Scan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Start Scan'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(host.result, const CapturePreset(mode: CaptureMode.room));
  });

  testWidgets('a third Outdoor segment exists and pops an Outdoor preset',
      (tester) async {
    final host = await pumpSheet(
      tester,
      querySupport: () async => support(CaptureQuality.depthFromMotion),
    );

    expect(find.text('Outdoor'), findsOneWidget);

    await tester.tap(find.text('Outdoor'));
    await tester.pumpAndSettle();
    // The caveat + geotag tip rows push Start Scan below the sheet's fold —
    // scroll it into view before tapping (same discipline as the 360 dp
    // layout tests).
    await tester.ensureVisible(find.text('Start Scan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Start Scan'));
    await tester.pumpAndSettle();

    expect(host.result, const CapturePreset(mode: CaptureMode.outdoor));
    expect(host.result?.label, 'Outdoor');
  });

  testWidgets('the honest outdoor caveat appears only for Outdoor',
      (tester) async {
    await pumpSheet(
      tester,
      querySupport: () async => support(CaptureQuality.depthFromMotion),
    );

    expect(find.text(captureOutdoorCaveat), findsNothing);

    await tester.tap(find.text('Outdoor'));
    await tester.pumpAndSettle();
    expect(find.text(captureOutdoorCaveat), findsOneWidget);

    // Back to the indoor modes: the caveat goes away — their ranges match
    // what the hardware delivers, so there is nothing to disclaim.
    await tester.tap(find.text('Room'));
    await tester.pumpAndSettle();
    expect(find.text(captureOutdoorCaveat), findsNothing);

    await tester.tap(find.text('Object'));
    await tester.pumpAndSettle();
    expect(find.text(captureOutdoorCaveat), findsNothing);
  });

  testWidgets(
      'the geotag tip appears only for Outdoor while geotagging is off, '
      'and the existing switch clears it', (tester) async {
    await pumpSheet(
      tester,
      querySupport: () async => support(CaptureQuality.depthFromMotion),
      toggleGeotag: () async => GeotagToggleResult.enabled,
    );

    expect(find.text(captureOutdoorGeotagHint), findsNothing);

    await tester.tap(find.text('Outdoor'));
    await tester.pumpAndSettle();
    expect(find.text(captureOutdoorGeotagHint), findsOneWidget);
    // The SAME geotag switch sits beside the tip — no second control.
    expect(find.text('Geotagging off'), findsOneWidget);

    // Turning geotagging on (the one shared toggle) retires the tip.
    await tester.tap(find.text('Geotagging off'));
    await tester.pumpAndSettle();
    expect(find.text('Geotagging on'), findsOneWidget);
    expect(find.text(captureOutdoorGeotagHint), findsNothing);
  });

  testWidgets('the outdoor details row shows the real settings',
      (tester) async {
    await pumpSheet(
      tester,
      querySupport: () async => support(CaptureQuality.depthFromMotion),
    );

    await tester.tap(find.text('Outdoor'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Outdoor settings'));
    await tester.pumpAndSettle();

    expect(
      find.text(
        'Roads, buildings, bridges, pits, sheet-pile walls · '
        '50 mm voxels · up to 12 m',
      ),
      findsOneWidget,
    );
  });

  testWidgets(
      'Outdoor with caveat, geotag tip and details lays out at '
      '360 dp / 1.6× text scale', (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final host = await pumpSheet(
      tester,
      querySupport: () async => support(CaptureQuality.depthFromMotion),
      textScale: 1.6,
    );

    // The tallest Outdoor state: caveat + geotag tip visible AND the details
    // row expanded. The chips wrap instead of clipping; nothing overflows.
    await tester.tap(find.text('Outdoor'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Outdoor settings'));
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text('Start Scan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Start Scan'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(host.result, const CapturePreset(mode: CaptureMode.outdoor));
  });
}

/// Holds the sheet's popped result across pumps.
class _SheetHost {
  CapturePreset? result;
}
