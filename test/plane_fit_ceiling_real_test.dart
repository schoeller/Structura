import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:structura/model/scan.dart';
import 'package:structura/vectorize/plane_fit.dart';
import 'package:structura/vectorize/plane_objects.dart';
import 'package:vector_math/vector_math_64.dart';

/// Ceiling regressions from a REAL 3 × 3.1 × 5.4 m room scan captured with
/// the phone pointed at the CEILING (test/fixtures/ceiling_scan_points.f32 —
/// 5,590 little-endian float32 XYZ points, scan frame; floor y ≈ −1.2,
/// ceiling y ≈ +1.0…+1.4, walls near-vertical).
///
/// The defects, with the full-scan evidence:
///
///   1. the ceiling's patches measured up to ~20° from horizontal (tracking
///      drift while the phone points up) and the 15° horizontal tolerance
///      classed nearly all of them `unclassifiedPlane` — ground/ceiling now
///      tolerate [PlaneFitOptions.ceilingMaxTiltDeg] (25°);
///   2. pieces of the ONE ceiling did not merge (different tilts and
///      heights within ~0.3 m) — near-horizontal pieces in the upper half
///      whose axes differ by up to the ceiling tolerance and whose gap is
///      ≤ [maxThickCeilingGapMeters] now merge like thick walls, reporting
///      [PrimitiveObject.thicknessMeters];
///   3. drift also tilted near-vertical surfaces off the 15° wall band —
///      a plane within [PlaneFitOptions.wallMaxDriftTiltDeg] (25°) of
///      vertical whose centroid lies between the height range's quarters
///      classes wall;
///   4. tilt alone cannot finish the job: the height-BAND rule (see
///      [PlaneFitOptions.heightBandCeilingFraction] and siblings) classes
///      by position after every exact tilt rule failed — a ceiling is the
///      room's TOP surface even where it slopes.
///
/// Honest fixture note: this 5,590-point slice is roughly 1/8 of the full
/// scan (the evidence's 698-point patch appears here as an ~87-point
/// region). At slice density the SEEDLESS positions-only fits bend the
/// bigger ceiling fragments to 26–36° from horizontal — beyond the exact
/// 25° tilt tolerance, so tilt-only classing left them `unclassifiedPlane`.
/// The height-band rule now finishes the classification: those fragments'
/// centroids sit in the top 30% of the height range and 27–36° is within
/// the band's 45° tilt tolerance, so all five ceiling regions class
/// ceiling (the ≈87-point ≈23° patch via the exact rule; the four 27–36°
/// fragments via the band) and the one-ceiling merge (review item I07 —
/// one room, one ceiling) unites them into ONE object reporting the
/// member planes' spread as its thickness, next to the two walls. The
/// two smaller evidence patches (131/78 pts ≈ 16/10 points here) fall
/// below `minRegionPoints` and cannot appear at all. The full-scan
/// 12–20° patches are covered by the synthetic drift tests below.
/// Grows a triangle mesh patch by patch (consistent winding → sane derived
/// normals for the fit's normal gate). No Random, no clock.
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

