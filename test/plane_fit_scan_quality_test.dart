import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:structura/export/exporters.dart';
import 'package:structura/export/ifc_exporter.dart';
import 'package:structura/model/capture_report.dart';
import 'package:structura/model/scan.dart';
import 'package:structura/vectorize/coverage_verdict.dart';
import 'package:structura/vectorize/plane_fit.dart';
import 'package:structura/vectorize/plane_objects.dart';
import 'package:structura/vectorize/persistence.dart';
import 'package:vector_math/vector_math_64.dart';

/// Scan-quality regressions from a real 6.5 × 7.5 m room scan:
///
///   1. the CEILING was fitted but classed `unclassifiedPlane` (there was no
///      ceiling class) — a near-horizontal plane at or above the mesh's
///      mid-height is now `VectorClass.ceiling`, labelled "Ceiling", exported
///      on its own DXF layer and as an IfcSlab .ROOF., and the coverage
///      verdict reads the class;
///   2. ONE physical wall came out as FOUR overlapping wall objects with the
///      same heading (centres within 0.6 m) because the wall surface is
///      ~66 mm thick and the old merge rule only joined planes whose gap was
///      under the distance band — pieces of one thick wall now merge
///      (outlines overlapping, gap ≤ [maxThickWallGapMeters]) into ONE wall
///      reporting [PrimitiveObject.thicknessMeters];
///   3. ARCore FEATURE POINTS steer the fit: sparse mesh + dense tracked
///      points finds the wall the mesh alone cannot support.
///
/// No Flutter, no Random: every scene is built on a deterministic grid.

/// Deterministic pseudo-uniform in [0, 1) — no Random, stable across runs.
double _hash01(int i, int c) {
  final s = math.sin(i * 12.9898 + c * 78.233) * 43758.5453;
  return s - s.floorToDouble();
}

/// Grows a triangle mesh patch by patch (consistent winding → sane derived
/// normals for the fit's normal gate).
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

  /// ±[amplitude] deterministic noise on every coordinate of every vertex
  /// (the same Irwin–Hall-style hash the corridor regression uses) — a
  /// real scan is never perfectly clean, and the merge gate's outline
  /// tolerance behaves like the real one only under measurement noise.
  MeshData mesh({double noiseAmplitude = 0}) {
    final positions = Float32List.fromList(pos);
    if (noiseAmplitude > 0) {
      for (var v = 0; v < positions.length ~/ 3; v++) {
        for (var axis = 0; axis < 3; axis++) {
          positions[v * 3 + axis] +=
              noiseAmplitude * (2 * _hash01(v, axis * 11 + 3) - 1);
        }
      }
    }
    return MeshData(
      positions: positions,
      indices: Uint32List.fromList(idx),
    );
  }
}

