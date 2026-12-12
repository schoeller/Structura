import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/ui/coverage_bars.dart';

/// Widget tests for the Details-panel coverage row: eight relative wall
/// sectors plus floor/ceiling, drawn from plain numbers — no capture session
/// needed. The orientation convention is the compass's (display index 0 =
/// camera forward, clockwise after), reused via `rotatedForDisplay`; these
/// tests pin worked examples of that mapping through the widget.
void main() {
  /// Pump one row at a representative Details-panel width.
  Future<void> pumpRow(WidgetTester tester, CoverageBars row) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(width: 320, child: row),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  /// The fill fraction of a keyed bar (sector bars, floor, ceiling).
  double fillFraction(WidgetTester tester, String key) =>
      tester.widget<FractionallySizedBox>(
        find.byKey(ValueKey<String>(key)),
      ).widthFactor!;

  testWidgets(
      'before any coverage event: the calm placeholder, no bars, no "%"',
      (tester) async {
    await pumpRow(tester, const CoverageBars(sectors: null));

    expect(find.text('Coverage'), findsOneWidget);
    expect(find.text('waiting for coverage data'), findsOneWidget);
    expect(find.text('relative to the best-covered sector'), findsOneWidget);
    expect(find.byKey(const ValueKey('coverage_sector_0')), findsNothing);
    expect(find.byKey(const ValueKey('coverage_floor')), findsNothing);
    expect(find.byKey(const ValueKey('coverage_ceiling')), findsNothing);
    // The scores are relative — a percentage sign must never appear.
    expect(find.textContaining('%'), findsNothing);

    // An empty sector list is the same pre-event state.
    await pumpRow(tester, const CoverageBars(sectors: []));
    expect(find.text('waiting for coverage data'), findsOneWidget);
    expect(find.byKey(const ValueKey('coverage_sector_0')), findsNothing);
  });

  testWidgets('eight sectors and floor/ceiling drawn from plain numbers',
      (tester) async {
    // Yaw 22.5° faces a world sector centre dead-on, where the compass's
    // rotatedForDisplay is the identity — fills are exactly the scores.
    const List<double> scores = [0.25, 0.5, 0.75, 1, 0, 0.5, 0.25, 0.125];
    await pumpRow(
      tester,
      const CoverageBars(
        sectors: scores,
        floorCoverage: 0.4,
        ceilingCoverage: 0.8,
        cameraYawDeg: 22.5,
      ),
    );

    expect(find.text('waiting for coverage data'), findsNothing);
    expect(find.text('ahead'), findsOneWidget);
    expect(find.text('right'), findsOneWidget);
    expect(find.text('behind'), findsOneWidget);
    expect(find.text('left'), findsOneWidget);
    for (var i = 0; i < 8; i++) {
      expect(find.byKey(ValueKey('coverage_sector_$i')), findsOneWidget);
      expect(fillFraction(tester, 'coverage_sector_$i'), closeTo(scores[i], 1e-6));
    }
    expect(find.text('Floor'), findsOneWidget);
    expect(find.text('Ceiling'), findsOneWidget);
    expect(fillFraction(tester, 'coverage_floor'), closeTo(0.4, 1e-6));
    expect(fillFraction(tester, 'coverage_ceiling'), closeTo(0.8, 1e-6));
    expect(find.textContaining('%'), findsNothing);
  });

  testWidgets(
      'the compass orientation convention: yaw rotates the strip, '
      'clockwise from camera-forward', (tester) async {
    // Only the world sector bearing 45–90° is covered — to the right of
    // where the phone faced at start. Facing that sector's centre
    // (yaw 67.5°), it must read exactly full in the ahead slot (display
    // index 0), where the compass paints its forward arc; all else empty.
    await pumpRow(
      tester,
      const CoverageBars(sectors: [0, 1, 0, 0, 0, 0, 0, 0], cameraYawDeg: 67.5),
    );
    expect(fillFraction(tester, 'coverage_sector_0'), closeTo(1.0, 1e-6));
    for (var i = 1; i < 8; i++) {
      expect(fillFraction(tester, 'coverage_sector_$i'), closeTo(0.0, 1e-6));
    }

    // Back at the start facing (yaw 0°), the covered sector straddles the
    // boundary between display slots 1 and 2 — rotatedForDisplay splits it
    // half/half into both (its interpolation), nothing leaks further.
    await pumpRow(
      tester,
      const CoverageBars(sectors: [0, 1, 0, 0, 0, 0, 0, 0], cameraYawDeg: 0),
    );
    expect(fillFraction(tester, 'coverage_sector_1'), closeTo(0.5, 1e-6));
    expect(fillFraction(tester, 'coverage_sector_2'), closeTo(0.5, 1e-6));
    expect(fillFraction(tester, 'coverage_sector_0'), closeTo(0.0, 1e-6));
    expect(fillFraction(tester, 'coverage_sector_3'), closeTo(0.0, 1e-6));
    expect(fillFraction(tester, 'coverage_sector_7'), closeTo(0.0, 1e-6));
  });

  testWidgets('no overflow at 360 dp wide with 1.6× text scale',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: const TextScaler.linear(1.6)),
          child: child!,
        ),
        home: const Scaffold(
          body: Center(
            // The panel's inner width on a 360 dp screen (Insets.m gutters).
            child: SizedBox(
              width: 300,
              child: CoverageBars(
                sectors: [0.9, 0.4, 0.2, 0.1, 0.3, 0.6, 0.8, 0.5],
                floorCoverage: 0.45,
                ceilingCoverage: 0.15,
                cameraYawDeg: 37,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    // Everything is laid out, nothing threw: the groups wrap instead of
    // clipping, the labels wrap inside their columns.
    expect(find.text('ahead'), findsOneWidget);
    expect(find.text('left'), findsOneWidget);
    expect(find.text('Floor'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('coverage_sector_7')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });
}
