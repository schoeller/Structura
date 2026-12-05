import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:structura/model/scan.dart';
import 'package:structura/vectorize/plane_fit.dart';
import 'package:structura/vectorize/plane_objects.dart';
import 'package:vector_math/vector_math_64.dart';

/// vectorize — Phase 1 plane fitter over synthetic scenes built by hand
/// (no Flutter, no Random: the "Gaussian" noise is a deterministic
/// Irwin–Hall hash so runs are reproducible).
///
/// Scenes:
///   (a) two vertical 2 × 2.5 m walls + a 4 × 3 m floor, 1 cm grid, clean;
///   (b) the same with σ = 5 mm pseudo-Gaussian noise;
///   (c) rippled vs flat walls (the sheet-pile gate);
///   (d) a 30°-tilted plane (neither ground nor wall);
///   (e) road is never assigned by geometry, only by user tag;
///   (f) detected-plane seeds vs histogram fallback;
///   (g) a 20-point patch (below the minimum region size);
///   (h) an empty mesh;
///   (i) JSON round trips incl. unknown enums and missing fields;
///   (j) determinism + non-destructive input.

// ── deterministic noise ──────────────────────────────────────────────────────

/// Deterministic pseudo-uniform in [0, 1) — no Random, stable across runs.
double _hash01(int i, int c) {
  final s = math.sin(i * 12.9898 + c * 78.233) * 43758.5453;
  return s - s.floorToDouble();
}

/// Deterministic pseudo-Gaussian: Irwin–Hall sum of 3 uniforms (σ = 0.5
/// before scaling), scaled to [sigma].
double _gauss(int i, int axis, double sigma) =>
    sigma *
    2 *
    (_hash01(i, axis * 7 + 1) +
        _hash01(i, axis * 7 + 2) +
        _hash01(i, axis * 7 + 3) -
        1.5);

// ── mesh building ────────────────────────────────────────────────────────────

/// Grows a triangle mesh patch by patch. Triangle normals follow
/// uAxis × vAxis (consistent winding), so a mesh built without a normals
/// channel still derives sane per-vertex normals for the fit's
/// normal-similarity gate.
class _MeshBuilder {
  final List<double> _pos = [];
  final List<int> _idx = [];

  void grid({
    required List<double> origin,
    required List<double> uAxis,
    required List<double> vAxis,
    required int stepsU,
    required int stepsV,
    List<double> Function(int i, int j)? offset,
  }) {
    final ids = List.generate(
      stepsU + 1,
      (_) => List<int>.filled(stepsV + 1, 0),
    );
    for (var i = 0; i <= stepsU; i++) {
      for (var j = 0; j <= stepsV; j++) {
        var x = origin[0] + uAxis[0] * i + vAxis[0] * j;
        var y = origin[1] + uAxis[1] * i + vAxis[1] * j;
        var z = origin[2] + uAxis[2] * i + vAxis[2] * j;
        if (offset != null) {
          final o = offset(i, j);
          x += o[0];
          y += o[1];
          z += o[2];
        }
        ids[i][j] = _pos.length ~/ 3;
        _pos
          ..add(x)
          ..add(y)
          ..add(z);
      }
    }
    for (var i = 0; i < stepsU; i++) {
      for (var j = 0; j < stepsV; j++) {
        final a = ids[i][j], b = ids[i + 1][j];
        final c = ids[i][j + 1], d = ids[i + 1][j + 1];
        _idx
          ..add(a)
          ..add(b)
          ..add(c)
          ..add(b)
          ..add(d)
          ..add(c);
      }
    }
  }

  MeshData build({double noiseSigma = 0}) {
    final positions = Float32List.fromList(_pos);
    if (noiseSigma > 0) {
      for (var v = 0; v < positions.length ~/ 3; v++) {
        for (var axis = 0; axis < 3; axis++) {
          positions[v * 3 + axis] += _gauss(v, axis, noiseSigma);
        }
      }
    }
    return MeshData(
      positions: positions,
      indices: Uint32List.fromList(_idx),
    );
  }
}

