import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:structura/model/scan.dart';
import 'package:structura/vectorize/plane_fit.dart';
import 'package:structura/vectorize/plane_objects.dart';
import 'package:vector_math/vector_math_64.dart';

/// Synthetic geometry regressions for the four plane-fitting improvements
/// (branch fix/trenchtwin-plane-fit), each on a scene small enough to
/// reason about:
///
///   1. pipe exclusion: a half-cylinder pipe resting on a plane is
///      detected before seeding and kept out of the planes
///      ([PlaneFitResult.pipePointCount]); with detection off it seeded
///      phantom walls, so the scene carries no real walls and ANY wall
///      object is a failure. The detector marks per cell, so its
///      completeness must hold at any cloud size (a 165 000-point scene).
///   2. normals from positions: a positions-only mesh (the live fitter's
///      MeshData carries no channel normals and no triangles) fits the
///      same planes as the same mesh WITH exact channel normals — the
///      estimation path is not a quality downgrade.
///   3. large plane fully claimed: a wide flat floor sharing its
///      histogram bin with a drift-tilted surface keeps its own seed
///      normal (seeds split per offset cluster) — the pre-fix bin-mean
///      tilt left a measured 22 m floor 28% claimed.
///   4. statistical outlier removal: scattered noise points are removed
///      before fitting ([PlaneFitResult.removedOutlierCount]) while a
///      sparse (400 pts/m²) grid surface survives intact. The fence's
///      mean, σ and median read real neighbour distances only — a tight
///      noise cluster survives no more than isolated scatter — and on
///      the positions-only path (no triangle connectivity to vouch for
///      a vertex) a sparse wall beside a dense floor keeps its points.
///
/// Every scene is built from deterministic triangle grids (fixed-seed
/// Random only for the outlier scatter), so the fits are reproducible.

