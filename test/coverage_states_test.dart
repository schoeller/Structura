import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:structura/capture/coverage.dart';

/// Absolute coverage (review item I04): the three cell states — seen,
/// well-observed, stale — and the shares over the stored cells. Every
/// threshold here is named and sourced: `kWellObservedMinPasses` (2
/// delivered batches — a CHOICE, the repetition evidence the delivered data
/// supports; poses are not handed to Dart, so two viewing directions are NOT
/// computable) and `kStaleAfterFrames` (90 frames — a CHOICE, ≈3 s at the
/// ~30 fps the delivered frame counter rises at). The tracking-loss rule is
/// DERIVED from the delivered typed state.
void main() {
  Float32List triples(List<List<double>> pts) {
    final out = <double>[];
    for (final p in pts) {
      out..add(p[0])..add(p[1])..add(p[2]);
    }
    return Float32List.fromList(out);
  }

  group('cell states', () {
    test('one batch = seen, not well-observed (kWellObservedMinPasses = 2)', () {
      final g = CoverageGrid(voxel: 1.0);
      g.addVertices(triples([[0.5, 0.5, 0.5]]), frameCount: 0);
      final s = g.summary(currentFrame: 0)!;
      expect(s.seenCells, 1);
      expect(s.wellObservedCells, 0); // one pass < kWellObservedMinPasses
      expect(s.staleCells, 0); // fresh frame, no tracking loss
    });

    test('a second delivered batch makes the cell well-observed', () {
      final g = CoverageGrid(voxel: 1.0);
      g.addVertices(triples([[0.5, 0.5, 0.5]]), frameCount: 0);
      g.addVertices(triples([[0.5, 0.5, 0.5]]), frameCount: 10);
      final s = g.summary(currentFrame: 10)!;
      expect(s.wellObservedCells, 1);
      expect(s.staleCells, 0);
    });

    test('tracking loss after the last observation makes the cell stale', () {
      final g = CoverageGrid(voxel: 1.0);
      g.addVertices(triples([[0.5, 0.5, 0.5]]), frameCount: 5);
      g.markTrackingLost(6);
      final s = g.summary(currentFrame: 6)!;
      expect(s.staleCells, 1); // lastFrame 5 <= trackingLostAtFrame 6
      // Re-observed after tracking returned: fresh again (and well-observed).
      g.addVertices(triples([[0.5, 0.5, 0.5]]), frameCount: 8);
      final s2 = g.summary(currentFrame: 8)!;
      expect(s2.staleCells, 0);
      expect(s2.wellObservedCells, 1);
    });

    test('a cell not seen again for kStaleAfterFrames (90) frames is stale', () {
      final g = CoverageGrid(voxel: 1.0);
      g.addVertices(triples([[0.5, 0.5, 0.5]]), frameCount: 0);
      // 89 frames later: still inside the threshold.
      expect(g.summary(currentFrame: kStaleAfterFrames - 1)!.staleCells, 0);
      // At exactly 90 frames unrefreshed: stale.
      expect(g.summary(currentFrame: kStaleAfterFrames)!.staleCells, 1);
    });

    test('no tracking loss and fresh frames: never stale', () {
      final g = CoverageGrid(voxel: 1.0);
      g.addVertices(triples([[0.5, 0.5, 0.5], [1.5, 0.5, 0.5]]), frameCount: 3);
      expect(g.summary(currentFrame: 3)!.staleCells, 0);
    });

    test('batches without frame counts never go stale by the frame rule', () {
      final g = CoverageGrid(voxel: 1.0);
      g.addVertices(triples([[0.5, 0.5, 0.5]])); // no frameCount delivered
      expect(g.summary(currentFrame: 10000)!.staleCells, 0);
    });
  });

  group('shares on a hand-computed grid (voxel 1 m)', () {
    // Cells: A(0,0,0) seen twice; B(1,0,0) once; C(1,1,0) once.
    // Index range x 0..1, y 0..1, z 0..0 → stored = 2·2·1 = 4 cells.
    late CoverageGrid g;
    setUp(() {
      g = CoverageGrid(voxel: 1.0);
      g.addVertices(
        triples([
          [0.5, 0.5, 0.5], // A
          [1.5, 0.5, 0.5], // B
        ]),
        frameCount: 0,
      );
      g.addVertices(
        triples([
          [0.5, 0.5, 0.5], // A again
          [1.5, 1.5, 0.5], // C (ceiling layer)
        ]),
        frameCount: 1,
      );
    });

    test('covered / well-observed / stale over the stored cells', () {
      final s = g.summary(currentFrame: 1)!;
      expect(s.storedCells, 4);
      expect(s.seenCells, 3);
      expect(s.coveredShare, closeTo(0.75, 1e-9)); // 3 / 4
      expect(s.wellObservedShare, closeTo(0.25, 1e-9)); // A only
      expect(s.staleShare, 0); // everything fresh at frame 1
    });

    test('floor and ceiling goals over each layer footprint (2 cells)', () {
      final s = g.summary(currentFrame: 1)!;
      // Floor layer (iy 0): A and B seen over the 2-cell footprint.
      expect(s.floorGoal, closeTo(1.0, 1e-9));
      // Ceiling layer (iy 1): only C seen over the same 2-cell footprint.
      expect(s.ceilingGoal, closeTo(0.5, 1e-9));
    });

    test('extents quantise to the cell index range', () {
      final s = g.summary(currentFrame: 1)!;
      expect(s.extentX, 2.0);
      expect(s.extentY, 2.0);
      expect(s.extentZ, 1.0);
      expect(s.maxExtentMeters, 2.0);
    });

    test('report JSON carries exactly the five named shares', () {
      final s = g.summary(currentFrame: 1)!;
      expect(s.toReportJson(), {
        'covered': 0.75,
        'wellObserved': 0.25,
        'stale': 0.0,
        'floorGoal': 1.0,
        'ceilingGoal': 0.5,
      });
    });

    test('staleness shows in the shares at a later frame', () {
      // Frame 91: every cell's last observation is ≥ 90 frames old — all
      // three seen cells are stale. Stale counts over the STORED cells, so
      // the share is 3/4: stale is a subset of covered, never above it.
      final s = g.summary(currentFrame: 1 + kStaleAfterFrames)!;
      expect(s.staleCells, 3);
      expect(s.staleShare, closeTo(0.75, 1e-9));
      expect(s.coveredShare, closeTo(0.75, 1e-9)); // presence unchanged
    });
  });

  test('empty grid: no summary, nothing claimed', () {
    expect(CoverageGrid().summary(currentFrame: 0), isNull);
  });

  test('clear resets the cell evidence', () {
    final g = CoverageGrid(voxel: 1.0);
    g.addVertices(triples([[0.5, 0.5, 0.5]]), frameCount: 0);
    g.markTrackingLost(1);
    g.clear();
    expect(g.isEmpty, isTrue);
    expect(g.summary(currentFrame: 2), isNull);
  });
}