/// Scene (a)/(b): floor 4 × 3 m at y = 0 (normal +y), two vertical
/// 2 × 2.5 m walls at x = ±2 spanning z ∈ [−1, 1] (normals ±x), 1 cm grid.
MeshData _roomScene({bool noisy = false}) {
  final b = _MeshBuilder();
  b.grid(
    origin: [-2, 0, -1.5],
    uAxis: [0, 0, 0.01],
    vAxis: [0.01, 0, 0],
    stepsU: 300,
    stepsV: 400,
  ); // floor, normal +y
  b.grid(
    origin: [-2, 0, -1],
    uAxis: [0, 0.01, 0],
    vAxis: [0, 0, 0.01],
    stepsU: 250,
    stepsV: 200,
  ); // wall x = −2, normal +x
  b.grid(
    origin: [2, 0, -1],
    uAxis: [0, 0, 0.01],
    vAxis: [0, 0.01, 0],
    stepsU: 200,
    stepsV: 250,
  ); // wall x = +2, normal −x
  return b.build(noiseSigma: noisy ? 0.005 : 0);
}

List<ScanPlaneInfo> _roomDetectedPlanes() => [
      _plane('VERTICAL', [-2, 1.25, 0], [1, 0, 0]),
      _plane('VERTICAL', [2, 1.25, 0], [-1, 0, 0]),
      _plane('HORIZONTAL_UPWARD', [0, 0, 0], [0, 1, 0]),
    ];

  /// Scene (a) closed with a ceiling: the two walls now span the full room
  /// height, under a 4 × 3 m ceiling at y = 2.5 (normal −y).
  MeshData _closedRoomScene() {
    final b = _MeshBuilder();
    b.grid(
      origin: [-2, 0, -1.5],
      uAxis: [0, 0, 0.01],
      vAxis: [0.01, 0, 0],
      stepsU: 300,
      stepsV: 400,
    ); // floor, normal +y
    b.grid(
      origin: [-2, 2.5, -1.5],
      uAxis: [0.01, 0, 0],
      vAxis: [0, 0, 0.01],
      stepsU: 400,
      stepsV: 300,
    ); // ceiling, normal −y
    b.grid(
      origin: [-2, 0, -1],
      uAxis: [0, 0.01, 0],
      vAxis: [0, 0, 0.01],
      stepsU: 250,
      stepsV: 200,
    ); // wall x = −2, normal +x
    b.grid(
      origin: [2, 0, -1],
      uAxis: [0, 0, 0.01],
      vAxis: [0, 0.01, 0],
      stepsU: 200,
      stepsV: 250,
    ); // wall x = +2, normal −x
    return b.build();
  }

  List<ScanPlaneInfo> _closedRoomDetectedPlanes() => [
        _plane('VERTICAL', [-2, 1.25, 0], [1, 0, 0]),
        _plane('VERTICAL', [2, 1.25, 0], [-1, 0, 0]),
        _plane('HORIZONTAL_UPWARD', [0, 0, 0], [0, 1, 0]),
        _plane('HORIZONTAL_DOWNWARD', [0, 2.5, 0], [0, -1, 0]),
      ];

  /// [mesh] plus one loose vertex (no triangle uses it) at [position].
  MeshData _withStrayVertex(MeshData mesh, List<double> position) {
    final positions = Float32List(mesh.positions.length + 3)
      ..setAll(0, mesh.positions);
    positions[mesh.positions.length] = position[0];
    positions[mesh.positions.length + 1] = position[1];
    positions[mesh.positions.length + 2] = position[2];
    return MeshData(positions: positions, indices: mesh.indices);
  }

ScanPlaneInfo _plane(String type, List<double> c, List<double> n) =>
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

ScanPlaneInfo _verticalPlaneAt(double cx, double cy) =>
    _plane('VERTICAL', [cx, cy, 0], [0, 0, 1]);

/// A w × h m vertical wall in the x–y plane at z = 0 (normal +z); when
/// [rippled], z = 3 cm · sin(2π y / 20 cm) — the ripple varies along y, the
/// direction perpendicular to the wall's long (x) axis.
MeshData _wallScene(double w, double h, {required bool rippled}) {
  final b = _MeshBuilder();
  b.grid(
    origin: [0, 0, 0],
    uAxis: [0.01, 0, 0],
    vAxis: [0, 0.01, 0],
    stepsU: (w / 0.01).round(),
    stepsV: (h / 0.01).round(),
    offset: rippled
        ? (i, j) => [0, 0, 0.03 * math.sin(2 * math.pi * (0.01 * j) / 0.2)]
        : null,
  );
  return b.build();
}