/// A wall patch in the x–y plane (normal ±z), 2 m wide × 2.5 m high, 5 cm
/// grid, starting at [x0], base [zOffset], tilted by [tiltRad] about the x
/// axis (z grows with x).
void _wallPatch(
  Builder b, {
  double x0 = 0,
  double zOffset = 0,
  double tiltRad = 0,
}) {
  b.grid(
    origin: [x0, 0, zOffset],
    uAxis: [0.05, 0, 0.05 * math.tan(tiltRad)],
    vAxis: [0, 0.05, 0],
    stepsU: 40,
    stepsV: 50,
  );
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

void main() {
  ScanPlaneInfo plane(String type, List<double> c, List<double> n) =>
      _plane(type, c, n);

  void wallPatch(Builder b, {double x0 = 0, double zOffset = 0, double tiltRad = 0}) =>
      _wallPatch(b, x0: x0, zOffset: zOffset, tiltRad: tiltRad);

  test('ceiling: a room mesh with floor + ceiling classes the ceiling', () {
    // 4 × 3 m floor at y = 0, ceiling at y = 2.5, no detected planes — the
    // histogram seeds both surfaces (their offsets differ by 2.5 m).
    final b = Builder();
    b.grid(
      origin: [-2, 0, -1.5],
      uAxis: [0, 0, 0.05],
      vAxis: [0.05, 0, 0],
      stepsU: 60,
      stepsV: 80,
    ); // floor
    b.grid(
      origin: [-2, 2.5, -1.5],
      uAxis: [0, 0, 0.05],
      vAxis: [0.05, 0, 0],
      stepsU: 60,
      stepsV: 80,
    ); // ceiling
    final r = fitPlanes(b.mesh(), const [], scanId: 'ceil');

    expect(
      r.objects.where((o) => o.cls == VectorClass.ground),
      hasLength(1),
      reason: 'the floor is below mid-height',
    );
    final ceilings = r.objects.where((o) => o.cls == VectorClass.ceiling);
    expect(ceilings, hasLength(1), reason: 'the ceiling sits above mid-height');
    expect(ceilings.single.frame.centroid.y, greaterThan(1.25));
    expect(
      ceilings.single.frame.centroid.y,
      lessThan(2.5 + 0.05),
      reason: 'and it is the ceiling surface, not a phantom mid-plane',
    );
  });

  test('ceiling label, DXF layer and summary wording', () {
    expect(vectorClassLabel(VectorClass.ceiling), 'Ceiling');
    expect(vectorClassLayerSuffix(VectorClass.ceiling), 'CEILING');

    final objects = [
      PrimitiveObject(
        id: 'c',
        cls: VectorClass.ceiling,
        kind: PrimitiveKind.plane,
        normal: Vector3(0, -1, 0),
        d: 2.5,
        frame: PrimitiveFrame.fromNormal(Vector3(0, -1, 0), Vector3(0, 2.5, 0)),
        outline: [
          Vector3(-2, 2.5, -1.5),
          Vector3(2, 2.5, -1.5),
          Vector3(2, 2.5, 1.5),
          Vector3(-2, 2.5, 1.5),
        ],
        inlierCount: 100,
        inlierRatio: 0.9,
        extentCovered: 0.9,
        rmsMm: 1,
        confidence: 0.9,
        provisional: false,
        sourcePass: FitSource.finalPass,
        fittedMesh: FittedMesh.processed,
        bboxExtent: Vector3(4, 3, 0.01),
      ),
    ];
    final dxf = MeshExporters.encodeDxfVectorObjects(objects);
    // R20: the ceiling carries only 100 points, so it stands doubtful and is
    // OMITTED from the default DXF — the class layer is never written.
    expect(dxf, isNot(contains('STRUCTURAVECTOR_CEILING')));
    // On request it is written — but on the separate doubtful layer, never
    // the class layer (R20).
    final optedIn = MeshExporters.encodeDxfVectorObjects(
      objects,
      includeDoubtful: true,
    );
    expect(optedIn, contains('STRUCTURA_DOUBTFUL'));
    expect(optedIn, isNot(contains('STRUCTURAVECTOR_CEILING')));
    expect(
      vectorSummaryFor(objects),
      // The synthetic ceiling carries only 100 points — thin support, so
      // the summary honestly splits it out as doubtful (see R13).
      '1 vector objects (planes): 0 ground, 0 walls, 1 ceilings '
      '(1 doubtful), 0 sheet-pile candidates, 0 unclassified',
    );
  });

  test('coverage verdict: a VectorClass.ceiling object satisfies the ceiling '
      'rule directly', () {
    PrimitiveObject obj(VectorClass cls, Vector3 centroid, Vector3 normal) =>
        PrimitiveObject(
          id: 'v-${cls.name}',
          cls: cls,
          kind: PrimitiveKind.plane,
          normal: normal.normalized(),
          d: 1,
          frame: PrimitiveFrame.fromNormal(normal, centroid),
          outline: const [],
          inlierCount: 100,
          inlierRatio: 0.9,
          extentCovered: 0.9,
          rmsMm: 1,
          confidence: 0.9,
          provisional: true,
          sourcePass: FitSource.live,
          fittedMesh: FittedMesh.processed,
          bboxExtent: Vector3(2, 2, 0.01),
        );

    final v = verdict(
      objects: [
        obj(VectorClass.ground, Vector3(0, -1, 0), Vector3(0, 1, 0)),
        obj(VectorClass.ceiling, Vector3(0, 2.5, 0), Vector3(0, -1, 0)),
        obj(VectorClass.wall, Vector3(0, 0, -3), Vector3(0, 0, -1)),
        obj(VectorClass.wall, Vector3(3, 0, 0), Vector3(1, 0, 0)),
        obj(VectorClass.wall, Vector3(-3, 0, 0), Vector3(-1, 0, 0)),
      ],
      sectorCoverage: [0.5, 0.5, 0.5, 0.5, 0.5, 0.5, 0.5, 0.5],
      cameraYawDeg: 0,
      floorCoverage: 0,
      ceilingCoverage: 0,
      preset: ScanPreset.room,
    );
    expect(v.isEnough, isTrue);
  });

  test('thick wall: four overlapping slabs (gap ≤ 0.35 m, same heading) '
      'merge into ONE wall reporting the thickness', () {
    // One physical wall along x, its two faces (plus two in-between
    // planes a real scan produced) at z = 0, 0.11, 0.22, 0.33 — each
    // further apart than the 6 cm distance band, all within
    // maxThickWallGapMeters, all overlapping in outline. This is the
    // reported defect: four wall objects with centres within 0.6 m.
    const gap = 0.11;
    final b = Builder();
    for (var k = 0; k < 4; k++) {
      wallPatch(b, zOffset: gap * k);
    }
    final seeds = [
      for (var k = 0; k < 4; k++)
        plane('VERTICAL', [1.0, 1.25, gap * k], [0, 0, 1]),
    ];
    final r = fitPlanes(b.mesh(), seeds, scanId: 'thick');

    expect(r.objects, hasLength(1), reason: 'four slabs are ONE wall');
    final w = r.objects.single;
    expect(w.cls, VectorClass.wall);
    // The merged plane is the wall's mid-plane; the reported thickness is
    // the spread of the extreme member planes.
    expect(w.thicknessMeters, isNotNull);
    expect(w.thicknessMeters!, closeTo(gap * 3, 0.02));
    // The merged outline spans the union; inliers are summed.
    expect(w.inlierCount, greaterThan(8000));
    double lo(double Function(Vector3) f) =>
        w.outline.map(f).reduce(math.min);
    double hi(double Function(Vector3) f) =>
        w.outline.map(f).reduce(math.max);
    expect(lo((p) => p.x), closeTo(0, 0.05));
    expect(hi((p) => p.x), closeTo(2, 0.05));
    // RMS is measured against the mid-plane — an honest ~57 mm for a
    // 33 cm-thick member spread, not the sub-mm of one face.
    expect(w.rmsMm, greaterThan(20.0));
  });

  test('thin gap stays under the named constant gate', () {
    expect(maxThickWallGapMeters, 0.35);
  });

  test('end-to-end coplanar panels still merge (touching outlines, '
      'coplanar within the band)', () {
    // Both panels flat at z = 0; the SEEDS carry the ±0.29° yaw a real
    // ARCore pair would (the corridor regression's setup), so the two
    // regions split near the seam and the coplanar rule unites them.
    final b = Builder();
    wallPatch(b, x0: 0); // x 0..2, z 0
    wallPatch(b, x0: 2); // x 2..4, z 0
    final r = fitPlanes(
      b.mesh(noiseAmplitude: 0.01),
      [
        plane('VERTICAL', [1.0, 1.25, 0], [0.005, 0, 1]),
        plane('VERTICAL', [3.0, 1.25, 0], [-0.005, 0, 1]),
      ],
      scanId: 'panels',
    );
    expect(r.objects, hasLength(1), reason: 'two panels, one wall');
    final w = r.objects.single;
    expect(w.cls, VectorClass.wall);
    double lo(double Function(Vector3) f) =>
        w.outline.map(f).reduce(math.min);
    double hi(double Function(Vector3) f) =>
        w.outline.map(f).reduce(math.max);
    expect(lo((p) => p.x), closeTo(0, 0.06));
    expect(hi((p) => p.x), closeTo(4, 0.06));
    // Merely touching at an edge (coplanar rule, not the thick-wall rule):
    // no thickness to report.
    expect(w.thicknessMeters, isNull);
  });

  test('end-to-end panels offset beyond the band do NOT merge '
      '(edge-touching outlines alone are not enough)', () {
    final b = Builder();
    wallPatch(b, x0: 0); // x 0..2, z 0
    wallPatch(b, x0: 2, zOffset: 0.2); // x 2..4, z 0.2 — same footprint
    final r = fitPlanes(
      b.mesh(noiseAmplitude: 0.01),
      [
        plane('VERTICAL', [1.0, 1.25, 0], [0, 0, 1]),
        plane('VERTICAL', [3.0, 1.25, 0.21], [0, 0, 1]),
      ],
      scanId: 'offset-panels',
    );
    expect(
      r.objects.where((o) => o.cls == VectorClass.wall),
      hasLength(2),
      reason: 'gap 0.2 m > band, outlines only touch at an edge — '
          'the thick-wall overlap rule cannot apply',
    );
    expect(r.objects.every((o) => o.thicknessMeters == null), isTrue);
  });

  test('adjacent perpendicular walls never merge', () {
    final b = Builder();
    wallPatch(b, x0: 0); // wall z = 0, x 0..2 (normal ±z)
    b.grid(
      origin: [0, 0, 0],
      uAxis: [0, 0, 0.05],
      vAxis: [0, 0.05, 0],
      stepsU: 40,
      stepsV: 50,
    ); // wall x = 0, z 0..2 (normal ±x) — shares the corner edge
    final r = fitPlanes(
      b.mesh(),
      [
        plane('VERTICAL', [1.0, 1.25, 0], [0, 0, 1]),
        plane('VERTICAL', [0, 1.25, 1.0], [1, 0, 0]),
      ],
      scanId: 'corner',
    );
    expect(
      r.objects,
      hasLength(2),
      reason: 'perpendicular planes are not one wall, '
          'however much their outlines touch',
    );
    expect(r.objects.every((o) => o.cls == VectorClass.wall), isTrue);
  });

  test('feature points steer the fit: a sparse-mesh wall is found with them '
      'and not without', () {
    // Dense floor (seeds the ground) + a wall mesh too sparse to clear
    // minRegionPoints (6 × 5 = 30 < 50), plus 21 × 25 tracked feature
    // points densely covering that wall. Nothing sits on the floor plane
    // (the wall base starts 5 cm up), so the surfaces cannot steal each
    // other's points.
    final b = Builder();
    b.grid(
      origin: [-1, 0, -1.5],
      uAxis: [0, 0, 0.05],
      vAxis: [0.05, 0, 0],
      stepsU: 60,
      stepsV: 80,
    ); // floor 4 × 3 m
    b.grid(
      origin: [0, 0.05, 0],
      uAxis: [0.4, 0, 0],
      vAxis: [0, 0.6, 0],
      stepsU: 5,
      stepsV: 4,
    ); // sparse wall: 6 × 5 = 30 vertices at z = 0, y 0.05..2.45
    final mesh = b.mesh();

    final features = <double>[];
    for (var i = 0; i <= 20; i++) {
      for (var j = 0; j <= 24; j++) {
        features
          ..add(i * 0.1)
          ..add(0.05 + j * 0.1)
          ..add(0.0);
      }
    }
    final featureBuf = Float32List.fromList(features);

    final without = fitPlanes(mesh, const [], scanId: 'feat0');
    expect(
      without.objects.where((o) => o.cls == VectorClass.wall),
      isEmpty,
      reason: '30 wall vertices cannot clear minRegionPoints',
    );
    expect(
      without.objects.where((o) => o.cls == VectorClass.ground),
      hasLength(1),
    );

    final withFeatures = fitPlanes(
      mesh,
      const [],
      scanId: 'feat1',
      featurePoints: featureBuf,
    );
    final walls =
        withFeatures.objects.where((o) => o.cls == VectorClass.wall).toList();
    expect(walls, hasLength(1), reason: 'the tracked points surface the wall');
    final w = walls.single;
    // The region still holds MESH points (features never conjure an object
    // alone) — the reported inlier count stays mesh-only.
    expect(w.inlierCount, greaterThanOrEqualTo(25));
    expect(w.inlierCount, lessThan(60));
    expect(w.frame.centroid.z, closeTo(0, 0.02));
    expect(w.normal.z.abs(), closeTo(1, 0.01));
  });

  test('feature points never create an object without mesh points', () {
    // A wall patch that exists ONLY as feature points: the fit must not
    // return it (a region needs minRegionPoints/2 mesh points).
    final b = Builder();
    b.grid(
      origin: [-1, 0, -1.5],
      uAxis: [0, 0, 0.05],
      vAxis: [0.05, 0, 0],
      stepsU: 60,
      stepsV: 80,
    ); // floor only
    final mesh = b.mesh();

    final features = <double>[];
    for (var i = 0; i <= 20; i++) {
      for (var j = 0; j <= 24; j++) {
        features
          ..add(i * 0.1)
          ..add(1.0 + j * 0.1)
          ..add(0.0);
      }
    }
    final r = fitPlanes(
      mesh,
      const [],
      scanId: 'airwall',
      featurePoints: Float32List.fromList(features),
    );
    expect(
      r.objects.where((o) => o.cls == VectorClass.wall),
      isEmpty,
      reason: 'feature points alone are never an object',
    );
    expect(
      r.objects,
      hasLength(1),
      reason: 'only the mesh floor survives the fit',
    );
  });

  test('json round trip: ceiling class and thicknessMeters', () {
    final o = PrimitiveObject(
      id: 'rt',
      cls: VectorClass.ceiling,
      kind: PrimitiveKind.plane,
      normal: Vector3(0, -1, 0),
      d: 2.5,
      frame: PrimitiveFrame.fromNormal(Vector3(0, -1, 0), Vector3(0, 2.5, 0)),
      outline: const [],
      inlierCount: 100,
      inlierRatio: 0.9,
      extentCovered: 0.9,
      rmsMm: 1,
      confidence: 0.9,
      provisional: false,
      sourcePass: FitSource.finalPass,
      fittedMesh: FittedMesh.processed,
      bboxExtent: Vector3(4, 3, 0.01),
      thicknessMeters: 0.35,
    );
    final back = PrimitiveObject.fromJson(jsonDecode(jsonEncode(o.toJson())));
    expect(back.cls, VectorClass.ceiling);
    expect(back.thicknessMeters, 0.35);

    // Absent field → null; unknown class name still degrades safely.
    final legacy = PrimitiveObject.fromJson(const {
      'id': 'old',
      'class': 'wall',
      'kind': 'plane',
    });
    expect(legacy.thicknessMeters, isNull);
    final future = PrimitiveObject.fromJson(const {'class': 'trench'});
    expect(future.cls, VectorClass.unclassifiedPlane);

    // A fit without merges writes no thickness key at all.
    final b = Builder();
    wallPatch(b);
    final r = fitPlanes(b.mesh(), const [], scanId: 'plain');
    expect(r.objects, hasLength(1));
    expect(r.objects.single.toJson().containsKey('thicknessMeters'), isFalse);
  });

  test('IFC: a ceiling exports as IfcSlab with PredefinedType .ROOF.', () {
    PrimitiveObject obj(VectorClass cls, double y) => PrimitiveObject(
          id: 'x-${cls.name}',
          cls: cls,
          kind: PrimitiveKind.plane,
          normal: Vector3(0, -1, 0),
          d: y,
          frame: PrimitiveFrame.fromNormal(Vector3(0, -1, 0), Vector3(0, y, 0)),
          outline: [
            Vector3(-2, y, -1.5),
            Vector3(2, y, -1.5),
            Vector3(2, y, 1.5),
            Vector3(-2, y, 1.5),
          ],
          inlierCount: 100,
          inlierRatio: 0.9,
          extentCovered: 0.9,
          rmsMm: 1,
          confidence: 0.9,
          provisional: false,
          sourcePass: FitSource.finalPass,
          fittedMesh: FittedMesh.processed,
          bboxExtent: Vector3(4, 3, 0.01),
        );

    final scan = Scan(
      id: 'ifc-ceiling',
      createdAt: DateTime.utc(2026, 1, 1, 12, 30),
      quality: CaptureQuality.lidar,
      name: 'Ceiling probe',
      preset: ScanPreset.room,
      gravityAligned: true,
      mesh: MeshData(
        positions: Float32List(0),
        indices: Uint32List(0),
      ),
      planes: const [],
      primitives: [obj(VectorClass.ground, 0), obj(VectorClass.ceiling, 2.5)],
    );
    final t = ascii.decode(
      // R20: the fixture objects carry only 100 points (doubtful), so the
      // class→entity mapping is exercised on the opted-in export.
      encodeIfcPlanes(scan, includeDoubtful: true),
    );
    expect('IFCSLAB('.allMatches(t).length, 2, reason: 'ground + ceiling');
    expect(t, contains('.ROOF.'));
    expect(t, contains("'Ceiling'"));
    expect(t, contains('.FLOOR.'));
  });

  test('persistence: a ceiling sidecar round trips and old files still load',
      () {
    final o = PrimitiveObject.fromJson(const {
      'id': 'c1',
      'class': 'ceiling',
      'kind': 'plane',
      'normal': [0, -1, 0],
      'd': 2.5,
      'thicknessMeters': 0.33,
    });
    expect(o.cls, VectorClass.ceiling);
    expect(o.thicknessMeters, 0.33);
    final encoded = encodePrimitivesJson(
      objects: [o],
      fittedMesh: FittedMesh.processed,
      voxelSizeMeters: 0.03,
      pointCount: 100,
      unclaimedPointCount: 0,
    );
    final decoded = decodePrimitivesJson(encoded);
    expect(decoded, isNotNull);
    expect(decoded!.objects.single.cls, VectorClass.ceiling);
    expect(decoded.objects.single.thicknessMeters, 0.33);
  });
}