void main() {
  // Plane tilt from the horizontal plane, degrees (0° = vertical wall).
  double tiltFromHorizontal(Vector3 n) =>
      90.0 - math.asin(n.y.abs().clamp(0.0, 1.0)) * 180.0 / math.pi;
  // Plane tilt from the vertical axis, degrees (0° = vertical wall).
  double tiltFromVertical(Vector3 n) =>
      math.asin(n.y.abs().clamp(0.0, 1.0)) * 180.0 / math.pi;

  // The fixture as a positions-only buffer (the live snapshot's shape: no
  // indices, no normals — the fitter derives what it needs).
  Float32List loadCeilingFixture() {
    final b =
        File('test/fixtures/ceiling_scan_points.f32').readAsBytesSync();
    final floats = b.length ~/ 4;
    final bd = ByteData.sublistView(b);
    final out = Float32List(floats);
    for (var i = 0; i < floats; i++) {
      out[i] = bd.getFloat32(4 * i, Endian.little);
    }
    return out;
  }

  // A 4 × 3 m floor at y = 0 (x −2..2, z −1.5..1.5), 5 cm grid.
  void addFloor(Builder b) {
    b.grid(
      origin: [-2, 0, -1.5],
      uAxis: [0.05, 0, 0],
      vAxis: [0, 0, 0.05],
      stepsU: 80,
      stepsV: 60,
    );
  }

  ScanPlaneInfo plane(String type, List<double> c, List<double> n) =>
      ScanPlaneInfo(
        type: type,
        cx: c[0],
        cy: c[1],
        cz: c[2],
        nx: n[0],
        ny: n[1],
        nz: n[2],
        extentX: 1,
        extentZ: 1,
        polygonVertices: 0,
      );

  group('real ceiling scan (fixture, positions-only, no seeds)', () {
    test('the drift-tilted ceiling patches class ceiling (exact rule + '
        'height band)', () {
      final positions = loadCeilingFixture();
      final mesh = MeshData(positions: positions, indices: Uint32List(0));
      final (boundsMin, boundsMax) = mesh.bounds();
      final heightRange = boundsMax.y - boundsMin.y;
      final ceilingBandBottomY =
          boundsMax.y -
              PlaneFitOptions.heightBandCeilingFraction * heightRange;
      final r = fitPlanes(mesh, const [], scanId: 'ceiling-fixture');
      expect(r.pointCount, 5590);

      final ceilings =
          r.objects.where((o) => o.cls == VectorClass.ceiling).toList();
      // Review item I07 (repair plane fitting): pieces of ONE ceiling
      // merge into ONE object. What the fixture yields now: the five
      // ceiling regions (the ≈87-point ≈23° patch plus the four larger
      // fragments the height band classes ceiling) unite through the
      // ceiling merge — the exact-tilt tier pulls in the ≈23° patch, the
      // band tier (fold gap, not midpoint gap — bent pieces fold along a
      // shared edge, where the midpoint gap grows with the fold depth)
      // pulls in the 27–36° fragments — see [_mergeRule].
      expect(ceilings, hasLength(1));
      final c = ceilings.single;
      expect(
        tiltFromHorizontal(c.normal),
        lessThanOrEqualTo(PlaneFitOptions().ceilingMaxTiltDeg),
        reason: 'the merged refit lands back inside the exact tolerance',
      );
      expect(
        c.inlierCount,
        greaterThanOrEqualTo(900),
        reason: 'the merge unions the members\' inliers',
      );
      expect(
        c.frame.centroid.y,
        greaterThanOrEqualTo(ceilingBandBottomY),
        reason: 'the top band is what classed the bent fragments',
      );
      expect(
        c.thicknessMeters,
        isNotNull,
        reason: 'the merge is a THICK one, so the ceiling reports the '
            'member planes\' spread — the drift-bent surface\'s honest '
            'thickness',
      );
    });

    test('exact tilt rules win: drift wall and strict wall stay walls, '
        'and no ceiling comes from the middle band', () {
      final positions = loadCeilingFixture();
      final mesh = MeshData(positions: positions, indices: Uint32List(0));
      final (boundsMin, boundsMax) = mesh.bounds();
      final heightRange = boundsMax.y - boundsMin.y;
      final lowerQuarter = boundsMin.y + heightRange / 4;
      final upperQuarter = boundsMax.y - heightRange / 4;
      final groundBandTopY =
          boundsMin.y +
              PlaneFitOptions.heightBandGroundFraction * heightRange;
      final ceilingBandBottomY =
          boundsMax.y -
              PlaneFitOptions.heightBandCeilingFraction * heightRange;
      final r = fitPlanes(mesh, const [], scanId: 'ceiling-fixture-2');

      // The observed split on the fixture: the four drift-bent fragments
      // (27–36° from horizontal, centroids in the top 30%) class ceiling
      // via the height band — before the band rule they were the four
      // `unclassifiedPlane` objects this test pinned; the ≈23° patch
      // classes ceiling via the exact rule; and review item I07's
      // one-ceiling merge unites all five into ONE object (the room's
      // TOP surface is one ceiling even where drift bent it). Both walls
      // are unchanged.
      expect(
        r.objects.where((o) => o.cls == VectorClass.ceiling),
        hasLength(1),
        reason: 'five ceiling regions, one merged ceiling',
      );
      expect(
        r.objects.where((o) => o.cls == VectorClass.wall),
        hasLength(2),
      );
      expect(
        r.objects.where((o) => o.cls == VectorClass.unclassifiedPlane),
        hasLength(0),
        reason: 'every fragment is now classed: 27–36° from horizontal is '
            'inside the top band\'s 45° tolerance',
      );
      expect(
        r.objects.where((o) => o.cls == VectorClass.ground),
        isEmpty,
        reason: 'no fitted region sits in the bottom band on this slice',
      );
      // Band discipline: any ground/ceiling here was classed from a
      // top/bottom-band centroid (or the exact rules) — never from the
      // middle band.
      for (final o in r.objects) {
        if (o.cls == VectorClass.ceiling) {
          expect(
            o.frame.centroid.y,
            greaterThanOrEqualTo(ceilingBandBottomY),
            reason: '${o.inlierCount} pts: a ceiling must sit in the top '
                'band or clear the exact tilt rule above mid-height',
          );
        }
        if (o.cls == VectorClass.ground) {
          expect(
            o.frame.centroid.y,
            lessThanOrEqualTo(groundBandTopY),
          );
        }
      }
      final driftWalls = r.objects
          .where((o) =>
              o.cls == VectorClass.wall && tiltFromVertical(o.normal) > 15.0,)
          .toList();
      expect(driftWalls, hasLength(1));
      expect(driftWalls.single.inlierCount, greaterThanOrEqualTo(140));
      // The exact drift rule wins before the bands: the drift wall's
      // centroid stays between the quarters (and just below the top band
      // at ≈0.69 of the range — a band-classed wall would need the
      // middle band).
      expect(
        driftWalls.single.frame.centroid.y,
        greaterThanOrEqualTo(lowerQuarter),
      );
      expect(
        driftWalls.single.frame.centroid.y,
        lessThanOrEqualTo(upperQuarter),
      );
    });

    test('the height-band constants are the named values', () {
      expect(PlaneFitOptions.heightBandCeilingFraction, 0.30);
      expect(PlaneFitOptions.heightBandGroundFraction, 0.25);
      expect(PlaneFitOptions.ceilingMaxBandTiltDeg, 45.0);
      expect(PlaneFitOptions.groundMaxBandTiltDeg, 30.0);
      expect(PlaneFitOptions.wallMaxBandTiltDeg, 40.0);
    });

    test('the fit is deterministic on real points', () {
      final mesh = MeshData(
        positions: loadCeilingFixture(),
        indices: Uint32List(0),
      );
      final a = fitPlanes(mesh, const [], scanId: 'det');
      final b = fitPlanes(mesh, const [], scanId: 'det');
      expect(a.objects.length, b.objects.length);
      for (var i = 0; i < a.objects.length; i++) {
        expect(
          a.objects[i].toJson(),
          b.objects[i].toJson(),
          reason: 'object $i differs',
        );
      }
    });
  });

  group('drift classing (the evidence geometry, synthetic)', () {
    test('a ceiling tilted 20° from horizontal classes ceiling — the full '
        'scan\'s patches were 12–20° and the old 15° band dropped them', () {
      final b = Builder();
      addFloor(b);
      // Ceiling y = 2.5 + tan20°·x for x −2..2, z −1.5..1.5.
      final t = math.tan(20 * math.pi / 180);
      b.grid(
        origin: [-2, 2.5 - t * 2, -1.5],
        uAxis: [0.05, 0.05 * t, 0],
        vAxis: [0, 0, 0.05],
        stepsU: 80,
        stepsV: 60,
      );
      final r = fitPlanes(b.mesh(), const [], scanId: 'drift-ceil');
      final ceilings =
          r.objects.where((o) => o.cls == VectorClass.ceiling).toList();
      expect(ceilings, hasLength(1));
      expect(tiltFromHorizontal(ceilings.single.normal), closeTo(20, 2));
      expect(ceilings.single.frame.centroid.y, greaterThan(2.0));
      expect(
        r.objects.where((o) => o.cls == VectorClass.ground),
        hasLength(1),
        reason: 'the floor is untouched',
      );
    });

    test('a ground plane tilted 20° classes ground', () {
      final b = Builder();
      // Tilted floor y = 0.3 + tan20°·x for x −2..2 (its left edge dips to
      // −0.43 — still the room's lowest surface), plus a flat ceiling.
      final t = math.tan(20 * math.pi / 180);
      b.grid(
        origin: [-2, 0.3 - t * 2, -1.5],
        uAxis: [0.05, 0.05 * t, 0],
        vAxis: [0, 0, 0.05],
        stepsU: 80,
        stepsV: 60,
      );
      b.grid(
        origin: [-2, 2.5, -1.5],
        uAxis: [0.05, 0, 0],
        vAxis: [0, 0, 0.05],
        stepsU: 80,
        stepsV: 60,
      );
      final r = fitPlanes(b.mesh(), const [], scanId: 'drift-ground');
      final grounds =
          r.objects.where((o) => o.cls == VectorClass.ground).toList();
      expect(grounds, hasLength(1));
      expect(tiltFromHorizontal(grounds.single.normal), closeTo(20, 2));
      expect(
        r.objects.where((o) => o.cls == VectorClass.ceiling),
        hasLength(1),
      );
    });

    test('a wall tilted 20° from vertical with a mid-height centroid '
        'classes wall (drift band)', () {
      final b = Builder();
      addFloor(b);
      // Wall along x 0..2, rising y 0.1..2.45 while drifting z 0..0.86:
      // normal (0, ∓sin20°, ±cos20°) → 20° from vertical.
      final s = math.sin(20 * math.pi / 180);
      final c = math.cos(20 * math.pi / 180);
      b.grid(
        origin: [0, 0.1, 0],
        uAxis: [0.05, 0, 0],
        vAxis: [0, 0.05 * c, 0.05 * s],
        stepsU: 40,
        stepsV: 50,
      );
      final r = fitPlanes(b.mesh(), const [], scanId: 'drift-wall');
      final walls =
          r.objects.where((o) => o.cls == VectorClass.wall).toList();
      expect(walls, hasLength(1), reason: 'one drift-tilted wall');
      expect(tiltFromVertical(walls.single.normal), closeTo(20, 2));
      expect(
        r.objects.where((o) => o.cls == VectorClass.ceiling),
        isEmpty,
        reason: 'the tilted wall is no ceiling',
      );
      expect(
        r.objects.where((o) => o.cls == VectorClass.ground),
        hasLength(1),
      );
    });

    test('a plane 30° from vertical with a mid-band centroid classes wall '
        '(height-band rule — expectation deliberately updated)', () {
      final b = Builder();
      addFloor(b);
      final s = math.sin(30 * math.pi / 180);
      final c = math.cos(30 * math.pi / 180);
      b.grid(
        origin: [0, 0.1, 0],
        uAxis: [0.05, 0, 0],
        vAxis: [0, 0.05 * c, 0.05 * s],
        stepsU: 40,
        stepsV: 50,
      );
      final mesh = b.mesh();
      final (boundsMin, boundsMax) = mesh.bounds();
      final heightRange = boundsMax.y - boundsMin.y;
      final groundBandTopY =
          boundsMin.y +
              PlaneFitOptions.heightBandGroundFraction * heightRange;
      final ceilingBandBottomY =
          boundsMax.y -
              PlaneFitOptions.heightBandCeilingFraction * heightRange;
      final r = fitPlanes(mesh, const [], scanId: 'steep');
      // Steep-but-not-horizontal: 30° off vertical, 60° off horizontal.
      final steep = r.objects
          .where((o) =>
              tiltFromVertical(o.normal) > 25.0 &&
              tiltFromVertical(o.normal) < 65.0,)
          .toList();
      expect(steep, hasLength(1));
      expect(tiltFromVertical(steep.single.normal), closeTo(30, 2));
      // Premise: the plane's centroid is in the MIDDLE band (above the
      // ground band, below the ceiling band) — so neither position band
      // claims it.
      expect(steep.single.frame.centroid.y, greaterThan(groundBandTopY));
      expect(
        steep.single.frame.centroid.y,
        lessThan(ceilingBandBottomY),
      );
      // DELIBERATE expectation change (was `unclassifiedPlane`): under the
      // height-band rule a middle-band plane up to
      // [PlaneFitOptions.wallMaxBandTiltDeg] (40°) from vertical classes
      // wall — a mid-band centroid already argues "wall, not floor or
      // ceiling", and 30° of drift sits inside that tolerance. It is
      // still explicitly not ground and not ceiling.
      expect(steep.single.cls, VectorClass.wall);
      expect(steep.single.cls, isNot(VectorClass.ground));
      expect(steep.single.cls, isNot(VectorClass.ceiling));
    });

    test('a plane 60° from vertical (30° from horizontal) in the middle '
        'band stays unclassifiedPlane — no band takes it', () {
      final b = Builder();
      addFloor(b);
      final s = math.sin(60 * math.pi / 180);
      final c = math.cos(60 * math.pi / 180);
      b.grid(
        origin: [0, 0.1, 0],
        uAxis: [0.05, 0, 0],
        vAxis: [0, 0.05 * c, 0.05 * s],
        stepsU: 40,
        stepsV: 50,
      );
      final mesh = b.mesh();
      final (boundsMin, boundsMax) = mesh.bounds();
      final heightRange = boundsMax.y - boundsMin.y;
      final groundBandTopY =
          boundsMin.y +
              PlaneFitOptions.heightBandGroundFraction * heightRange;
      final ceilingBandBottomY =
          boundsMax.y -
              PlaneFitOptions.heightBandCeilingFraction * heightRange;
      final r = fitPlanes(mesh, const [], scanId: 'steeper');
      // The floor is horizontal (90° from vertical) — filter it out and
      // keep the 60°-from-vertical plane.
      final steep = r.objects
          .where((o) =>
              tiltFromVertical(o.normal) > 45.0 &&
              tiltFromVertical(o.normal) < 75.0,)
          .toList();
      expect(steep, hasLength(1));
      final o = steep.single;
      expect(tiltFromVertical(o.normal), closeTo(60, 2));
      // Premise: middle band — the near-horizontal surface fails both
      // position bands (a drift-warped table top: horizontal-ish, but
      // furniture, not the room's top or bottom surface).
      expect(o.frame.centroid.y, greaterThan(groundBandTopY));
      expect(o.frame.centroid.y, lessThan(ceilingBandBottomY));
      // 30° from horizontal is beyond the exact 25° ground/ceiling
      // tolerance, the top/bottom bands reject the position, and 60° from
      // vertical is beyond the wall band's 40° — nothing classes it.
      expect(o.cls, VectorClass.unclassifiedPlane);
    });
  });

  group('drift-tilted ceiling merge', () {
    // Two pieces of ONE ceiling tilted ±12° (24° apart — inside the 25°
    // ceiling tolerance), their planes 0.3 m apart at the overlapping seam,
    // footprints overlapping over 1.5 of 2.0 m. Detected seeds keep the
    // pieces deterministic (as the thick-wall regression does).
    (PlaneFitResult, MeshData) buildSplitCeiling(double halfTiltDeg) {
      final t = math.tan(halfTiltDeg * math.pi / 180);
      final s = math.sin(halfTiltDeg * math.pi / 180);
      final c = math.cos(halfTiltDeg * math.pi / 180);
      final b = Builder();
      addFloor(b);
      // Piece A: y = 2.5 + t·x, x −1.25..0.75, z −1.5..1.5.
      b.grid(
        origin: [-1.25, 2.5 - t * 1.25, -1.5],
        uAxis: [0.05, 0.05 * t, 0],
        vAxis: [0, 0, 0.05],
        stepsU: 40,
        stepsV: 60,
      );
      // Piece B: y = 2.8 − t·x, x −0.75..1.25, z −1.5..1.5 — 0.3 m above A
      // at the seam (x = 0), overlapping A's footprint.
      b.grid(
        origin: [-0.75, 2.8 + t * 0.75, -1.5],
        uAxis: [0.05, -0.05 * t, 0],
        vAxis: [0, 0, 0.05],
        stepsU: 40,
        stepsV: 60,
      );
      final seeds = [
        plane('HORIZONTAL_UPWARD', [0, 0, 0], [0, 1, 0]),
        plane('HORIZONTAL_UPWARD', [-0.25, 2.5 - t * 0.25, 0], [-s, c, 0]),
        plane('HORIZONTAL_UPWARD', [-0.25, 2.8 + t * 0.25, 0], [s, c, 0]),
      ];
      return (fitPlanes(b.mesh(), seeds, scanId: 'ceil-merge'), b.mesh());
    }

    test('pieces 24° apart, ≤ 0.35 m apart in height, overlapping — merge '
        'into ONE ceiling reporting thickness', () {
      final (r, mesh) = buildSplitCeiling(12);
      final (boundsMin, boundsMax) = mesh.bounds();
      final midHeight = (boundsMin.y + boundsMax.y) / 2;
      final ceilings =
          r.objects.where((o) => o.cls == VectorClass.ceiling).toList();
      expect(ceilings, hasLength(1), reason: 'two pieces of one drift-'
          'tilted ceiling are ONE object',);
      final merged = ceilings.single;
      expect(merged.frame.centroid.y, greaterThan(midHeight));
      expect(
        tiltFromHorizontal(merged.normal),
        lessThanOrEqualTo(25.0),
        reason: 'the merged mid-plane is still near-horizontal',
      );
      // The thick-merge path reports the member planes' spread.
      expect(merged.thicknessMeters, isNotNull);
      expect(merged.thicknessMeters!, greaterThan(0.05));
      expect(merged.thicknessMeters!, lessThan(0.45));
      // Inliers are summed (two ~2,500-point pieces plus nothing else).
      expect(merged.inlierCount, greaterThan(4000));
      // The floor survives as its own object.
      expect(
        r.objects.where((o) => o.cls == VectorClass.ground),
        hasLength(1),
      );
    });

    test('pieces tilted 30° apart (beyond the 25° strict tier) merge via '
        'the 45° band tier into ONE ceiling', () {
      final (r, _) = buildSplitCeiling(15);
      final ceilings =
          r.objects.where((o) => o.cls == VectorClass.ceiling).toList();
      expect(ceilings, hasLength(1), reason: 'a 30° relative fold is '
          'beyond the strict ceiling tolerance but one bent ceiling — '
          'the band tier merges it (the real recording\'s 26–36° '
          'fragments stayed doubtful objects before)',);
      expect(ceilings.single.thicknessMeters, isNotNull,
          reason: 'the merge is a thick merge and reports its spread',);
      expect(ceilings.single.thicknessMeters!, greaterThan(0.05));
    });

    test('pieces tilted 50° apart (beyond the 45° band tier) stay separate '
        'ceilings', () {
      final (r, _) = buildSplitCeiling(25);
      final ceilings =
          r.objects.where((o) => o.cls == VectorClass.ceiling).toList();
      expect(ceilings, hasLength(2), reason: '50° of relative drift is '
          'beyond every ceiling merge tier',);
      expect(
        ceilings.every((o) => o.thicknessMeters == null),
        isTrue,
        reason: 'no thick merge happened',
      );
    });

    test('the ceiling thick gap is the named 0.35 m constant', () {
      expect(maxThickCeilingGapMeters, 0.35);
    });
  });

  // The mid-height reference (the exact ground/ceiling tilt rules' position
  // split) reads the TRIMMED vertical bounds
  // ([PlaneFitOptions.midHeightTrimFraction]), not the raw ones. Evidence:
  // a real iPhone corridor scan (v0.15.11 fit, 76,827 points) whose mesh
  // also holds a stair volume through an opening — ≈5% of vertices in a
  // ≈1.5 × 1 m footprint rising to y = 4.34 m — pushed the raw midpoint to
  // 1.47 m, ABOVE the corridor's real 1.14–1.25 m ceiling: both large
  // down-facing ceiling surfaces classed ground and the one-level rule
  // demoted them `unclassifiedPlane` as phantom floors (the phone's own
  // primitives.json shows the same two objects unclassified). The BANDS
  // and the drift-wall quarters keep the RAW bounds: a thin tail must not
  // shrink the bands a drift-bent ceiling fragment relies on.
  group('mid-height trim (tall localized structure above the room)', () {
    test('a ceiling below the RAW mid-height still classes ceiling when a '
        'tall column rises beside the room', () {
      final b = Builder();
      // Floor y = −1.4, ceiling y = 1.35 (x −2..2, z −1.5..1.5, 5 cm grid).
      b.grid(
        origin: [-2, -1.4, -1.5],
        uAxis: [0.05, 0, 0],
        vAxis: [0, 0, 0.05],
        stepsU: 80,
        stepsV: 60,
      );
      b.grid(
        origin: [-2, 1.35, -1.5],
        uAxis: [0.05, 0, 0],
        vAxis: [0, 0, 0.05],
        stepsU: 80,
        stepsV: 60,
      );
      // The stair column: a 1 m-wide vertical strip (x 2.2..3.2,
      // z −0.5..0.5) from the floor to y = 4.25 — ≈11% of the vertices,
      // the raw bounds' top. RAW mid = 1.425 (above the ceiling — the
      // defect); the 1% trim cuts the column's top five 5 cm rows down
      // to ≈3.95, so the trimmed mid ≈ 1.28 sits BELOW the ceiling.
      b.grid(
        origin: [2.2, -1.4, -0.5],
        uAxis: [0, 0, 0.05],
        vAxis: [0, 0.05, 0],
        stepsU: 20,
        stepsV: 112,
      );
      const rawMid = (-1.4 + 4.25) / 2;
      expect(
        rawMid,
        greaterThan(1.35),
        reason: 'premise: the raw '
            'mid-height sits above the ceiling — the defect being fixed',
      );
      final r = fitPlanes(b.mesh(), const [], scanId: 'tall-column');
      final ceilings =
          r.objects.where((o) => o.cls == VectorClass.ceiling).toList();
      expect(
        ceilings,
        hasLength(1),
        reason: 'the room\'s 1.35 m ceiling '
            'must class ceiling even though the raw mid-height (1.5 m) is '
            'above it — the trimmed reference reads the mesh\'s body',
      );
      expect(
        ceilings.single.frame.centroid.y,
        closeTo(1.35, 0.15),
      );
      expect(
        tiltFromHorizontal(ceilings.single.normal),
        lessThanOrEqualTo(25),
      );
      // Before the fix the ceiling classed ground below the raw mid and
      // the one-level rule demoted it — an inconsistent surface.
      expect(r.inconsistentSurfaces, 0);
      // The floor is still the floor.
      final grounds =
          r.objects.where((o) => o.cls == VectorClass.ground).toList();
      expect(grounds, hasLength(1));
      expect(grounds.single.frame.centroid.y, lessThan(-1.0));
    });

    test('a table top stays out of the ceiling class even beside a tall '
        'column', () {
      final b = Builder();
      // Floor y = 0, ceiling y = 2.6.
      b.grid(
        origin: [-2, 0, -1.5],
        uAxis: [0.05, 0, 0],
        vAxis: [0, 0, 0.05],
        stepsU: 80,
        stepsV: 60,
      );
      b.grid(
        origin: [-2, 2.6, -1.5],
        uAxis: [0.05, 0, 0],
        vAxis: [0, 0, 0.05],
        stepsU: 80,
        stepsV: 60,
      );
      // A 1 × 2 m table top at 0.75 m — horizontal, mid-room, NOT the
      // room's top surface.
      b.grid(
        origin: [-0.5, 0.75, -1],
        uAxis: [0.05, 0, 0],
        vAxis: [0, 0, 0.05],
        stepsU: 20,
        stepsV: 40,
      );
      // The tall column, as above, topping at y = 5.2.
      b.grid(
        origin: [2.2, 0, -0.5],
        uAxis: [0, 0, 0.05],
        vAxis: [0, 0.05, 0],
        stepsU: 20,
        stepsV: 104,
      );
      final r = fitPlanes(b.mesh(), const [], scanId: 'table-and-column');
      final ceilings =
          r.objects.where((o) => o.cls == VectorClass.ceiling).toList();
      expect(
        ceilings,
        hasLength(1),
        reason: 'the trim must not drop the '
            'mid-height below the room so far that the 2.6 m ceiling '
            'misses its class — exactly one ceiling, the room\'s',
      );
      expect(
        ceilings.single.frame.centroid.y,
        closeTo(2.6, 0.15),
      );
      // The table (0.75 m, > one 0.5 m level step above the floor) is a
      // phantom level at most — never a ceiling.
      final table = r.objects
          .where((o) => (o.frame.centroid.y - 0.75).abs() < 0.2)
          .toList();
      expect(table, hasLength(1));
      expect(table.single.cls, isNot(VectorClass.ceiling));
    });

    test('a beam underside 0.3 m below the ceiling never shows up as a '
        'second ceiling — it merges into the ceiling as thickness', () {
      final b = Builder();
      b.grid(
        origin: [-2, 0, -1.5],
        uAxis: [0.05, 0, 0],
        vAxis: [0, 0, 0.05],
        stepsU: 80,
        stepsV: 60,
      );
      b.grid(
        origin: [-2, 2.6, -1.5],
        uAxis: [0.05, 0, 0],
        vAxis: [0, 0, 0.05],
        stepsU: 80,
        stepsV: 60,
      );
      // A 2 × 1 m beam underside at 2.3 m — inside the ceiling's
      // footprint, 0.3 m below its plane.
      b.grid(
        origin: [-1, 2.3, -0.5],
        uAxis: [0.05, 0, 0],
        vAxis: [0, 0, 0.05],
        stepsU: 40,
        stepsV: 20,
      );
      final r = fitPlanes(b.mesh(), const [], scanId: 'beam-underside');
      final ceilings =
          r.objects.where((o) => o.cls == VectorClass.ceiling).toList();
      expect(
        ceilings,
        hasLength(1),
        reason: 'the beam underside is part '
            'of the ceiling structure (within the 0.35 m ceiling thick '
            'gap, outline inside the ceiling\'s) — ONE ceiling object '
            'carries it as thickness, never a second ceiling',
      );
      expect(ceilings.single.thicknessMeters, isNotNull);
      expect(ceilings.single.thicknessMeters!, greaterThan(0.2));
      expect(r.inconsistentSurfaces, 0);
      // The floor survives.
      expect(
        r.objects.where((o) => o.cls == VectorClass.ground),
        hasLength(1),
      );
    });
  });
}