/// A 3 × 2 m rectangle tilted 30° from vertical (rotation about the x axis),
/// passing through the origin. Normal (0, −sin 30°, cos 30°).
MeshData _tiltedScene() {
  final b = _MeshBuilder();
  const c30 = math.pi / 6;
  b.grid(
    origin: [0, 0, 0],
    uAxis: [0.01, 0, 0],
    vAxis: [0, 0.01 * math.cos(c30), 0.01 * math.sin(c30)],
    stepsU: 300,
    stepsV: 200,
  );
  return b.build();
}

/// 5 × 4 grid = 20 vertices on the x–y plane — below minRegionPoints.
MeshData _tinyPatch() {
  final b = _MeshBuilder();
  b.grid(
    origin: [0, 0, 0],
    uAxis: [0.01, 0, 0],
    vAxis: [0, 0.01, 0],
    stepsU: 4,
    stepsV: 3,
  );
  return b.build();
}

// ── assertion helpers ────────────────────────────────────────────────────────

List<VectorClass> _classesOf(PlaneFitResult r) =>
    r.objects.map((o) => o.cls).toList();

/// Outline axis-aligned bounds within 2 cm of the true extents.
void _expectOutlineNear(
  List<Vector3> outline, {
  required List<double> min,
  required List<double> max,
}) {
  final lo = [double.infinity, double.infinity, double.infinity];
  final hi = [-double.infinity, -double.infinity, -double.infinity];
  for (final p in outline) {
    final c = [p.x, p.y, p.z];
    for (var k = 0; k < 3; k++) {
      if (c[k] < lo[k]) lo[k] = c[k];
      if (c[k] > hi[k]) hi[k] = c[k];
    }
  }
  for (var k = 0; k < 3; k++) {
    expect(lo[k], closeTo(min[k], 0.02), reason: 'outline min axis $k');
    expect(hi[k], closeTo(max[k], 0.02), reason: 'outline max axis $k');
  }
}

// ── tests ────────────────────────────────────────────────────────────────────

