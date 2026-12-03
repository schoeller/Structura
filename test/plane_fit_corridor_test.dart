import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:structura/model/scan.dart';
import 'package:structura/vectorize/plane_fit.dart';
import 'package:structura/vectorize/plane_objects.dart';
import 'package:vector_math/vector_math_64.dart';

/// The corridor regression (real scan report): a 20 × 3 × 2.5 m corridor
/// with white walls and ceiling where ARCore detected NO planes. With
/// floor-only seeds the old fitter never searched the walls or ceiling
/// (16,000 of 40,000 points unclaimed); with no seeds the histogram
/// fallback found NOTHING on a positions-only mesh; and a spurious
/// low-support "sheet pile" (63 points, confidence 0.01) survived.
///
/// The fitter now: re-searches unclaimed points with the histogram seed
/// finder after the first fit (residual seeding), estimates point normals
/// for positions-only meshes, merges coplanar neighbours, and drops noise
/// objects. Scenes:
///
///   (a) the synthetic corridor, indexed, floor-only seed → ground + 2
///       walls + ceiling, < 10% unclaimed;
///   (b) the same corridor as a POINT-ONLY mesh, no seeds → floor + both
///       walls through the estimated normals;
///   (c) six coplanar floor seeds merge into ONE ground;
///   (d) a 63-point, ~0.03-confidence sheet is not returned; a flat wall is
///       never a sheet pile;
///   (e) the index-full path is byte-identical to the pre-corridor-fix
///       fitter (golden JSON captured before the change).
///
/// No Flutter, no Random: the noise is a deterministic Irwin–Hall-style
/// hash, so runs are reproducible.

// ── deterministic noise ──────────────────────────────────────────────────────

double _hash01(int i, int c) {
  final s = math.sin(i * 12.9898 + c * 78.233) * 43758.5453;
  return s - s.floorToDouble();
}

/// Uniform in [−amplitude, +amplitude], deterministic per vertex/axis.
double _noise(int i, int axis, double amplitude) =>
    amplitude * (2 * _hash01(i, axis * 11 + 3) - 1);

// ── mesh building ────────────────────────────────────────────────────────────

/// Grows a triangle mesh patch by patch (consistent winding, so an index-full
/// mesh derives sane per-vertex normals for the fit's normal gate).
class _MeshBuilder {
  final List<double> _pos = [];
  final List<int> _idx = [];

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
        final k = _pos.length ~/ 3;
        ids[i][j] = k;
        _pos
          ..add(origin[0] + uAxis[0] * i + vAxis[0] * j)
          ..add(origin[1] + uAxis[1] * i + vAxis[1] * j)
          ..add(origin[2] + uAxis[2] * i + vAxis[2] * j);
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

  MeshData build({
    double noiseAmplitude = 0,
    bool withIndices = true,
  }) {
    final positions = Float32List.fromList(_pos);
    if (noiseAmplitude > 0) {
      for (var v = 0; v < positions.length ~/ 3; v++) {
        for (var axis = 0; axis < 3; axis++) {
          positions[v * 3 + axis] += _noise(v, axis, noiseAmplitude);
        }
      }
    }
    return MeshData(
      positions: positions,
      indices: withIndices ? Uint32List.fromList(_idx) : Uint32List(0),
    );
  }
}

/// The report's corridor: 20 m long (x 0..20), 3 m wide (z 0..3), 2.5 m
/// high (y 0..2.5). Everything on a 5 cm grid with ±1 cm noise; the walls
/// and ceiling keep only 25% of their points (their x 0..5 m end — the
/// partial view the real scan had). ≈ 40,900 vertices.
MeshData _corridor({bool pointOnly = false}) {
  const step = 0.05;
  final b = _MeshBuilder();
  b.grid(
    origin: [0, 0, 0],
    uAxis: [step, 0, 0],
    vAxis: [0, 0, step],
    stepsU: 400,
    stepsV: 60,
  ); // floor, full density
  b.grid(
    origin: [0, 0, 0],
    uAxis: [step, 0, 0],
    vAxis: [0, step, 0],
    stepsU: 100,
    stepsV: 50,
  ); // wall z = 0, x 0..5 m only (25%)
  b.grid(
    origin: [0, 0, 3],
    uAxis: [step, 0, 0],
    vAxis: [0, step, 0],
    stepsU: 100,
    stepsV: 50,
  ); // wall z = 3, x 0..5 m only (25%)
  b.grid(
    origin: [0, 2.5, 0],
    uAxis: [step, 0, 0],
    vAxis: [0, 0, step],
    stepsU: 100,
    stepsV: 60,
  ); // ceiling, x 0..5 m only (25%)
  return b.build(noiseAmplitude: 0.01, withIndices: !pointOnly);
}

