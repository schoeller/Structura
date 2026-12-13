import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/capture/capture_channel.dart';
import 'package:structura/capture/coverage.dart';
import 'package:structura/ui/coverage_guidance.dart';

/// Absolute coverage guidance (I04): the line wording, the two warnings and
/// their named thresholds. Thresholds and their sources:
///   • scene size: the active preset's depth range, MIRRORED from the native
///     CaptureSettings (room/outdoor 12 m, object 2.5 m — the app's existing
///     limits); fires strictly PAST the limit (at the limit: no warning).
///   • memory: only from the DELIVERED fused-grid fill (`voxelFill`,
///     `voxelCapReached` — Android); the 0.8 threshold is the existing grid
///     warning's. No delivered value → NO memory warning, never a guess.
/// No test here starts real IO: pure functions plus one plain widget pump.
void main() {
  const s = CoverageSummary(
    storedCells: 4,
    seenCells: 3, // covered 75%
    wellObservedCells: 1,
    staleCells: 0,
    floorGoal: 1.0,
    ceilingGoal: 0.5,
    extentX: 2,
    extentY: 2,
    extentZ: 1,
  );

  group('guidance line wording', () {
    test('shares, floor/ceiling goals and tracking state in words', () {
      expect(
        absoluteCoverageLine(s, 'tracking ok'),
        'Covered 75% · floor goal 100% / ceiling goal 50% · tracking ok',
      );
    });

    test('a tracking loss changes only the tracking words', () {
      expect(
        absoluteCoverageLine(s, 'tracking lost'),
        'Covered 75% · floor goal 100% / ceiling goal 50% · tracking lost',
      );
    });
  });

  group('scene-size warning', () {
    test('quiet at and under the preset limit (Room: 12 m)', () {
      const atLimit = CoverageSummary(
        storedCells: 48 * 48 * 12,
        seenCells: 1,
        wellObservedCells: 0,
        staleCells: 0,
        floorGoal: 0,
        ceilingGoal: 0,
        extentX: 12,
        extentY: 12,
        extentZ: 12,
      );
      expect(sceneSizeWarning(atLimit, CaptureMode.room), isNull);
      expect(sceneSizeWarning(s, CaptureMode.room), isNull); // 2 m extent
    });

    test('fires past the limit and names both numbers', () {
      const over = CoverageSummary(
        storedCells: 13 * 13 * 13,
        seenCells: 1,
        wellObservedCells: 0,
        staleCells: 0,
        floorGoal: 0,
        ceilingGoal: 0,
        extentX: 13,
        extentY: 13,
        extentZ: 13,
      );
      final w = sceneSizeWarning(over, CaptureMode.room)!;
      expect(w, 'Scene 13 m across — past the Room preset\'s 12 m depth range');
    });

    test('Object preset uses its own mirrored limit (2.5 m)', () {
      const over = CoverageSummary(
        storedCells: 3 * 3 * 3,
        seenCells: 1,
        wellObservedCells: 0,
        staleCells: 0,
        floorGoal: 0,
        ceilingGoal: 0,
        extentX: 3,
        extentY: 3,
        extentZ: 3,
      );
      final w = sceneSizeWarning(over, CaptureMode.object)!;
      expect(w, contains('2.5 m depth range'));
      // Outdoor shares room's 12 m reach — the native settings' own choice.
      expect(sceneSizeWarning(over, CaptureMode.outdoor), isNull);
    });
  });

  group('memory warning', () {
    test('no delivered value → no warning (iOS, older Android)', () {
      expect(memoryWarning(), isNull);
      expect(memoryWarning(voxelFill: null, voxelCapReached: null), isNull);
    });

    test('quiet under the 0.8 threshold (the grid warning\'s own bar)', () {
      expect(memoryWarning(voxelFill: 0.79), isNull);
      expect(memoryWarning(voxelFill: 0.5), isNull);
    });

    test('fires at 0.8 fill and at the hard cap', () {
      expect(memoryWarning(voxelFill: 0.8), 'Voxel grid 80% full');
      expect(
        memoryWarning(voxelCapReached: true),
        'Voxel grid at its limit — new surfaces are being dropped',
      );
    });
  });

  testWidgets('the guidance block renders the line and the warnings', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: CoverageGuidanceLine(
            summary: CoverageSummary(
              storedCells: 4,
              seenCells: 3,
              wellObservedCells: 1,
              staleCells: 0,
              floorGoal: 1,
              ceilingGoal: 0.5,
              extentX: 2,
              extentY: 2,
              extentZ: 1,
            ),
            trackingWords: 'tracking ok',
            mode: CaptureMode.room,
            voxelFill: 0.85,
          ),
        ),
      ),
    );
    expect(
      find.byKey(const ValueKey('coverage_guidance_line')),
      findsOneWidget,
    );
    expect(find.textContaining('Covered 75%'), findsOneWidget);
    expect(find.textContaining('Voxel grid 85% full'), findsOneWidget);
  });

  test('no summary → nothing measured, nothing claimed', () {
    // The Details panel renders the block only when it has a summary; an
    // empty grid produces null and no line is shown.
    expect(CoverageGrid().summary(currentFrame: 0), isNull);
  });
}
