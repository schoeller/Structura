import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:structura/mesh/regularize.dart';
import 'package:structura/model/scan.dart';

/// regularize — straighten a synthetic wavy walled box against its (slightly
/// wrong) detected planes and measure the result.
///
/// Scene: a 2 × 2 × 2 m box (floor y=0, ceiling y=2, four walls) whose vertices
/// carry ±1 cm of deterministic pseudo-noise. The DETECTED planes are imperfect
/// the way ARCore's are: floor & ceiling normals tilted 2° out of vertical, one
/// wall recorded 2° off square, one wall recorded 2° out of vertical. The wall
/// GEOMETRY itself is flat — so after straightening, the snap band must land
/// exactly on the planes.
void main() {
  const deg = math.pi / 180.0;
  const snap = 0.03;

  // Deterministic noise in [−amp, +amp] — no Random, stable across runs.
  double hash01(int i, int c) {
    final s = math.sin(i * 12.9898 + c * 78.233) * 43758.5453;
    return s - s.floorToDouble();
  }

  double noise(int i, int c) => 0.01 * (2 * hash01(i, c) - 1);

  /// 2 × 2 × 2 m box: floor, ceiling, 4 walls as welded grids with ±1 cm noise.
  /// Grid steps are 0.25 m, so all coordinates are exact in binary floating
  /// point and shared edge/corner vertices dedup cleanly.
  MeshData wavyBox() {
    final base = <double>[];
    final vid = <String, int>{};
    final idx = <int>[];

    int vertex(double x, double y, double z) {
      final key =
          '${x.toStringAsFixed(6)}|${y.toStringAsFixed(6)}|${z.toStringAsFixed(6)}';
      return vid.putIfAbsent(key, () {
        base..add(x)..add(y)..add(z);
        return base.length ~/ 3 - 1;
      });
    }

    void grid(List<double> o, List<double> u, List<double> v) {
      const steps = 8; // 9×9 verts at 0.25 m
      final ids = List.generate(steps + 1, (_) => List<int>.filled(steps + 1, 0));
      for (var i = 0; i <= steps; i++) {
        for (var j = 0; j <= steps; j++) {
          ids[i][j] = vertex(
            o[0] + u[0] * i + v[0] * j,
            o[1] + u[1] * i + v[1] * j,
            o[2] + u[2] * i + v[2] * j,
          );
        }
      }
      for (var i = 0; i < steps; i++) {
        for (var j = 0; j < steps; j++) {
          final a = ids[i][j], b = ids[i + 1][j];
          final c = ids[i][j + 1], d = ids[i + 1][j + 1];
          idx..add(a)..add(b)..add(c)..add(b)..add(d)..add(c);
        }
      }
    }

    grid([-1, 0, -1], [0.25, 0, 0], [0, 0, 0.25]); // floor y = 0
    grid([-1, 2, -1], [0.25, 0, 0], [0, 0, 0.25]); // ceiling y = 2
    grid([-1, 0, -1], [0, 0, 0.25], [0, 0.25, 0]); // wall x = −1
    grid([1, 0, -1], [0, 0, 0.25], [0, 0.25, 0]); // wall x = +1
    grid([-1, 0, -1], [0.25, 0, 0], [0, 0.25, 0]); // wall z = −1
    grid([-1, 0, 1], [0.25, 0, 0], [0, 0.25, 0]); // wall z = +1

    final noisy = Float32List(base.length);
    for (var v = 0; v < base.length ~/ 3; v++) {
      noisy[v * 3] = base[v * 3] + noise(v, 1);
      noisy[v * 3 + 1] = base[v * 3 + 1] + noise(v, 2);
      noisy[v * 3 + 2] = base[v * 3 + 2] + noise(v, 3);
    }
    return MeshData(positions: noisy, indices: Uint32List.fromList(idx));
  }

  ScanPlaneInfo plane(
    String type,
    List<double> c,
    List<double> n, {
    required List<double> poly,
  }) =>
      ScanPlaneInfo(
        type: type,
        cx: c[0],
        cy: c[1],
        cz: c[2],
        nx: n[0],
        ny: n[1],
        nz: n[2],
        extentX: 2,
        extentZ: 2,
        polygonVertices: poly.length ~/ 3,
        polygon: poly,
      );

  const List<double> floorPoly = [-1, 0, -1, 1, 0, -1, 1, 0, 1, -1, 0, 1];
  const List<double> ceilPoly = [-1, 2, -1, 1, 2, -1, 1, 2, 1, -1, 2, 1];
  const List<double> wallXmPoly = [-1, 0, -1, -1, 0, 1, -1, 2, 1, -1, 2, -1];
  const List<double> wallXpPoly = [1, 0, -1, 1, 0, 1, 1, 2, 1, 1, 2, -1];
  const List<double> wallZmPoly = [-1, 0, -1, 1, 0, -1, 1, 2, -1, -1, 2, -1];
  const List<double> wallZpPoly = [-1, 0, 1, 1, 0, 1, 1, 2, 1, -1, 2, 1];

  /// Plane estimates for straightening: floor/ceiling tilted 2°, wall x=+1
  /// recorded 2° out of vertical, wall z=+1 recorded 2° off square.
  List<ScanPlaneInfo> regularizePlanes() {
    final s2 = math.sin(2 * deg), c2 = math.cos(2 * deg);
    return [
      plane('HORIZONTAL_UPWARD', [0, 0, 0], [s2, c2, 0], poly: floorPoly),
      plane('HORIZONTAL_DOWNWARD', [0, 2, 0], [s2, -c2, 0], poly: ceilPoly),
      plane('VERTICAL', [-1, 1, 0], [1, 0, 0], poly: wallXmPoly),
      plane('VERTICAL', [1, 1, 0], [-c2, s2, 0], poly: wallXpPoly),
      plane('VERTICAL', [0, 1, -1], [0, 0, 1], poly: wallZmPoly),
      plane('VERTICAL', [0, 1, 1], [s2, 0, -c2], poly: wallZpPoly),
    ];
  }

  /// Plane estimates for measuring: floor/ceiling tilted 2°, wall z=+1 recorded
  /// 2° off square, all wall normals otherwise exactly horizontal (so spans
  /// are not corrupted by out-of-vertical lean picking up centre height).
  List<ScanPlaneInfo> measurePlanes() {
    final s2 = math.sin(2 * deg), c2 = math.cos(2 * deg);
    return [
      plane('HORIZONTAL_UPWARD', [0, 0, 0], [s2, c2, 0], poly: floorPoly),
      plane('HORIZONTAL_DOWNWARD', [0, 2, 0], [s2, -c2, 0], poly: ceilPoly),
      plane('VERTICAL', [-1, 1, 0], [1, 0, 0], poly: wallXmPoly),
      plane('VERTICAL', [1, 1, 0], [-1, 0, 0], poly: wallXpPoly),
      plane('VERTICAL', [0, 1, -1], [0, 0, 1], poly: wallZmPoly),
      plane('VERTICAL', [0, 1, 1], [s2, 0, -c2], poly: wallZpPoly),
    ];
  }

  /// UV sphere with no planes anywhere near anything.
  MeshData sphereMesh() {
    final pos = <double>[];
    final idx = <int>[];
    const stacks = 12, slices = 16;
    for (var s = 0; s <= stacks; s++) {
      final phi = math.pi * s / stacks;
      for (var i = 0; i <= slices; i++) {
        final th = 2 * math.pi * i / slices;
        pos
          ..add(math.sin(phi) * math.cos(th))
          ..add(math.cos(phi))
          ..add(math.sin(phi) * math.sin(th));
      }
    }
    for (var s = 0; s < stacks; s++) {
      for (var i = 0; i < slices; i++) {
        final a = s * (slices + 1) + i, b = a + slices + 1;
        idx..add(a)..add(b)..add(a + 1)..add(b)..add(b + 1)..add(a + 1);
      }
    }
    return MeshData(positions: Float32List.fromList(pos), indices: Uint32List.fromList(idx));
  }

  /// RMS residual over the vertices within [band] of [f] (the snap band —
  /// exactly the vertices straightening claims to have flattened).
  double bandRms(MeshData m, PlaneFit f, double band) {
    final pts = <(double, double, double)>[];
    for (var v = 0; v < m.vertexCount; v++) {
      final x = m.positions[v * 3], y = m.positions[v * 3 + 1], z = m.positions[v * 3 + 2];
      if (residualOf(f, x, y, z).abs() <= band) pts.add((x, y, z));
    }
    return rmsResidual(f, pts);
  }

  double normalAngleDeg(PlaneFit a, PlaneFit b) {
    final dot = (a.nx * b.nx + a.ny * b.ny + a.nz * b.nz).clamp(-1.0, 1.0);
    return math.acos(dot) / deg;
  }

  test('PlaneFit: unit normal, signed residual, rms; degenerate is safe', () {
    final p = plane('VERTICAL', [1, 2, 3], [0, 0, 2], poly: [1, 2, 3, 4, 5, 6, 7, 8, 9]);
    final f = fitPlaneToPolygon(p);
    expect(f.isValid, isTrue);
    expect(f.nx, 0);
    expect(f.nz, 1, reason: 'normal is unit-normalized');
    expect(f.px, 1);
    expect(f.py, 2);
    expect(f.pz, 3);
    expect(f.inliers, 3);
    expect(residualOf(f, 1, 2, 5), closeTo(2, 1e-12), reason: 'positive on the normal side');
    expect(residualOf(f, 1, 2, 0), closeTo(-3, 1e-12));
    expect(residualOf(f, 4, 0, 0), closeTo(-3, 1e-12));
    final rms = rmsResidual(f, [(0, 0, 4), (0, 0, 1), (0, 0, 3)]);
    expect(rms, closeTo(math.sqrt(5 / 3), 1e-12));
    expect(rmsResidual(f, const []), 0.0);

    final bad = fitPlaneToPolygon(
      plane('VERTICAL', [0, 1, 0], [0, 0, 0], poly: [0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0]),
    );
    expect(bad.isValid, isFalse, reason: 'zero-length normal is degenerate');
    expect(residualOf(bad, 1, 2, 3), 0.0, reason: 'finite, never NaN');
    expect(rmsResidual(bad, [(1, 1, 1)]), 0.0);
    expect(bad.rms.isNaN, isFalse);
  });

  test('wavy box straightens: flat walls, exactly vertical, exactly square', () {
    final mesh = wavyBox();
    final planes = regularizePlanes();
    final r = regularizeRoom(mesh, planes, RegularizeOptions());

    // ── walls exactly vertical ──
    for (var i = 2; i <= 5; i++) {
      final f = fitPlaneToPolygon(r.adjustedPlanes[i]);
      expect(f.ny.abs(), lessThan(1e-12), reason: 'wall $i must be exactly vertical');
    }
    // ── adjacent pairs exactly 90°, opposite pairs exactly 180° ──
    // (wall order: W0 x=−1, W1 x=+1, W2 z=−1, W3 z=+1 → planes 2..5)
    final fits = [for (final p in r.adjustedPlanes) fitPlaneToPolygon(p)];
    const adjacent = [(2, 4), (2, 5), (3, 4), (3, 5)];
    for (final (i, j) in adjacent) {
      final err = (normalAngleDeg(fits[i], fits[j]) - 90).abs();
      expect(err, lessThan(1e-6), reason: 'walls $i/$j must be exactly square');
    }
    const opposite = [(2, 3), (4, 5)];
    for (final (i, j) in opposite) {
      final err = (normalAngleDeg(fits[i], fits[j]) - 180).abs();
      expect(err, lessThan(1e-6), reason: 'walls $i/$j must be exactly opposite');
    }
    // ── re-fit offsets land on the true wall planes (median, not mean) ──
    for (var i = 2; i <= 5; i++) {
      expect(fits[i].offset, closeTo(-1, 0.01), reason: 'wall $i offset');
    }

    // ── walls become flat: snap-band RMS before ≈ 6 mm, after < 1 mm ──
    for (var i = 2; i <= 5; i++) {
      final before = bandRms(mesh, fitPlaneToPolygon(planes[i]), snap);
      final after = bandRms(r.mesh, fits[i], snap);
      expect(before, inInclusiveRange(0.002, 0.03),
          reason: 'sanity: the noisy input is wavy enough to measure',
      );
      expect(after, lessThan(0.001), reason: 'wall $i must be flat after straightening');
    }
    // ── globally: any vertex within snapDistance of the straightened room
    //    sits exactly on some plane ──
    var worst = 0.0;
    var nearCount = 0;
    for (var v = 0; v < r.mesh.vertexCount; v++) {
      final x = r.mesh.positions[v * 3], y = r.mesh.positions[v * 3 + 1], z = r.mesh.positions[v * 3 + 2];
      var minA = double.infinity;
      for (final f in fits) {
        final a = residualOf(f, x, y, z).abs();
        if (a < minA) minA = a;
      }
      if (minA <= snap) {
        nearCount++;
        if (minA > worst) worst = minA;
      }
    }
    expect(nearCount, greaterThan(250));
    expect(worst, lessThan(0.001), reason: 'snapped vertices must sit on a plane');

    // ── corner vertices stay within tolerance: any vertex that started within
    //    snapDistance of two walls ends on both (exact for the square walls;
    //    ≤ snapDistance·sin(2°) ≈ 1.05 mm where the tilted floor's second snap
    //    is involved — hence the 2 mm bound) ──
    final wallFits = [for (var i = 2; i <= 5; i++) fits[i]];
    var cornerVerts = 0;
    var worstCorner = 0.0;
    for (var v = 0; v < mesh.vertexCount; v++) {
      final x = mesh.positions[v * 3], y = mesh.positions[v * 3 + 1], z = mesh.positions[v * 3 + 2];
      final near = <PlaneFit>[
        for (final f in wallFits)
          if (residualOf(f, x, y, z).abs() <= snap) f,
      ];
      if (near.length < 2) continue;
      cornerVerts++;
      final nx = r.mesh.positions[v * 3], ny = r.mesh.positions[v * 3 + 1], nz = r.mesh.positions[v * 3 + 2];
      for (final f in near) {
        final a = residualOf(f, nx, ny, nz).abs();
        if (a > worstCorner) worstCorner = a;
      }
    }
    expect(cornerVerts, greaterThan(0));
    expect(worstCorner, lessThan(0.002), reason: 'corner vertices stay on both walls');

    // ── floor/ceiling planes pass through untouched (height unchanged) ──
    expect(
      identical(r.adjustedPlanes[0], planes[0]),
      isTrue,
      reason: 'the floor plane is never modified',
    );
    expect(
      identical(r.adjustedPlanes[1], planes[1]),
      isTrue,
      reason: 'the ceiling plane is never modified',
    );
    var floorSum = 0.0;
    var floorN = 0;
    for (var v = 0; v < mesh.vertexCount; v++) {
      if (mesh.positions[v * 3].abs() < 0.9 &&
          mesh.positions[v * 3 + 2].abs() < 0.9 &&
          mesh.positions[v * 3 + 1].abs() < 0.03) {
        floorSum += r.mesh.positions[v * 3 + 1] - mesh.positions[v * 3 + 1];
        floorN++;
      }
    }
    expect(floorN, greaterThan(0));
    expect(
      (floorSum / floorN).abs(),
      lessThan(0.01),
      reason: 'floor vertex heights stay centred on the recorded height',
    );
    // ── counts and verbs ──
    expect(r.verbs.length, mesh.vertexCount);
    var snapCount = 0;
    for (final verb in r.verbs) {
      if (verb == RegularizeVerb.snap) snapCount++;
    }
    expect(snapCount, r.movedVertices);
    expect(r.movedVertices, greaterThan(200));
    expect(r.movedVertices, lessThan(mesh.vertexCount));
    expect(r.maxDisplacementMeters, greaterThan(0.005));
    expect(r.maxDisplacementMeters, lessThanOrEqualTo(3 * snap + 1e-9));
    for (var v = 0; v < r.verbs.length; v++) {
      if (r.verbs[v] == RegularizeVerb.keep) {
        expect(r.mesh.positions[v * 3], mesh.positions[v * 3]);
        expect(r.mesh.positions[v * 3 + 1], mesh.positions[v * 3 + 1]);
        expect(r.mesh.positions[v * 3 + 2], mesh.positions[v * 3 + 2]);
      }
    }
  });

  test('regularize is NON-DESTRUCTIVE and deterministic', () {
    final mesh = wavyBox();
    final planes = regularizePlanes();
    final before = Float32List.fromList(mesh.positions);
    final indicesBefore = Uint32List.fromList(mesh.indices);

    final a = regularizeRoom(mesh, planes, RegularizeOptions());
    final b = regularizeRoom(mesh, planes, RegularizeOptions());

    for (var i = 0; i < before.length; i++) {
      expect(mesh.positions[i], before[i], reason: 'position $i was mutated');
    }
    for (var i = 0; i < indicesBefore.length; i++) {
      expect(mesh.indices[i], indicesBefore[i], reason: 'index $i was mutated');
    }
    expect(a.mesh.vertexCount, b.mesh.vertexCount);
    expect(a.movedVertices, b.movedVertices);
    expect(a.maxDisplacementMeters, b.maxDisplacementMeters);
    for (var i = 0; i < a.mesh.positions.length; i++) {
      expect(a.mesh.positions[i], b.mesh.positions[i], reason: 'run differs at $i');
    }
    for (var v = 0; v < a.verbs.length; v++) {
      expect(a.verbs[v], b.verbs[v]);
    }
    for (var i = 0; i < a.adjustedPlanes.length; i++) {
      expect(a.adjustedPlanes[i].cx, b.adjustedPlanes[i].cx);
      expect(a.adjustedPlanes[i].cy, b.adjustedPlanes[i].cy);
      expect(a.adjustedPlanes[i].cz, b.adjustedPlanes[i].cz);
      expect(a.adjustedPlanes[i].nx, b.adjustedPlanes[i].nx);
      expect(a.adjustedPlanes[i].ny, b.adjustedPlanes[i].ny);
      expect(a.adjustedPlanes[i].nz, b.adjustedPlanes[i].nz);
    }
  });

  test('measureRoom reports the tilt, squareness and spans of the noisy input', () {
    final mesh = wavyBox();
    final m = measureRoom(mesh, measurePlanes(), gravityAligned: true);

    expect(m.floorTiltDeg!, closeTo(2, 0.2), reason: 'floor recorded 2° tilted');
    expect(m.ceilingTiltDeg!, closeTo(2, 0.2), reason: 'ceiling recorded 2° tilted');

    expect(m.rightAngleErrorsDeg, isNotEmpty);
    var maxErr = 0.0, minErr = double.infinity;
    for (final e in m.rightAngleErrorsDeg) {
      if (e > maxErr) maxErr = e;
      if (e < minErr) minErr = e;
    }
    expect(maxErr, closeTo(2, 0.3), reason: 'one wall is 2° off square');
    expect(minErr, lessThan(0.5), reason: 'the other pairs are square');

    expect(m.wallToWall.length, 2, reason: 'two opposing wall pairs');
    for (final s in m.wallToWall) {
      expect(s.meters, closeTo(2.0, 0.01), reason: 'true box size is 2 m');
      expect(s.fitUncertaintyMeters, inInclusiveRange(0.001, 0.05));
      expect(s.planeA < s.planeB, isTrue);
    }

    expect(m.planes.length, 6);
    for (final pm in m.planes) {
      expect(pm.inliers, greaterThan(50));
      expect(pm.rmsResidualMeters, greaterThan(0));
      expect(pm.maxResidualMeters, greaterThan(0));
      expect(pm.maxResidualMeters, lessThanOrEqualTo(2 * snap));
      expect(pm.rmsResidualMeters.isNaN, isFalse);
    }
  });

  test('measureRoom without gravity alignment reports null tilts', () {
    final m = measureRoom(wavyBox(), measurePlanes(), gravityAligned: false);
    expect(m.floorTiltDeg, isNull);
    expect(m.ceilingTiltDeg, isNull);
    expect(m.rightAngleErrorsDeg, isNotEmpty, reason: 'squareness needs no gravity');
    expect(m.wallToWall.length, 2);
  });

  test('sphere with no planes is untouched (identity result)', () {
    final mesh = sphereMesh();
    final before = Float32List.fromList(mesh.positions);
    final r = regularizeRoom(mesh, const [], RegularizeOptions());
    expect(r.movedVertices, 0);
    expect(r.maxDisplacementMeters, 0);
    expect(r.adjustedPlanes, isEmpty);
    expect(r.verbs.length, mesh.vertexCount);
    expect(r.verbs.every((v) => v == RegularizeVerb.keep), isTrue);
    for (var i = 0; i < before.length; i++) {
      expect(mesh.positions[i], before[i]);
      expect(r.mesh.positions[i], before[i]);
    }
  });

  test('empty planes → unchanged mesh, identity result', () {
    final mesh = wavyBox();
    final before = Float32List.fromList(mesh.positions);
    final r = regularizeRoom(mesh, const [], RegularizeOptions());
    expect(r.movedVertices, 0);
    expect(r.adjustedPlanes, isEmpty);
    for (var i = 0; i < before.length; i++) {
      expect(r.mesh.positions[i], before[i]);
    }
    final m = measureRoom(mesh, const [], gravityAligned: true);
    expect(m.planes, isEmpty);
    expect(m.floorTiltDeg, isNull);
    expect(m.ceilingTiltDeg, isNull);
    expect(m.rightAngleErrorsDeg, isEmpty);
    expect(m.wallToWall, isEmpty);
  });

  test('zero-length plane normal is skipped without NaN', () {
    final mesh = wavyBox();
    final planes = [
      plane('HORIZONTAL_UPWARD', [0, 0, 0], [0, 1, 0], poly: floorPoly),
      plane('VERTICAL', [0, 1, 0], [0, 0, 0], poly: [0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0]),
    ];
    final r = regularizeRoom(mesh, planes, RegularizeOptions());
    for (final p in r.mesh.positions) {
      expect(p.isNaN, isFalse);
    }
    expect(
      identical(r.adjustedPlanes[1], planes[1]),
      isTrue,
      reason: 'degenerate plane passes through untouched',
    );
    expect(r.adjustedPlanes[1].nx, 0);
    expect(r.adjustedPlanes[1].ny, 0);
    expect(r.adjustedPlanes[1].nz, 0);
    expect(r.movedVertices, greaterThan(0), reason: 'the valid floor still snaps');

    final m = measureRoom(mesh, planes, gravityAligned: true);
    expect(m.planes.length, 1, reason: 'degenerate plane is skipped in measurements');
    expect(m.floorTiltDeg!, closeTo(0, 1e-9));
    expect(m.ceilingTiltDeg, isNull);
    expect(m.rightAngleErrorsDeg, isEmpty);
    expect(m.wallToWall, isEmpty);
    for (final pm in m.planes) {
      expect(pm.rmsResidualMeters.isNaN, isFalse);
      expect(pm.maxResidualMeters.isNaN, isFalse);
    }
  });

  test('enforcement flags are respected (conservative when disabled)', () {
    final mesh = wavyBox();

    // No enforcement at all: the imperfect recorded planes pass through.
    final planes = regularizePlanes();
    final r = regularizeRoom(
      mesh,
      planes,
      RegularizeOptions()
        ..enforceVertical = false
        ..enforceRightAngles = false,
    );
    expect(
      identical(r.adjustedPlanes[3], planes[3]),
      isTrue,
      reason: 'an untouched plane keeps its input instance',
    );
    expect(identical(r.adjustedPlanes[5], planes[5]), isTrue);
    final lean = fitPlaneToPolygon(r.adjustedPlanes[3]); // wall x=+1, 2° out of vertical
    expect(lean.ny, closeTo(math.sin(2 * deg), 1e-9));
    final offSquare = fitPlaneToPolygon(r.adjustedPlanes[5]); // wall z=+1, 2° off square
    expect(math.atan2(offSquare.nx, offSquare.nz) / deg, closeTo(178, 1e-6));

    // gravityAligned = false: no verticalization, but squareness still applies.
    final planes2 = regularizePlanes();
    final r2 = regularizeRoom(
      mesh,
      planes2,
      RegularizeOptions()..gravityAligned = false,
    );
    final kept = fitPlaneToPolygon(r2.adjustedPlanes[3]);
    expect(
      kept.ny,
      closeTo(math.sin(2 * deg), 1e-9),
      reason: 'without gravity there is no vertical to enforce',
    );
    final squared = fitPlaneToPolygon(r2.adjustedPlanes[5]);
    var heading = math.atan2(squared.nx, squared.nz) / deg;
    if (heading < 0) heading += 360; // atan2 wraps at ±180°
    expect(
      heading,
      closeTo(180, 1e-6),
      reason: 'right angles are relative and still enforced',
    );

    // snapDistance = 0: nothing is eligible, nothing moves.
    final planes3 = regularizePlanes();
    final r3 = regularizeRoom(
      mesh,
      planes3,
      RegularizeOptions()..snapDistance = 0,
    );
    expect(r3.movedVertices, 0);
    expect(
      identical(r3.adjustedPlanes[3], planes3[3]),
      isTrue,
      reason: 'nothing was adjusted',
    );
    expect(r3.maxDisplacementMeters, 0);
  });
}