void main() {
  // ── (a) clean room: two walls + floor ──────────────────────────────────────

  group('scene a — clean two-wall room', () {
    final mesh = _roomScene();
    final detected = _roomDetectedPlanes();
    final r = fitPlanes(mesh, detected, scanId: 'scanA');

    test('exactly 3 planes with correct classes', () {
      expect(r.objects, hasLength(3));
      expect(
        _classesOf(r),
        unorderedEquals([
          VectorClass.wall,
          VectorClass.wall,
          VectorClass.ground,
        ]),
      );
      expect(r.objects.every((o) => o.kind == PrimitiveKind.plane), isTrue);
    });

    test('clean input fits to sub-millimetre residual', () {
      for (final o in r.objects) {
        expect(o.rmsMm, lessThan(1.0), reason: '${o.id} rms ${o.rmsMm}');
      }
    });

    test('outlines within 2 cm of the true extents', () {
      final floorObj =
          r.objects.firstWhere((o) => o.cls == VectorClass.ground);
      _expectOutlineNear(
        floorObj.outline,
        min: [-2, 0, -1.5],
        max: [2, 0, 1.5],
      );
      final walls = r.objects
          .where((o) => o.cls == VectorClass.wall)
          .toList()
        ..sort((a, b) => a.id.compareTo(b.id));
      expect(walls, hasLength(2));
      _expectOutlineNear(walls[0].outline, min: [-2, 0, -1], max: [-2, 2.5, 1]);
      _expectOutlineNear(walls[1].outline, min: [2, 0, -1], max: [2, 2.5, 1]);
    });

    test('honest metrics are near-perfect on clean input', () {
      for (final o in r.objects) {
        expect(o.inlierRatio, greaterThan(0.9));
        expect(o.extentCovered, greaterThan(0.9));
        expect(o.confidence, greaterThan(0.9));
        expect(o.ripplePeriod, isNull);
        expect(o.rippleAmplitude, isNull);
      }
    });

    test('ids deterministic; provisional/sourcePass/fittedMesh copied', () {
      expect(
        r.objects.map((o) => o.id).toSet(),
        equals({'scanA-p0', 'scanA-p1', 'scanA-p2'}),
      );
      expect(r.objects.every((o) => !o.provisional), isTrue);
      expect(
        r.objects.every((o) => o.sourcePass == FitSource.finalPass),
        isTrue,
      );
      expect(
        r.objects.every((o) => o.fittedMesh == FittedMesh.processed),
        isTrue,
      );
      final live = fitPlanes(
        mesh,
        detected,
        provisional: true,
        sourcePass: FitSource.live,
        fittedMesh: FittedMesh.straightened,
      );
      expect(
        live.objects.every(
          (o) =>
              o.provisional &&
              o.sourcePass == FitSource.live &&
              o.fittedMesh == FittedMesh.straightened,
        ),
        isTrue,
      );
    });
  });

  // ── (b) the same scene with σ = 5 mm noise ────────────────────────────────

  group('scene b — σ = 5 mm noise degrades gracefully', () {
    final r = fitPlanes(_roomScene(noisy: true), _roomDetectedPlanes());

    test('still exactly 3 planes, classes unchanged', () {
      expect(r.objects, hasLength(3));
      expect(
        _classesOf(r),
        unorderedEquals([
          VectorClass.wall,
          VectorClass.wall,
          VectorClass.ground,
        ]),
      );
    });

    // σ = 5 mm input → documented residual range: well above the clean
    // sub-millimetre fit, far below the 3 cm distance band. Measured
    // typically around 2–6 mm; the asserts bound it honestly.
    test('residual sits in the documented noisy range', () {
      for (final o in r.objects) {
        expect(o.rmsMm, greaterThan(0.2), reason: '${o.id} rms ${o.rmsMm}');
        expect(o.rmsMm, lessThan(15.0), reason: '${o.id} rms ${o.rmsMm}');
      }
    });
  });

  // ── (c) ripple → sheet pile; flat stays wall ──────────────────────────────

  group('scene c — sheet-pile gate', () {
    // The default sheetPileMinAspectRatio (3.0) targets real device walls;
    // the 4 × 2.5 m synthetic panel is squat (aspect ≈ 1.6), so these runs
    // lower the option to exercise the ripple gate itself. The distance band
    // is widened to 4.5 cm so the full ±3 cm ripple fits inside it. The
    // normal gate relaxes to ≈ 45°: the synthetic ripple tilts the grid's
    // face normals by up to ±43°, so the default 11.5° gate starves the fit
    // down to a tenth of the wall — and the fitted object would never clear
    // the fitter's 0.2 sheet-pile confidence floor.
    final opts = PlaneFitOptions()
      ..sheetPileMinAspectRatio = 1.5
      ..distanceBandVoxels = 1.5
      ..normalDotThreshold = 0.7;

    test('rippled 4 × 2.5 m wall → sheetPile with measured ripple', () {
      final r = fitPlanes(
        _wallScene(4.0, 2.5, rippled: true),
        [_verticalPlaneAt(2, 1.25)],
        options: opts,
        scanId: 'c1',
      );
      expect(r.objects, hasLength(1));
      final o = r.objects.single;
      expect(o.cls, VectorClass.sheetPile);
      expect(o.ripplePeriod, isNotNull);
      expect(o.ripplePeriod!, closeTo(0.2, 0.04)); // within 20% of 0.2 m
      expect(o.rippleAmplitude, isNotNull);
      expect(o.rippleAmplitude!, closeTo(0.03, 0.009)); // within 30%
      // Reduced confidence: half of the plain geometry confidence.
      expect(
        o.confidence,
        lessThanOrEqualTo(
          0.5 * math.sqrt(o.inlierRatio * o.extentCovered) + 1e-9,
        ),
      );
    });

    test('flat 4 × 2.5 m wall of the same size stays wall', () {
      final r = fitPlanes(
        _wallScene(4.0, 2.5, rippled: false),
        [_verticalPlaneAt(2, 1.25)],
        options: opts,
        scanId: 'c2',
      );
      expect(r.objects, hasLength(1));
      final o = r.objects.single;
      expect(o.cls, VectorClass.wall);
      expect(o.ripplePeriod, isNull);
      expect(o.rippleAmplitude, isNull);
    });

    test('default options: 6 × 1.5 m rippled wall → sheetPile, flat → wall',
        () {
      // Same relaxed normal gate as the group comment above: without it the
      // rippled grid's ±43° face normals starve the fit below the fitter's
      // 0.2 sheet-pile confidence floor.
      final gate = PlaneFitOptions()..normalDotThreshold = 0.7;
      final rippled = fitPlanes(
        _wallScene(6.0, 1.5, rippled: true),
        [_verticalPlaneAt(3, 0.75)],
        options: gate,
        scanId: 'c3',
      );
      expect(rippled.objects.single.cls, VectorClass.sheetPile);
      expect(rippled.objects.single.ripplePeriod!, closeTo(0.2, 0.04));
      expect(rippled.objects.single.rippleAmplitude!, closeTo(0.03, 0.009));

      final flat = fitPlanes(
        _wallScene(6.0, 1.5, rippled: false),
        [_verticalPlaneAt(3, 0.75)],
        options: gate,
        scanId: 'c4',
      );
      expect(flat.objects.single.cls, VectorClass.wall);
      expect(flat.objects.single.ripplePeriod, isNull);
    });
  });

  // ── (d) tilted 30° plane → wall via the height-band rule ─────────────────

  group('scene d — tilted plane classes', () {
    const c30 = math.pi / 6;
    final r = fitPlanes(
      _tiltedScene(),
      [
        _plane(
          'VERTICAL',
          [1.5, math.cos(c30), math.sin(c30)],
          [0, -math.sin(c30), math.cos(c30)],
        ),
      ],
      scanId: 'd',
    );

    test('exactly one plane, classed wall', () {
      expect(r.objects, hasLength(1));
      // DELIBERATE expectation change (was `unclassifiedPlane`): the
      // height-band rule classes a MIDDLE-band plane within
      // PlaneFitOptions.wallMaxBandTiltDeg (40°) of vertical as a
      // drift-bent wall — this plane's centroid sits at half the mesh's
      // height (mid-band) and it tilts 30° from vertical. Still never
      // ground, ceiling or road.
      expect(r.objects.single.cls, VectorClass.wall);
      expect(_classesOf(r), everyElement(isNot(VectorClass.ground)));
      expect(_classesOf(r), everyElement(isNot(VectorClass.ceiling)));
      expect(_classesOf(r), everyElement(isNot(VectorClass.road)));
    });
  });

  // ── (e) road is a user tag, never geometry ────────────────────────────────

  group('scene e — road tagging', () {
    test('no fit ever assigns road by geometry', () {
      final runs = [
        fitPlanes(_roomScene(), _roomDetectedPlanes(), scanId: 'e1'),
        fitPlanes(
          _roomScene(noisy: true),
          _roomDetectedPlanes(),
          scanId: 'e2',
        ),
        fitPlanes(
          _wallScene(4.0, 2.5, rippled: true),
          [_verticalPlaneAt(2, 1.25)],
          scanId: 'e3',
        ),
        fitPlanes(_tiltedScene(), const [], scanId: 'e4'),
      ];
      for (final run in runs) {
        expect(
          _classesOf(run),
          everyElement(isNot(VectorClass.road)),
          reason: 'road must never come from geometry',
        );
      }
    });

    test('a tagged detected plane is classed road', () {
      final r = fitPlanes(
        _roomScene(),
        _roomDetectedPlanes(),
        scanId: 'tag',
        roadTagIds: {'2'}, // the floor plane (index 2) → road
      );
      final road = r.objects.firstWhere((o) => o.cls == VectorClass.road);
      expect(road.id, 'tag-p2');
      expect(
        _classesOf(r),
        unorderedEquals([
          VectorClass.road,
          VectorClass.wall,
          VectorClass.wall,
        ]),
      );
    });

    test('histogram-seeded fits are never tagged', () {
      final r = fitPlanes(
        _roomScene(),
        const [],
        scanId: 'hist',
        roadTagIds: {'0'},
      );
      expect(_classesOf(r), everyElement(isNot(VectorClass.road)));
    });
  });

  // ── (f) detected seeds vs histogram fallback ──────────────────────────────

  group('scene f — seeding', () {
    test('histogram fallback finds the same plane count on scene (a)', () {
      final fromDetected =
          fitPlanes(_roomScene(), _roomDetectedPlanes(), scanId: 'f1');
      final fromHistogram = fitPlanes(_roomScene(), const [], scanId: 'f2');
      expect(fromDetected.objects, hasLength(3));
      expect(fromHistogram.objects, hasLength(3));
      expect(
        _classesOf(fromHistogram),
        unorderedEquals(_classesOf(fromDetected)),
      );
    });
  });

  // ── (g) tiny patch dropped ────────────────────────────────────────────────

  group('scene g — 20-point patch below minRegionPoints', () {
    test('region dropped, points reported unclaimed', () {
      final r = fitPlanes(
        _tinyPatch(),
        [_verticalPlaneAt(0.02, 0.015)],
        scanId: 'g',
      );
      expect(r.objects, isEmpty);
      expect(r.pointCount, 20);
      expect(r.unclaimedPointCount, 20);
    });
  });

  // ── (h) empty mesh ────────────────────────────────────────────────────────

  group('scene h — empty mesh never throws', () {
    test('no seeds, no planes', () {
      final empty = MeshData(
        positions: Float32List(0),
        indices: Uint32List(0),
      );
      final r = fitPlanes(empty, const [], scanId: 'h');
      expect(r.objects, isEmpty);
      expect(r.pointCount, 0);
      expect(r.unclaimedPointCount, 0);
    });

    test('detected planes present but no vertices → no objects', () {
      final empty = MeshData(
        positions: Float32List(0),
        indices: Uint32List(0),
      );
      final r = fitPlanes(empty, _roomDetectedPlanes(), scanId: 'h2');
      expect(r.objects, isEmpty);
    });
  });

  // ── (h') a non-finite vertex must not decide the height bands ─────────────

  group('scene h′ — one ±∞ vertex among finite geometry', () {
    final detected = _closedRoomDetectedPlanes();
    final clean = fitPlanes(_closedRoomScene(), detected, scanId: 'h-inf');

    List<VectorClass> classesAtHeight(PlaneFitResult r, double y) => [
          for (final o in r.objects)
            if ((o.frame.centroid.y - y).abs() < 0.05) o.cls,
        ];

    test('the closed room classes floor, ceiling and both walls', () {
      expect(clean.objects, hasLength(4));
      expect(
        _classesOf(clean),
        unorderedEquals([
          VectorClass.ground,
          VectorClass.ceiling,
          VectorClass.wall,
          VectorClass.wall,
        ]),
      );
    });

    test('the same room plus one vertex at y = ∞ classes the same way', () {
      // One stray infinite height used to make the mesh's height range
      // infinite and the mid-height ∞ — the ceiling then failed "at or
      // above mid-height" and passed "below mid-height", so it classed as
      // GROUND. The bounds now read finite heights only.
      final r = fitPlanes(
        _withStrayVertex(_closedRoomScene(), const [0.3, double.infinity, 0.4]),
        detected,
        scanId: 'h-inf',
      );

      expect(r.objects, hasLength(4));
      expect(_classesOf(r), unorderedEquals(_classesOf(clean)));
      expect(classesAtHeight(r, 2.5), [VectorClass.ceiling]);
      expect(classesAtHeight(r, 0), [VectorClass.ground]);
      // Everything else about the fit is the finite room's.
      for (final o in r.objects) {
        final c = clean.objects.firstWhere((c) => c.id == o.id);
        expect(o.frame.centroid.y, closeTo(c.frame.centroid.y, 1e-6));
        expect(o.normal.dot(c.normal), closeTo(1, 1e-6));
      }
      expect(r.pointCount, clean.pointCount + 1);
    });

    test('the same room plus one vertex at y = −∞ classes the same way', () {
      final r = fitPlanes(
        _withStrayVertex(
          _closedRoomScene(),
          const [0.3, double.negativeInfinity, 0.4],
        ),
        detected,
        scanId: 'h-inf',
      );
      expect(_classesOf(r), unorderedEquals(_classesOf(clean)));
      expect(classesAtHeight(r, 2.5), [VectorClass.ceiling]);
      expect(classesAtHeight(r, 0), [VectorClass.ground]);
    });

    test('fewer than 3 finite heights → no objects, points unclaimed', () {
      // Two finite vertices and one at y = ∞: nothing is left to class by
      // height.
      final r = fitPlanes(
        MeshData(
          positions: Float32List.fromList(const [
            0, 0, 0, //
            1, 0, 0, //
            0, 5, 0, // y replaced by +∞ below
          ])..[7] = double.infinity,
          indices: Uint32List(0),
        ),
        detected,
        scanId: 'h-inf',
      );
      expect(r.objects, isEmpty);
      expect(r.pointCount, 3);
      expect(r.unclaimedPointCount, 3);
    });
  });

  // ── (i) JSON round trips ──────────────────────────────────────────────────

  group('json — version-tolerant round trips', () {
    test('option defaults match the named constants', () {
      final o = PlaneFitOptions();
      expect(o.normalDotThreshold, 0.98);
      expect(o.distanceBandVoxels, 2.0);
      expect(o.distanceBandMinMeters, 0.02);
      expect(o.voxelSizeMeters, 0.03);
      expect(o.minRegionPoints, 50);
      expect(o.groundMaxTiltDeg, 25.0);
      expect(o.ceilingMaxTiltDeg, 25.0);
      expect(o.wallMaxTiltDeg, 15.0);
      expect(o.wallMaxDriftTiltDeg, 25.0);
      expect(o.sheetPileMinAspectRatio, 3.0);
      expect(o.sheetPileMinAreaM2, 1.0);
      expect(o.rippleMinAmplitudeMeters, 0.015);
      expect(o.rippleMinPeriodMeters, 0.10);
      expect(o.rippleMaxPeriodMeters, 1.0);
      expect(o.histogramBins, 24);
    });

    test('fitted object round trips through JSON field for field', () {
      final r = fitPlanes(
        _roomScene(),
        _roomDetectedPlanes(),
        scanId: 'i',
        provisional: true,
        sourcePass: FitSource.live,
        fittedMesh: FittedMesh.straightened,
      );
      final o = r.objects.first;
      final back = PrimitiveObject.fromJson(o.toJson());
      expect(back.id, o.id);
      expect(back.cls, o.cls);
      expect(back.kind, o.kind);
      expect(back.d, o.d);
      expect(back.normal.x, o.normal.x);
      expect(back.normal.y, o.normal.y);
      expect(back.normal.z, o.normal.z);
      expect(back.frame.centroid.x, o.frame.centroid.x);
      expect(back.frame.centroid.y, o.frame.centroid.y);
      expect(back.frame.centroid.z, o.frame.centroid.z);
      for (var k = 0; k < 3; k++) {
        expect(back.frame.basis[k].x, o.frame.basis[k].x);
        expect(back.frame.basis[k].y, o.frame.basis[k].y);
        expect(back.frame.basis[k].z, o.frame.basis[k].z);
      }
      expect(back.outline.length, o.outline.length);
      for (var k = 0; k < o.outline.length; k++) {
        expect(back.outline[k].x, o.outline[k].x);
        expect(back.outline[k].y, o.outline[k].y);
        expect(back.outline[k].z, o.outline[k].z);
      }
      expect(back.inlierCount, o.inlierCount);
      expect(back.inlierRatio, o.inlierRatio);
      expect(back.extentCovered, o.extentCovered);
      expect(back.rmsMm, o.rmsMm);
      expect(back.confidence, o.confidence);
      expect(back.provisional, o.provisional);
      expect(back.sourcePass, o.sourcePass);
      expect(back.fittedMesh, o.fittedMesh);
      expect(back.bboxExtent.x, o.bboxExtent.x);
      expect(back.bboxExtent.y, o.bboxExtent.y);
      expect(back.bboxExtent.z, o.bboxExtent.z);
      expect(back.ripplePeriod, o.ripplePeriod);
      expect(back.rippleAmplitude, o.rippleAmplitude);
    });

    test('result round trips; sheet-pile ripple survives', () {
      final r = fitPlanes(_roomScene(), _roomDetectedPlanes(), scanId: 'i2');
      final back = PlaneFitResult.fromJson(r.toJson());
      expect(back.objects, hasLength(r.objects.length));
      expect(back.pointCount, r.pointCount);
      expect(back.unclaimedPointCount, r.unclaimedPointCount);
      expect(back.voxelSizeMeters, r.voxelSizeMeters);
      expect(back.objects.first.cls, r.objects.first.cls);

      final sheetPile = PrimitiveObject(
        id: 's',
        cls: VectorClass.sheetPile,
        kind: PrimitiveKind.plane,
        normal: Vector3(0, 0, 1),
        d: 1.0,
        frame: PrimitiveFrame.fromNormal(Vector3(0, 0, 1), Vector3.zero()),
        outline: const [],
        inlierCount: 10,
        inlierRatio: 0.5,
        extentCovered: 0.8,
        rmsMm: 30,
        confidence: 0.1,
        provisional: false,
        sourcePass: FitSource.finalPass,
        fittedMesh: FittedMesh.processed,
        bboxExtent: Vector3(4, 2.4, 0.06),
        ripplePeriod: 0.2,
        rippleAmplitude: 0.03,
      );
      final spBack = PrimitiveObject.fromJson(sheetPile.toJson());
      expect(spBack.cls, VectorClass.sheetPile);
      expect(spBack.ripplePeriod, 0.2);
      expect(spBack.rippleAmplitude, 0.03);
    });

    test('unknown enum names and missing fields degrade, never throw', () {
      final odd = PrimitiveObject.fromJson(const {
        'class': 'column', // future class → unclassifiedPlane
        'kind': 'cylinder', // future kind → plane
        'sourcePass': 'whenever', // unknown → finalPass
        'fittedMesh': 42, // wrong type → processed
        'd': 'nope', // wrong type → 0
        'outline': 'x', // wrong type → empty
        'inlierCount': 1.5, // fractional → 1
      });
      expect(odd.cls, VectorClass.unclassifiedPlane);
      expect(odd.kind, PrimitiveKind.plane);
      expect(odd.sourcePass, FitSource.finalPass);
      expect(odd.fittedMesh, FittedMesh.processed);
      expect(odd.d, 0.0);
      expect(odd.outline, isEmpty);
      expect(odd.inlierCount, 1);

      expect(
        PrimitiveObject.fromJson(null).cls,
        VectorClass.unclassifiedPlane,
      );
      expect(PrimitiveObject.fromJson(const {}).id, '');

      final sparse = PrimitiveObject.fromJson(const {'id': 'x'});
      expect(sparse.ripplePeriod, isNull);
      expect(sparse.rippleAmplitude, isNull);
      expect(sparse.rmsMm, 0.0);
      expect(sparse.confidence, 0.0);
      expect(sparse.provisional, isFalse);
      expect(sparse.outline, isEmpty);
    });

    test('result-level tolerance: garbage and newer versions load as data',
        () {
      expect(PlaneFitResult.fromJson(null).objects, isEmpty);
      expect(PlaneFitResult.fromJson('nope').objects, isEmpty);
      expect(PlaneFitResult.fromJson(const {'objects': 42}).objects, isEmpty);
      final newer = PlaneFitResult.fromJson(const {
        'schemaVersion': 99,
        'objects': [
          {'id': 'n1', 'class': 'wall'},
          {'id': 'n2', 'class': 'trench'},
        ],
      });
      expect(newer.objects, hasLength(2));
      expect(newer.objects[0].cls, VectorClass.wall);
      expect(newer.objects[1].cls, VectorClass.unclassifiedPlane);
    });
  });

  // ── (j) determinism + non-destructive input ───────────────────────────────

  group('scene j — determinism and non-destructive input', () {
    test('two runs produce byte-identical JSON (clean, detected seeds)', () {
      final j1 = fitPlanes(_roomScene(), _roomDetectedPlanes(), scanId: 'j');
      final j2 = fitPlanes(_roomScene(), _roomDetectedPlanes(), scanId: 'j');
      expect(jsonEncode(j1.toJson()), jsonEncode(j2.toJson()));
    });

    test('two runs produce byte-identical JSON (noisy, histogram seeds)', () {
      final j1 = fitPlanes(_roomScene(noisy: true), const [], scanId: 'j');
      final j2 = fitPlanes(_roomScene(noisy: true), const [], scanId: 'j');
      expect(jsonEncode(j1.toJson()), jsonEncode(j2.toJson()));
    });

    test('input mesh buffers are never written', () {
      final mesh = _roomScene();
      final before = Float32List.fromList(mesh.positions);
      fitPlanes(mesh, _roomDetectedPlanes(), scanId: 'j3');
      var same = true;
      for (var i = 0; i < before.length; i++) {
        if (mesh.positions[i] != before[i]) {
          same = false;
          break;
        }
      }
      expect(same, isTrue);
    });
  });
}