/// Grows a triangle mesh patch by patch (consistent winding; fitPlanes
/// derives normals from the triangles when none are supplied).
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

  /// Stamps a curved parametric grid: vertex (i, j) at [fn], quads split
  /// consistently so derived triangle normals are consistent along the
  /// surface — a curved pipe run carries sweeping normals the detector
  /// reads.
  void parametricGrid({
    required Vector3 Function(int i, int j) fn,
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
        final p = fn(i, j);
        pos
          ..add(p.x)
          ..add(p.y)
          ..add(p.z);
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

  /// Stamps one isolated vertex (no triangles) — for outlier scatter.
  void point(double x, double y, double z) {
    pos
      ..add(x)
      ..add(y)
      ..add(z);
  }

  int get vertexCount => pos.length ~/ 3;

  /// [indices] overrides the stamped triangle list — `Uint32List(0)`
  /// yields the live fitter's positions-only mesh (no triangles, so
  /// `fitPlanes` must estimate every normal from positions).
  MeshData mesh({Float32List? normals, Uint32List? indices}) => MeshData(
        positions: Float32List.fromList(pos),
        indices: indices ?? Uint32List.fromList(idx),
        normals: normals,
      );
}

/// A horizontal square patch on the y = [y] plane.
void groundPatch(
  Builder b, {
  required double x0,
  required double z0,
  required double sizeX,
  required double sizeZ,
  required double step,
  double y = 0,
}) {
  b.grid(
    origin: [x0, y, z0],
    uAxis: [step, 0, 0],
    vAxis: [0, 0, step],
    stepsU: (sizeX / step).round(),
    stepsV: (sizeZ / step).round(),
  );
}

/// The honest fit accounting: every vertex is claimed by an object, or
/// unclaimed, or excluded before the fit (outliers / pipes).
void expectHonestAccounting(PlaneFitResult r) {
  final claimed = r.objects.fold(0, (s, o) => s + o.inlierCount);
  expect(
    claimed + r.unclaimedPointCount + r.removedOutlierCount + r.pipePointCount,
    r.pointCount,
    reason: 'pointCount = claimed + unclaimed + removedOutliers + '
        'pipePoints must hold exactly',
  );
}

void main() {
  group('pipe exclusion', () {
    // Ground 4 × 4 m plus one half-cylinder pipe (R 0.05, length 3 m)
    // resting on it along x at z = 2 — only the upper half exists, as on
    // a real trench section. No walls: any wall object is a phantom
    // seeded by the pipe's curved run.
    test('pipe points are excluded and seed no phantom walls', () {
      final b = Builder();
      groundPatch(b, x0: 0, z0: 0, sizeX: 4, sizeZ: 4, step: 0.05);
      final groundVerts = b.vertexCount;
      const r = 0.05, zC = 2.0, yC = r;
      b.parametricGrid(
        fn: (i, j) => Vector3(
          3.0 * i / 75,
          yC + r * math.cos(math.pi * j / 10),
          zC + r * math.sin(math.pi * j / 10),
        ),
        stepsU: 75,
        stepsV: 10,
      );
      final pipeVerts = b.vertexCount - groundVerts;
      final m = b.mesh();
      final res = fitPlanes(m, const [], scanId: 'pipe-exclusion');

      expect(
        res.pipePointCount,
        greaterThan(pipeVerts ~/ 2),
        reason: 'most of the pipe must be detected and excluded',
      );
      expectHonestAccounting(res);
      expect(
        res.objects.where((o) => o.cls == VectorClass.wall),
        isEmpty,
        reason: 'a half-pipe must not seed phantom walls',
      );
      final grounds = res.objects.where((o) => o.cls == VectorClass.ground);
      expect(grounds, isNotEmpty);
      final groundInliers = grounds.fold(0, (s, o) => s + o.inlierCount);
      expect(
        groundInliers,
        greaterThan((groundVerts * 0.8).round()),
        reason: 'the plane under the pipe survives the detection',
      );
    });

    // Marking is per CELL while the old budget strided per POINT, so the
    // stride left a cell unevaluated as soon as its population dropped
    // under the stride — silent starvation that grew with the cloud
    // (stride 1 only below 80 000 usable points; the measured scenes sit
    // just under). This scene is 3× past that line: a real phone scan
    // must still lose its pipe here.
    test('pipe found in a 165 000-point scene', () {
      final b = Builder();
      groundPatch(b, x0: 0, z0: 0, sizeX: 24, sizeZ: 12, step: 0.05);
      final groundVerts = b.vertexCount;
      for (final z in [0.0, 12.0]) {
        b.grid(
          origin: [0, 0, z], // long wall along x, 2.5 m high
          uAxis: [0.05, 0, 0],
          vAxis: [0, 0.05, 0],
          stepsU: 480,
          stepsV: 50,
        );
      }
      final wallVerts = b.vertexCount - groundVerts;
      const r = 0.05, zC = 6.0, yC = r;
      // The arc runs toward −z so the (a,b,c) quad winding of
      // [Builder.parametricGrid] derives OUTWARD-facing vertex normals —
      // the orientation a scanned surface carries (channel normals face
      // the sensor). The +z arc of the same parametrization winds them
      // INTO the axis, an orientation no real scan produces: the pipe
      // mask's outward-facing capture would then reject the true pipe
      // surface itself.
      b.parametricGrid(
        fn: (i, j) => Vector3(
          10.5 + 3.0 * i / 75,
          yC + r * math.cos(math.pi * j / 10),
          zC - r * math.sin(math.pi * j / 10),
        ),
        stepsU: 75,
        stepsV: 10,
      );
      final pipeVerts = b.vertexCount - groundVerts - wallVerts;
      expect(b.vertexCount, greaterThan(80000));

      final res = fitPlanes(b.mesh(), const [], scanId: 'pipe-large-cloud');

      expectHonestAccounting(res);
      expect(
        res.pipePointCount,
        greaterThan(pipeVerts ~/ 2),
        reason: 'the pipe must still be marked in a cloud this size',
      );
      final grounds = res.objects.where((o) => o.cls == VectorClass.ground);
      expect(grounds, isNotEmpty);
      final groundInliers = grounds.fold(0, (s, o) => s + o.inlierCount);
      expect(
        groundInliers,
        greaterThan((groundVerts * 0.8).round()),
        reason: 'the wide floor survives the detection',
      );
    });
  });

  group('normals estimated from positions', () {
    // The live fitter builds its MeshData with `indices: Uint32List(0)`
    // (live_fit.dart) and no channel normals, so its fits MUST take the
    // estimate-from-positions path. The bare run below carries no
    // triangles for exactly that reason; an indexed run (normals derived
    // from triangles) is kept as a second case. Both must fit the same
    // planes as the identical mesh with exact per-vertex channel normals:
    // estimation is not a downgrade.
    test('positions-only mesh fits the same planes as channel normals', () {
      final b = Builder();
      groundPatch(b, x0: 0, z0: 0, sizeX: 3, sizeZ: 3, step: 0.05);
      final groundVerts = b.vertexCount;
      b.grid(
        origin: [0, 0, 0], // wall x = 0
        uAxis: [0, 0.05, 0],
        vAxis: [0, 0, 0.05],
        stepsU: 60,
        stepsV: 60,
      );
      final wallVerts = b.vertexCount - groundVerts;

      final bare = b.mesh(indices: Uint32List(0));
      expect(bare.hasNormals, isFalse);
      expect(bare.triangleCount, 0);
      final rBare = fitPlanes(bare, const [], scanId: 'normals-bare');

      final rIndexed =
          fitPlanes(b.mesh(), const [], scanId: 'normals-indexed');

      // Exact channel normals: (0, ±1, 0) on the ground, (±1, 0, 0) on
      // the wall. Sign is irrelevant to the fit's normal gate.
      final nrm = Float32List(b.vertexCount * 3);
      for (var v = 0; v < b.vertexCount; v++) {
        final y = bare.positions[v * 3 + 1];
        nrm[v * 3 + 1] = y <= 0.005 ? 1.0 : 0.0;
        nrm[v * 3] = y <= 0.005 ? 0.0 : 1.0;
      }
      final rNrm =
          fitPlanes(b.mesh(normals: nrm), const [], scanId: 'normals-channel');

      int countClass(PlaneFitResult r, VectorClass c) =>
          r.objects.where((o) => o.cls == c).fold(
                0,
                (s, o) => s + o.inlierCount,
              );
      for (final (label, r) in [('positions-only', rBare), ('indexed', rIndexed)]) {
        expect(
          countClass(r, VectorClass.ground),
          greaterThan((groundVerts * 0.9).round()),
          reason: '$label run must claim the ground',
        );
        expect(
          countClass(r, VectorClass.wall),
          greaterThan((wallVerts * 0.9).round()),
          reason: '$label run must claim the wall',
        );
        // Estimation quality: at least 95% of what the channel-normals
        // run claims, per class.
        expect(
          countClass(r, VectorClass.ground),
          greaterThanOrEqualTo(
            (countClass(rNrm, VectorClass.ground) * 0.95).round(),
          ),
        );
        expect(
          countClass(r, VectorClass.wall),
          greaterThanOrEqualTo(
            (countClass(rNrm, VectorClass.wall) * 0.95).round(),
          ),
        );
        expectHonestAccounting(r);
      }
    });
  });

  group('large plane fully claimed', () {
    // A wide flat floor (12 × 12 m, 24 000+ vertices) and a smaller
    // drift-tilted ground patch 0.8 m above it, tilted 2° — both normals
    // land in the SAME histogram bin. Pre-fix, the bin-mean normal (the
    // tilted surface's tilt) poisoned the flat floor's offsets and the
    // distance band kept only a central stripe (measured deep-wide:
    // 28% claimed). The offset-cluster fix seeds each surface with its
    // own mean normal.
    test('wide flat floor sharing a bin keeps ≥90% claimed', () {
      final b = Builder();
      const step = 0.1;
      groundPatch(b, x0: 0, z0: 0, sizeX: 12, sizeZ: 12, step: step);
      final floorVerts = b.vertexCount;
      final tilt = math.tan(2 * math.pi / 180);
      b.grid(
        origin: [4, 0.8, 4],
        uAxis: [step, 0, 0],
        vAxis: [0, step * tilt, step],
        stepsU: 20,
        stepsV: 20,
      );
      final patchVerts = b.vertexCount - floorVerts;

      final r = fitPlanes(b.mesh(), const [], scanId: 'wide-floor');

      expectHonestAccounting(r);
      final floors = r.objects
          .where((o) => o.cls == VectorClass.ground && o.inlierCount >= 1000);
      expect(
        floors,
        hasLength(1),
        reason: 'the wide floor fits as one '
            'object; the tilted patch is a separate small surface',
      );
      final floor = floors.single;
      expect(
        floor.inlierCount,
        greaterThan((floorVerts * 0.9).round()),
        reason: 'the bin-sharing tilted patch must not strip the wide '
            'floor down to a central band',
      );
      // The floor's own seed normal, not the bin mean: near-exact +y.
      expect(floor.normal.y.abs(), greaterThan(0.995));
      final patchClaimed = r.objects.fold(0, (s, o) => s + o.inlierCount);
      expect(
        patchClaimed,
        greaterThan(((floorVerts + patchVerts) * 0.9).round()),
        reason: 'the tilted patch is claimed too',
      );
    });
  });

  group('statistical outlier removal', () {
    // A sparse grid plane (0.05 m spacing = 400 pts/m², the low end of
    // the measured 400–1500 pts/m² band) plus 200 isolated noise points
    // scattered above it (fixed seed). The fence must remove the scatter
    // and keep the sparse surface's points.
    test('outliers removed, sparse surface kept intact', () {
      final b = Builder();
      groundPatch(b, x0: 0, z0: 0, sizeX: 3, sizeZ: 3, step: 0.05);
      final gridVerts = b.vertexCount;
      final rng = math.Random(42);
      for (var k = 0; k < 200; k++) {
        b.point(
          -0.5 + 4.0 * rng.nextDouble(),
          0.3 + 1.2 * rng.nextDouble(),
          -0.5 + 4.0 * rng.nextDouble(),
        );
      }
      final scattered = b.vertexCount - gridVerts;

      final r = fitPlanes(b.mesh(), const [], scanId: 'outlier-removal');

      expectHonestAccounting(r);
      expect(
        r.removedOutlierCount,
        greaterThan(scattered ~/ 2),
        reason: 'most isolated noise points sit above the fence',
      );
      expect(
        r.removedOutlierCount,
        lessThan(scattered),
        reason: 'the fence must not claim grid points it did not '
            'remove — counted honestly either way',
      );
      final grounds = r.objects.where((o) => o.cls == VectorClass.ground);
      expect(grounds, hasLength(1));
      expect(
        grounds.single.inlierCount,
        greaterThan((gridVerts * 0.95).round()),
        reason: 'a 400 pts/m² surface must survive unthinned',
      );
      expect(r.pipePointCount, 0);
    });

    // The fence's mean, σ and median must read REAL neighbour distances
    // only. With isolated scatter present, the old fence fed the 1e6
    // isolation sentinels into the population: three scattered points
    // were enough to drag the fence past 300 m and let a tight noise
    // cluster survive every threshold. The cluster below hangs inside
    // the fence grid's block reach — the floor enters its neighbour
    // count — yet its mean neighbour distance (≈ 0.12 m, measured
    // against the real fence ≈ 0.085 m) sits far above it. Its points
    // have neighbours (each other), so no isolation verdict catches
    // them; only the real fence does.
    test('tight noise cluster removed beside isolated scatter', () {
      final b = Builder();
      groundPatch(b, x0: 0, z0: 0, sizeX: 3, sizeZ: 3, step: 0.03);
      final gridVerts = b.vertexCount;
      final rng = math.Random(7);
      const scattered = 20;
      for (var k = 0; k < scattered; k++) {
        b.point(
          -0.5 + 4.0 * rng.nextDouble(),
          0.4 + 0.8 * rng.nextDouble(),
          -0.5 + 4.0 * rng.nextDouble(),
        );
      }
      // The cluster: three points 3 cm across, hanging 14 cm above the
      // floor — no triangle, but a neighbour each.
      const cluster = [
        [1.5, 0.14, 1.5],
        [1.53, 0.14, 1.5],
        [1.5, 0.14, 1.53],
      ];
      for (final p in cluster) {
        b.point(p[0], p[1], p[2]);
      }

      final r = fitPlanes(b.mesh(), const [], scanId: 'noise-cluster');

      expectHonestAccounting(r);
      expect(
        r.removedOutlierCount,
        greaterThanOrEqualTo(scattered + cluster.length),
        reason: 'the isolated scatter AND the tight cluster must sit '
            'above the fence — the cluster is the case the '
            'sentinel-inflated fence let through',
      );
      final grounds = r.objects.where((o) => o.cls == VectorClass.ground);
      expect(grounds, hasLength(1));
      expect(
        grounds.single.inlierCount,
        greaterThan((gridVerts * 0.95).round()),
        reason: 'the grid surface survives unthinned',
      );
    });

    // Wherever the fence is real it has no triangle connectivity to
    // vouch for a vertex, so a sparse REAL surface beside a dense one
    // must survive it: the wall's neighbour distances are the cloud's
    // tail, and only the median floor (the dense surface's own spacing)
    // keeps the fence low enough to catch junk yet clear of the wall.
    test('positions-only: sparse wall beside dense floor keeps its points',
        () {
      final b = Builder();
      groundPatch(b, x0: 0, z0: 0, sizeX: 3, sizeZ: 3, step: 0.03);
      final floorVerts = b.vertexCount;
      b.grid(
        origin: [3, 0, 0], // wall x = 3, 400 pts/m²
        uAxis: [0, 0.05, 0],
        vAxis: [0, 0, 0.05],
        stepsU: 40,
        stepsV: 40,
      );
      final wallVerts = b.vertexCount - floorVerts;

      final m = b.mesh(indices: Uint32List(0));
      expect(m.triangleCount, 0);
      final r = fitPlanes(m, const [], scanId: 'sparse-wall-pos');

      expectHonestAccounting(r);
      final walls = r.objects.where((o) => o.cls == VectorClass.wall);
      expect(walls, hasLength(1));
      expect(
        walls.single.inlierCount,
        greaterThan((wallVerts * 0.9).round()),
        reason: 'the fence must not thin the sparse surface',
      );
      final grounds = r.objects.where((o) => o.cls == VectorClass.ground);
      expect(grounds, hasLength(1));
      expect(
        grounds.single.inlierCount,
        greaterThan((floorVerts * 0.95).round()),
      );
    });

    // No real neighbour distance anywhere (a grid spaced several cells
    // apart is one point per cell) leaves the fence without a population.
    // It must ABSTAIN, not mask the cloud wholesale: the live fitter's
    // positions-only snapshots look exactly like this and still have to
    // fit. 23×23 = 529 points — past the 500-point gate, so the fence
    // actually runs.
    test('positions-only: an all-isolated cloud is not masked wholesale',
        () {
      final b = Builder();
      b.grid(
        origin: [0, 0, 0],
        uAxis: [0.2, 0, 0], // 0.2 m step >> 0.09 m cell: one point per cell
        vAxis: [0, 0, 0.2],
        stepsU: 22,
        stepsV: 22,
      );
      final r = fitPlanes(
        b.mesh(indices: Uint32List(0)),
        const [],
        scanId: 'all-isolated',
      );

      expect(r.removedOutlierCount, 0);
      expectHonestAccounting(r);
    });
  });
}
