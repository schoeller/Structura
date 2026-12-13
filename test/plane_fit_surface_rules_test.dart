import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:structura/model/scan.dart';
import 'package:structura/vectorize/plane_fit.dart';
import 'package:structura/vectorize/plane_objects.dart';

/// Synthetic geometry regressions for review item I07 (repair plane
/// fitting) — the rules the REAL-scan fixtures cannot pin down exactly,
/// each on a scene small enough to reason about:
///
///   1. duplicate WALL merge: two patches of one wall folded ≤
///      [duplicateMaxAngleDeg] (12°) apart and ≤ [duplicateMaxGapMeters]
///      (0.30 m) apart at the seam unite into ONE wall. Patches folded
///      further apart stay separate — the corridor live fixture
///      (live_fit_real_points_test.dart) holds that side: two ~12°-apart
///      wall patches 0.64 m apart at the union's centre must NOT merge
///      (the union's re-projected spread would exceed
///      [maxMergedThicknessMeters]).
///   2. one level per surface: a horizontal patch a full
///      [surfaceLevelStepMeters] (0.5 m) above the floor is a phantom
///      (a mis-detected table-top surface, Room_2's 1.0 m ghost) and is
///      demoted to `unclassifiedPlane`, counted in
///      [PlaneFitResult.inconsistentSurfaces]; a step ≤ 0.5 m beside the
///      floor (a platform) is a real second level and stays ground.
///   3. bent ceiling merge: two panels of one ceiling folded 40° apart —
///      beyond the strict 25° tier, inside the 45° band tier — merge
///      into ONE ceiling reporting the member planes' spread as
///      [PrimitiveObject.thicknessMeters].
///   4. rectilinear wall outlines: a wall with a doorway notch opening
///      through its boundary gets an outline that follows the notch
///      (more than 4 vertices, area below the convex hull's); a plain
///      rectangular wall keeps its 4-vertex hull.
///
/// Every scene is built from deterministic 5 cm triangle grids (no
/// Random, no clock — the same builder pattern as
/// plane_fit_ceiling_real_test.dart), so the fits are reproducible.

/// Grows a triangle mesh patch by patch (consistent winding → sane
/// derived normals for the fit's normal gate).
class Builder {
  final List<double> pos = [];
  final List<int> idx = [];

  void grid({
    required List<double> origin,
    required List<double> uAxis,
    required List<double> vAxis,
    required int stepsU,
    required int stepsV,
  }) {
    final ids = List.generate(
      stepsU + 1,
      (_) => List<int>.filled(stepsV + 1, 0),
    );
    for (var i = 0; i <= stepsU; i++) {
      for (var j = 0; j <= stepsV; j++) {
        ids[i][j] = pos.length ~/ 3;
        pos
          ..add(origin[0] + uAxis[0] * i + vAxis[0] * j)
          ..add(origin[1] + uAxis[1] * i + vAxis[1] * j)
          ..add(origin[2] + uAxis[2] * i + vAxis[2] * j);
      }
    }
    for (var i = 0; i < stepsU; i++) {
      for (var j = 0; j < stepsV; j++) {
        final a = ids[i][j], b = ids[i + 1][j];
        final c = ids[i][j + 1], d = ids[i + 1][j + 1];
        idx
          ..add(a)
          ..add(b)
          ..add(c)
          ..add(b)
          ..add(d)
          ..add(c);
      }
    }
  }

  MeshData mesh() => MeshData(
        positions: Float32List.fromList(pos),
        indices: Uint32List.fromList(idx),
      );
}

/// Shoelace area of a wall outline projected to its (u, v) plane — for
/// these axis-aligned scenes the (x, y) projection is the wall plane.
double outlineArea(PrimitiveObject o) {
  var a = 0.0;
  for (var i = 0; i < o.outline.length; i++) {
    final p = o.outline[i];
    final q = o.outline[(i + 1) % o.outline.length];
    a += p.x * q.y - q.x * p.y;
  }
  return (a / 2).abs();
}