/// The corridor floor alone (for the merge scene).
MeshData _corridorFloor() {
  const step = 0.05;
  final b = _MeshBuilder();
  b.grid(
    origin: [0, 0, 0],
    uAxis: [step, 0, 0],
    vAxis: [0, 0, step],
    stepsU: 400,
    stepsV: 60,
  );
  return b.build(noiseAmplitude: 0.01);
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

/// Outline axis-aligned bounds within [tol] of the given extents.
void _expectOutlineNear(
  List<Vector3> outline, {
  required List<double> min,
  required List<double> max,
  double tol = 0.05,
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
    expect(lo[k], closeTo(min[k], tol), reason: 'outline min axis $k');
    expect(hi[k], closeTo(max[k], tol), reason: 'outline max axis $k');
  }
}

// ── tests ────────────────────────────────────────────────────────────────────

void main() {
  // ── (a) the corridor from the report: floor-only seed ──────────────────────

  group('corridor a — indexed, floor-only seed', () {
    final mesh = _corridor();
    final r = fitPlanes(
      mesh,
      [_plane('HORIZONTAL_UPWARD', [10, 0, 1.5], [0, 1, 0])],
      scanId: 'corridor',
    );
    final unclaimedShare = r.unclaimedPointCount / r.pointCount;

    test('floor seed finds ground + 2 walls + ceiling', () {
      expect(r.objects, hasLength(4));
      expect(
        r.objects.map((o) => o.cls).toSet(),
        {
          VectorClass.ground,
          VectorClass.wall,
          VectorClass.ceiling,
        },
      );
      expect(
        r.objects.where((o) => o.cls == VectorClass.ground),
        hasLength(1),
      );
      expect(
        r.objects.where((o) => o.cls == VectorClass.wall),
        hasLength(2),
        reason: 'residual seeding searched what the floor seed never did',
      );
      expect(
        r.objects.where((o) => o.cls == VectorClass.ceiling),
        hasLength(1),
        reason: 'the ceiling is classed, not left unclassified',
      );
    });

    test('flat corridor walls are walls, never sheet piles', () {
      final walls = r.objects.where((o) => o.cls == VectorClass.wall).toList();
      expect(walls, hasLength(2));
      expect(
        r.objects.where((o) => o.cls == VectorClass.sheetPile),
        isEmpty,
        reason: 'a flat wall with sensor noise is never a sheet pile',
      );
      // The ripple estimate may pick up the sampling grid on a noisy flat
      // wall; what matters is that such a plane is never classed as a sheet
      // pile (a weak sheet-pile candidate degrades to wall).
    });

    test('< 10% of points unclaimed', () {
      expect(
        unclaimedShare,
        lessThan(0.10),
        reason: 'unclaimed ${r.unclaimedPointCount} of ${r.pointCount} '
            '(${(unclaimedShare * 100).toStringAsFixed(1)}%)',
      );
    });

    test('the surfaces are where the corridor puts them', () {
      final ground =
          r.objects.firstWhere((o) => o.cls == VectorClass.ground);
      _expectOutlineNear(
        ground.outline,
        min: [0, 0, 0],
        max: [20, 0, 3],
      );
      final walls = r.objects
          .where((o) => o.cls == VectorClass.wall)
          .toList()
        ..sort((a, b) => a.frame.centroid.z.compareTo(b.frame.centroid.z));
      _expectOutlineNear(walls[0].outline, min: [0, 0, 0], max: [5, 2.5, 0]);
      _expectOutlineNear(walls[1].outline, min: [0, 0, 3], max: [5, 2.5, 3]);
      final ceiling = r.objects
          .firstWhere((o) => o.cls == VectorClass.ceiling);
      expect(
        ceiling.frame.centroid.y,
        greaterThan(1.25),
        reason: 'the ceiling sits above mid-height',
      );
    });

    test('two runs produce byte-identical JSON', () {
      final r2 = fitPlanes(
        _corridor(),
        [_plane('HORIZONTAL_UPWARD', [10, 0, 1.5], [0, 1, 0])],
        scanId: 'corridor',
      );
      expect(jsonEncode(r.toJson()), jsonEncode(r2.toJson()));
    });
  });

  // ── (b) the same corridor as a POINT-ONLY mesh, no seeds ───────────────────

  group('corridor b — positions-only, no seeds', () {
    // The 5 cm point spacing needs band-sized (5 cm) hash cells for the
    // neighbourhood normal estimation — the Room preset's 3 cm voxels would
    // isolate every point.
    final opts = PlaneFitOptions()..voxelSizeMeters = 0.05;
    final mesh = _corridor(pointOnly: true);
    final r = fitPlanes(mesh, const [], options: opts, scanId: 'points');
    final unclaimedShare = r.unclaimedPointCount / r.pointCount;

    test('the histogram of ESTIMATED point normals seeds the surfaces', () {
      expect(
        r.objects.where((o) => o.cls == VectorClass.ground),
        hasLength(1),
        reason: 'the floor seeds from the estimated normals',
      );
      expect(
        r.objects.where((o) => o.cls == VectorClass.wall),
        hasLength(2),
        reason: 'both walls seed from the estimated normals',
      );
      expect(r.objects.length, greaterThanOrEqualTo(3));
    });

    test('< 10% of points unclaimed', () {
      expect(
        unclaimedShare,
        lessThan(0.10),
        reason: 'unclaimed ${r.unclaimedPointCount} of ${r.pointCount} '
            '(${(unclaimedShare * 100).toStringAsFixed(1)}%)',
      );
    });

    test('the floor outline spans the full corridor', () {
      final ground =
          r.objects.firstWhere((o) => o.cls == VectorClass.ground);
      _expectOutlineNear(
        ground.outline,
        min: [0, 0, 0],
        max: [20, 0, 3],
      );
    });
  });

  // ── (c) six coplanar floor seeds merge into one ground ─────────────────────

  group('corridor c — six coplanar floor pieces merge', () {
    // Six slightly tilted detected planes, one per 3.33 m stretch of the
    // floor — the live fit's "six separate floors" (real ARCore planes on
    // one flat floor differ by fractions of a degree). Each seed captures
    // its own strip (nearest centre wins), then the coplanar merge unites
    // them: the merged region refits the union, so the tilt washes out.
    final seeds = [
      for (var k = 0; k < 6; k++)
        _plane(
          'HORIZONTAL_UPWARD',
          [1.67 + 3.33 * k, 0, 1.5],
          [k.isEven ? 0.005 : -0.005, 1, 0],
        ),
    ];
    final r = fitPlanes(_corridorFloor(), seeds, scanId: 'merge');

    test('one object: the union ground', () {
      expect(r.objects, hasLength(1), reason: 'six pieces are one floor');
      expect(r.objects.single.cls, VectorClass.ground);
    });

    test('the merged object holds the summed inliers and full extent', () {
      final o = r.objects.single;
      expect(o.inlierCount, greaterThanOrEqualTo(23000));
      expect(
        o.inlierCount,
        closeTo(24461, 1500),
        reason: 'summed inliers of the six pieces',
      );
      expect(o.rmsMm, lessThan(12.0), reason: 'combined RMS stays honest');
      _expectOutlineNear(
        o.outline,
        min: [0, 0, 0],
        max: [20, 0, 3],
        tol: 0.1,
      );
    });
  });

  // ── (d) noise suppression ──────────────────────────────────────────────────

  group('corridor d — noise objects are suppressed', () {
    // A dense floor and a floating tilted sheet of exactly 63 points. The
    // sheet fits (its region clears minRegionPoints: 63 points within a
    // couple of millimetres of its plane), but its confidence collapses:
    // ratio is 1, yet its extent against the floor's density is ~0.0005 →
    // confidence ≈ 0.02 < 0.05, and 63 < 3 × 50 inliers — the noise rule
    // drops it. (The report's spurious "sheet pile": 63 points, confidence
    // 0.01.)
    final b = _MeshBuilder();
    b.grid(
      origin: [0, 0, 0],
      uAxis: [0.01, 0, 0],
      vAxis: [0, 0, 0.01],
      stepsU: 200,
      stepsV: 200,
    ); // dense 2 × 2 m floor
    // The 63-point sheet: a 9 × 7 grid spanning 4.5 × 3 m, tilted 10° about
    // the x axis, floating ≈ 0.1–0.9 m above the floor.
    final tilt = math.tan(10 * math.pi / 180);
    b.grid(
      origin: [1 - 4 * 0.5625, 0.5 + tilt * (1 - 4 * 0.5625 - 1), 0],
      uAxis: [0.5625, 0.5625 * tilt, 0],
      vAxis: [0, 0, 0.5],
      stepsU: 8,
      stepsV: 6,
    );
    final mesh = b.build(noiseAmplitude: 0.002);

    final r = fitPlanes(
      mesh,
      [
        _plane('HORIZONTAL_UPWARD', [1, 0, 1], [0, 1, 0]),
        _plane(
          'VERTICAL',
          [1, 0.5, 1],
          [
            -math.sin(10 * math.pi / 180),
            math.cos(10 * math.pi / 180),
            0,
          ],
        ),
      ],
      scanId: 'noise',
    );

    test('the 63-point low-confidence sheet is not returned', () {
      expect(r.objects, hasLength(1), reason: 'only the floor survives');
      expect(r.objects.single.cls, VectorClass.ground);
      expect(
        r.objects.single.inlierCount,
        greaterThan(39000),
        reason: 'the floor region itself is intact',
      );
      expect(
        r.unclaimedPointCount,
        greaterThanOrEqualTo(63),
        reason: 'the sheet\'s points stay honestly unclaimed',
      );
    });

    test('a flat wall is never a sheet pile', () {
      final wallMesh = _corridor();
      final wallFit = fitPlanes(
        wallMesh,
        [
          _plane('VERTICAL', [2.5, 1.25, 0], [0, 0, 1]),
        ],
        scanId: 'flatwall',
      );
      expect(
        wallFit.objects.map((o) => o.cls),
        everyElement(isNot(VectorClass.sheetPile)),
        reason: 'a flat 5 × 2.5 m wall piece has no ripple to class it '
            'sheet pile',
      );
    });
  });

  // ── (e) the index-full path is byte-identical to the pre-fix fitter ────────

  group('corridor e — index-full path byte-identity', () {
    // Golden JSON captured from the fitter BEFORE the corridor fix (residual
    // seeding, point normals, merge, suppression). A mesh with triangle
    // indices must fit EXACTLY as before: same objects, same floats, same
    // outline order. If this breaks, something in the restructure leaked
    // into the indexed path.
    const goldenDetected =
        '{"schemaVersion":1,"pointCount":312,"unclaimedPointCount":0,'
        '"voxelSizeMeters":0.03,"objects":[{"id":"gold-p0","class":"ground",'
        '"kind":"plane","normal":[0.0,1.0,0.0],"d":0.0,"frame":{"centroid":'
        '[0.300000003610666,0.0,0.300000003610666],"basis":[[0.0,0.0,-1.0],'
        '[-1.0,0.0,0.0],[0.0,1.0,0.0]]},"outline":[0.6000000238418579,0.0,'
        '0.6000000238418579,0.6000000238418579,0.0,0.0,0.0,0.0,0.0,0.0,0.0,'
        '0.6000000238418579],"inlierCount":169,"inlierRatio":0.9285714285714286,'
        '"extentCovered":0.9848484457141237,"rmsMm":0.0,"confidence":'
        '0.9562960462969168,"provisional":false,"sourcePass":"finalPass",'
        '"fittedMesh":"processed","bboxExtent":[0.6000000238418579,'
        '0.6000000238418579,0.0]},{"id":"gold-p1","class":"wall","kind":'
        '"plane","normal":[-0.0,-0.0,-1.0],"d":-0.6000000238418579,"frame":'
        '{"centroid":[0.300000003610666,0.25000000101598824,'
        '0.6000000238418579],"basis":[[0.0,-1.0,0.0],[-1.0,0.0,0.0],'
        '[-0.0,-0.0,-1.0]]},"outline":[0.6000000238418579,0.5,'
        '0.6000000238418579,0.6000000238418579,0.0,0.6000000238418579,0.0,'
        '0.0,0.6000000238418579,0.0,0.5,0.6000000238418579],"inlierCount":143,'
        '"inlierRatio":0.9166666666666666,"extentCovered":1.0,"rmsMm":0.0,'
        '"confidence":0.9574271077563381,"provisional":false,"sourcePass":'
        '"finalPass","fittedMesh":"processed","bboxExtent":[0.5,'
        '0.6000000238418579,0.0]}]}';
    const goldenHistogram =
        '{"schemaVersion":1,"pointCount":312,"unclaimedPointCount":0,'
        '"voxelSizeMeters":0.03,"objects":[{"id":"gold-p0","class":"ground",'
        '"kind":"plane","normal":[0.0,-1.0,0.0],"d":0.0,"frame":{"centroid":'
        '[0.300000003610666,0.0,0.300000003610666],"basis":[[-0.0,0.0,1.0],'
        '[-1.0,-0.0,0.0],[0.0,-1.0,0.0]]},"outline":[0.6000000238418579,0.0,'
        '0.0,0.6000000238418579,0.0,0.6000000238418579,0.0,0.0,'
        '0.6000000238418579,0.0,0.0,0.0],"inlierCount":169,"inlierRatio":'
        '0.9285714285714286,"extentCovered":0.9848484457141237,"rmsMm":0.0,'
        '"confidence":0.9562960462969168,"provisional":false,"sourcePass":'
        '"finalPass","fittedMesh":"processed","bboxExtent":'
        '[0.6000000238418579,0.6000000238418579,0.0]},{"id":"gold-p1",'
        '"class":"wall","kind":"plane","normal":[0.0,0.0,1.0],"d":'
        '0.6000000238418579,"frame":{"centroid":[0.300000003610666,'
        '0.25000000101598824,0.6000000238418579],"basis":[[0.0,1.0,0.0],'
        '[-1.0,0.0,0.0],[0.0,0.0,1.0]]},"outline":[0.6000000238418579,0.0,'
        '0.6000000238418579,0.6000000238418579,0.5,0.6000000238418579,0.0,'
        '0.5,0.6000000238418579,0.0,0.0,0.6000000238418579],"inlierCount":'
        '143,"inlierRatio":0.9166666666666666,"extentCovered":1.0,"rmsMm":'
        '0.0,"confidence":0.9574271077563381,"provisional":false,'
        '"sourcePass":"finalPass","fittedMesh":"processed","bboxExtent":'
        '[0.5,0.6000000238418579,0.0]}]}';

    test('detected-seed fit is byte-identical', () {
      final r = fitPlanes(
        _goldenScene(),
        [
          _plane('HORIZONTAL_UPWARD', [0.3, 0, 0.3], [0, 1, 0]),
          _plane('VERTICAL', [0.3, 0.25, 0.6], [0, 0, -1]),
        ],
        // The goldens were captured with the original one-voxel band; pin it
        // so this test keeps proving "index-full path unchanged".
        options: PlaneFitOptions()..distanceBandVoxels = 1.0,
        scanId: 'gold',
      );
      expect(jsonEncode(r.toJson()), goldenDetected);
    });

    test('histogram-seed fit is byte-identical', () {
      final r = fitPlanes(
        _goldenScene(),
        const [],
        options: PlaneFitOptions()..distanceBandVoxels = 1.0,
        scanId: 'gold',
      );
      expect(jsonEncode(r.toJson()), goldenHistogram);
    });
  });
}

/// A small deterministic index-full mesh: a 0.6 × 0.6 m floor grid at y = 0
/// (5 cm steps) and a 0.6 × 0.5 m wall at z = 0.6 spanning y 0..0.5. Both
/// faces fully claimable — no residual round fires, so the output pins the
/// pre-fix fitter exactly.
MeshData _goldenScene() {
  final pos = <double>[];
  final idx = <int>[];

  void grid(
    List<double> origin,
    List<double> uAxis,
    List<double> vAxis,
    int stepsU,
    int stepsV,
  ) {
    final start = pos.length ~/ 3;
    for (var i = 0; i <= stepsU; i++) {
      for (var j = 0; j <= stepsV; j++) {
        pos
          ..add(origin[0] + uAxis[0] * i + vAxis[0] * j)
          ..add(origin[1] + uAxis[1] * i + vAxis[1] * j)
          ..add(origin[2] + uAxis[2] * i + vAxis[2] * j);
      }
    }
    for (var i = 0; i < stepsU; i++) {
      for (var j = 0; j < stepsV; j++) {
        final a = start + i * (stepsV + 1) + j;
        final b = start + (i + 1) * (stepsV + 1) + j;
        final c = start + i * (stepsV + 1) + j + 1;
        final d = start + (i + 1) * (stepsV + 1) + j + 1;
        idx..add(a)..add(b)..add(c)..add(b)..add(d)..add(c);
      }
    }
  }

  grid([0, 0, 0], [0.05, 0, 0], [0, 0, 0.05], 12, 12); // floor
  grid([0, 0, 0.6], [0.05, 0, 0], [0, 0.05, 0], 12, 10); // wall z = 0.6

  return MeshData(
    positions: Float32List.fromList(pos),
    indices: Uint32List.fromList(idx),
  );
}