void main() {
  group('duplicate wall merge (I07)', () {
    // One wall x = 2 (y 0..2.5, z −2.5..0) whose right half is folded
    // 5° about the vertical at the seam — the two halves' planes are
    // 10° apart, within [duplicateMaxAngleDeg] (12°), and ≤
    // [duplicateMaxGapMeters] apart across the union. A floor (y=−2.5)
    // and ceiling (y=2.5) give the height bands sane bounds.
    test('two wall patches folded 10° apart merge into ONE wall', () {
      final t = math.tan(5 * math.pi / 180);
      final b = Builder();
      b.grid(
        origin: [0, 0, 0], // left half: the x = 0 plane, x 0..2
        uAxis: [0.05, 0, 0],
        vAxis: [0, 0.05, 0],
        stepsU: 40,
        stepsV: 50,
      );
      b.grid(
        origin: [2, 0, 0], // right half folded 5° about the seam
        uAxis: [0.05, 0, 0.05 * t],
        vAxis: [0, 0.05, 0],
        stepsU: 40,
        stepsV: 50,
      );
      b.grid(
        origin: [-1, -2.5, -2],
        uAxis: [0.1, 0, 0],
        vAxis: [0, 0, 0.1],
        stepsU: 60,
        stepsV: 40,
      );
      b.grid(
        origin: [-1, 2.5, -2],
        uAxis: [0.1, 0, 0],
        vAxis: [0, 0, 0.1],
        stepsU: 60,
        stepsV: 40,
      );
      final r = fitPlanes(b.mesh(), const [], scanId: 'twin-wall-10deg');

      final walls = r.objects.where((o) => o.cls == VectorClass.wall);
      expect(walls, hasLength(1), reason: 'the fold is 10° — within the '
          '${duplicateMaxAngleDeg.toStringAsFixed(0)}° duplicate gate — '
          'so both halves are one physical wall',);
      final wall = walls.single;
      // One half alone is ~2,091 vertices; the merged wall holds both.
      expect(wall.inlierCount, greaterThan(3000));
      expect(wall.thicknessMeters, isNull,
          reason: 'a coplanar-fold merge is not a thick surface — the '
              'twins\' spread must not be reported as wall thickness',);
    });
  });

  group('one level per surface (I07)', () {
    // A 4 × 3 m floor at y = 0, a 2 × 2 m phantom slab a full metre
    // above it, and a ceiling at y = 2.5.
    Builder phantomScene() {
      final b = Builder();
      b.grid(
        origin: [-2, 0, -1.5],
        uAxis: [0.05, 0, 0],
        vAxis: [0, 0, 0.05],
        stepsU: 80,
        stepsV: 60,
      );
      b.grid(
        origin: [-1, 1.0, -1],
        uAxis: [0.05, 0, 0],
        vAxis: [0, 0, 0.05],
        stepsU: 40,
        stepsV: 40,
      );
      b.grid(
        origin: [-2, 2.5, -1.5],
        uAxis: [0.05, 0, 0],
        vAxis: [0, 0, 0.05],
        stepsU: 80,
        stepsV: 60,
      );
      return b;
    }

    test('a ground patch 1.0 m above the floor is demoted and counted',
        () {
      final r = fitPlanes(phantomScene().mesh(), const [],
          scanId: 'phantom-ground',);
      final grounds = r.objects.where((o) => o.cls == VectorClass.ground);
      expect(grounds, hasLength(1), reason: 'one room, one floor level — '
          'the 1.0 m slab is a full [surfaceLevelStepMeters] step above '
          'the real floor and cannot be a second level',);
      expect(grounds.single.frame.centroid.y, lessThan(0.1),
          reason: 'the REAL floor (the lowest, largest level) is the one '
              'that keeps the class',);
      expect(
        r.objects.any((o) =>
            o.cls == VectorClass.unclassifiedPlane &&
            (o.frame.centroid.y - 1.0).abs() < 0.1,),
        isTrue,
        reason: 'the phantom is demoted, not deleted',
      );
      expect(r.inconsistentSurfaces, 1,
          reason: 'the demotion is reported so the caller knows a '
              'surface level was inconsistent',);
    });

    // A small tilted patch ON the floor: 0.2 m above it at its low edge,
    // tilted 1.9° like the real Corridor_2c patch (200 points inside an
    // 11,863-point floor).
    Builder patchOnFloorScene({
      required List<double> uAxis,
      List<double>? origin,
      int steps = 12,
    }) {
      final b = Builder();
      // 4 × 3 m floor and its ceiling.
      for (final y in [0.0, 2.5]) {
        b.grid(
          origin: [-2, y, -1.5],
          uAxis: [0.05, 0, 0],
          vAxis: [0, 0, 0.05],
          stepsU: 80,
          stepsV: 60,
        );
      }
      b.grid(
        origin: origin ?? [-0.3, 0.2, -0.3],
        uAxis: uAxis,
        vAxis: [0, 0, 0.05],
        stepsU: steps,
        stepsV: 12,
      );
      return b;
    }

    test('a small patch lying on the floor is not a second floor level',
        () {
      // 0.6 m × 0.6 m, rising 0.106 m over 0.6 m (10°), its low edge 0.2 m
      // above the floor: 3.4% of the floor. Tilts at least 5° off the floor
      // (the merge angle gate) are used: a patch within 5° and over the
      // floor's footprint is first united with the floor by the
      // thick-surface merge (max 0.35 m; one ground reporting 0.21 m
      // thickness), so the level rule never sees it. The real Corridor_2c
      // patch was only 1.9° off its floor and stayed apart on the phone.
      final r = fitPlanes(
        patchOnFloorScene(uAxis: [0.05, 0.0088, 0]).mesh(),
        const [],
        scanId: 'patch-on-floor',
      );
      final grounds = r.objects.where((o) => o.cls == VectorClass.ground);
      expect(grounds, hasLength(1),
          reason: 'a patch inside the floor\'s footprint, under one step '
              'above its plane and a small share of its points, is not a '
              'level',);
      expect(r.inconsistentSurfaces, 1, reason: 'demoted and counted');
    });

    test('a small surface whose points lie outside the floor stays ground',
        () {
      // Same patch, but beside the floor (x from 2.05 m: edge gap 0.05 m).
      final r = fitPlanes(
          patchOnFloorScene(
            uAxis: [0.05, 0.0017, 0],
            origin: [2.05, 0.2, -0.3],
          ).mesh(),
          const [],
          scanId: 'patch-beside-floor',
      );
      final grounds = r.objects.where((o) => o.cls == VectorClass.ground);
      expect(
        grounds,
        hasLength(2),
        reason: 'outside the footprint it is a level of its own',
      );
      expect(r.inconsistentSurfaces, 0);
    });

    test('a small surface inside the floor at a steep tilt stays ground',
        () {
      // The same footprint, but 40° to the floor: not a patch on it.
      final r = fitPlanes(patchOnFloorScene(uAxis: [0.05, 0.042, 0]).mesh(),
          const [],
          scanId: 'patch-steep',
      );
      final objects = r.objects
          .where((o) => o.cls == VectorClass.ground)
          .length;
      expect(objects, greaterThanOrEqualTo(1));
      expect(
        r.inconsistentSurfaces,
        0,
        reason: 'a tilted surface is not removed by the footprint rule',
      );
    });

    test('a small surface inside the floor but a step above it is demoted '
        'by the level rule, not by being inside', () {
      final r = fitPlanes(
          patchOnFloorScene(
            uAxis: [0.05, 0, 0],
            origin: [-0.3, 0.7, -0.3],
            steps: 60,
          ).mesh(),
          const [],
          scanId: 'patch-high',
      );
      final grounds = r.objects.where((o) => o.cls == VectorClass.ground);
      expect(grounds, hasLength(1));
      expect(r.inconsistentSurfaces, 1);
    });

    test('a 0.4 m platform beside the floor is a real level and stays '
        'ground', () {
      final b = Builder();
      b.grid(
        origin: [-2, 0, -1.5],
        uAxis: [0.05, 0, 0],
        vAxis: [0, 0, 0.05],
        stepsU: 80,
        stepsV: 60,
      );
      // Beside, not above, the floor — no overlap, so the thick-surface
      // rule cannot unite them and the level rule decides.
      b.grid(
        origin: [2, 0.4, -1],
        uAxis: [0.05, 0, 0],
        vAxis: [0, 0, 0.05],
        stepsU: 40,
        stepsV: 40,
      );
      b.grid(
        origin: [-2, 2.5, -1.5],
        uAxis: [0.05, 0, 0],
        vAxis: [0, 0, 0.05],
        stepsU: 80,
        stepsV: 60,
      );
      final r = fitPlanes(b.mesh(), const [], scanId: 'platform-ground');

      final grounds = r.objects.where((o) => o.cls == VectorClass.ground);
      expect(grounds, hasLength(2), reason: 'a step below '
          '[surfaceLevelStepMeters] is furniture grade, not a phantom',);
      final levels = grounds.map((o) => o.frame.centroid.y).toList()..sort();
      expect(levels.first, lessThan(0.1));
      expect(levels.last, greaterThan(0.3));
      expect(r.inconsistentSurfaces, 0,
          reason: 'both levels are mutually consistent',);
    });
  });

  group('bent ceiling merge (I07)', () {
    test('two ceiling panels folded 40° apart merge into ONE ceiling '
        'reporting thickness', () {
      final t = math.tan(20 * math.pi / 180);
      final b = Builder();
      b.grid(
        origin: [-2, 2.5 + 2 * t, -1.5], // left panel, high edge out left
        uAxis: [0.05, -0.05 * t, 0],
        vAxis: [0, 0, 0.05],
        stepsU: 40,
        stepsV: 60,
      );
      b.grid(
        origin: [0, 2.5, -1.5], // right panel: y = 2.5 + tan20°·x
        uAxis: [0.05, 0.05 * t, 0],
        vAxis: [0, 0, 0.05],
        stepsU: 40,
        stepsV: 60,
      );
      b.grid(
        origin: [-2.5, 0, -2],
        uAxis: [0.1, 0, 0],
        vAxis: [0, 0, 0.1],
        stepsU: 50,
        stepsV: 40,
      );
      final r = fitPlanes(b.mesh(), const [], scanId: 'folded-ceiling');

      final ceilings =
          r.objects.where((o) => o.cls == VectorClass.ceiling).toList();
      expect(ceilings, hasLength(1), reason: 'the 40° relative fold is '
          'beyond the strict 25° ceiling tier but both panels sit in the '
          'top band within the 45° band tier — one bent ceiling',);
      final ceiling = ceilings.single;
      expect(ceiling.inlierCount, greaterThan(4000),
          reason: 'both panels (~2,091 vertices each) are members',);
      expect(ceiling.thicknessMeters, isNotNull);
      expect(ceiling.thicknessMeters!, greaterThan(0.05));
      // The fold spans 2·tan20° ≈ 0.73 m over the panels — the reported
      // thickness is the member planes' re-projected spread around the
      // merged fit (measured 0.23 here), not the fold gap.
      expect(ceiling.thicknessMeters!, lessThan(0.5),
          reason: 'beyond [maxMergedThicknessMeters] the merge is '
              'refused outright — honesty cap on every union',);
    });
  });

  group('rectilinear wall outlines (I07)', () {
    Builder notchedScene() {
      final b = Builder();
      b.grid(
        origin: [0, 0, 0], // left jamb: x 0..1.5
        uAxis: [0.05, 0, 0],
        vAxis: [0, 0.05, 0],
        stepsU: 30,
        stepsV: 50,
      );
      b.grid(
        origin: [2.5, 0, 0], // right jamb: x 2.5..4
        uAxis: [0.05, 0, 0],
        vAxis: [0, 0.05, 0],
        stepsU: 30,
        stepsV: 50,
      );
      b.grid(
        origin: [1.5, 0, 0], // under the door: x 1.5..2.5, y 0..1
        uAxis: [0.05, 0, 0],
        vAxis: [0, 0.05, 0],
        stepsU: 20,
        stepsV: 20,
      );
      b.grid(
        origin: [-1, -2.5, -2],
        uAxis: [0.1, 0, 0],
        vAxis: [0, 0, 0.1],
        stepsU: 60,
        stepsV: 40,
      );
      b.grid(
        origin: [-1, 2.5, -2],
        uAxis: [0.1, 0, 0],
        vAxis: [0, 0, 0.1],
        stepsU: 60,
        stepsV: 40,
      );
      return b;
    }

    test('a wall with a doorway notch outlines AROUND the notch', () {
      final r = fitPlanes(notchedScene().mesh(), const [],
          scanId: 'notched-wall',);
      final walls = r.objects.where((o) => o.cls == VectorClass.wall);
      expect(walls, hasLength(1));
      final outline = walls.single.outline;
      expect(outline.length, greaterThanOrEqualTo(6),
          reason: 'the doorway opens through the boundary — the outline '
              'must step around it instead of spanning it like the hull',);
      final area = outlineArea(walls.single);
      // Hull: 4 × 2.5 = 10 m². The notch removes ~1.2 m² of hull that
      // covered open air.
      expect(area, greaterThan(8.0), reason: 'the jambs and the lintel '
          'stay inside the outline',);
      expect(area, lessThan(9.5), reason: 'the notch is excluded — '
          'the hull (10 m²) would cover open doorway air',);
    });

    test('a rectangular wall keeps its 4-vertex hull outline', () {
      final b = Builder();
      b.grid(
        origin: [0, 0, 0],
        uAxis: [0.05, 0, 0],
        vAxis: [0, 0.05, 0],
        stepsU: 80,
        stepsV: 50,
      );
      b.grid(
        origin: [-1, -2.5, -2],
        uAxis: [0.1, 0, 0],
        vAxis: [0, 0, 0.1],
        stepsU: 60,
        stepsV: 40,
      );
      b.grid(
        origin: [-1, 2.5, -2],
        uAxis: [0.1, 0, 0],
        vAxis: [0, 0, 0.1],
        stepsU: 60,
        stepsV: 40,
      );
      final r = fitPlanes(b.mesh(), const [], scanId: 'rectangle-wall');

      final walls = r.objects.where((o) => o.cls == VectorClass.wall);
      expect(walls, hasLength(1));
      expect(walls.single.outline.length, 4,
          reason: 'no notch, no step shape — the hull is already the '
              'tight outline and the rectilinear trace must not replace '
              'it with anything busier',);
      expect(outlineArea(walls.single), closeTo(4.0 * 2.5, 0.1));
    });
  });
}
