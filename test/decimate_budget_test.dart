import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:structura/model/scan.dart';
import 'package:structura/mesh/optimize.dart';

/// Regression tests for the decimation triangle budget on DENSE thin shells.
///
/// v0.15.9 shipped a decimate whose cell-size floor (maxDim/1000, forced by a
/// 10-bit cluster key) turned the whole cell-size search into a SINGLE sample
/// whenever stray far geometry inflated the bounding box: a 1.05M-triangle
/// room scan collapsed to 10k triangles / 5k points (0.9% of its points) —
/// see DECISIONS R26. These tests pin the contract: an over-budget mesh is
/// reduced only as far as needed to be just under the budget, the search is
/// deterministic, and the result is never above the budget.
///
/// The shell builders mirror what the real record says a LiDAR scan looks
/// like: 1,069,866 triangles / 580,972 vertices = 1.84 triangles per vertex —
/// NOT a clean manifold shell ratio of 2 — and 3,307 components. That shape is
/// a soup of ~0.8 m patch grids of 24×24 quads (1152 tris / 625 verts =
/// 1.843 per vertex) plus thousands of tiny speckle islands, which is what
/// [_patchSoup] builds.

/// A shared-vertex thin-shell room (floor + ceiling + 4 walls), 12·quads²
/// triangles, ~6·(quads+1)² vertices. [quads] is the per-edge grid resolution.
MeshData _shellRoom({required int quads, double jitter = 0.001, int seed = 1}) {
  const w = 13.8, h = 4.0, d = 13.3; // the real scan's room
  final rng = math.Random(seed);
  final positions = <double>[];
  final indices = <int>[];

  // one subdivided face; verts shared within the face (per-corner keyed jitter)
  void face(
      List<double> o, List<double> u, List<double> v, double lu, double lv,) {
    final grid = <String, int>{};
    int at(int i, int j) => grid.putIfAbsent('$i:$j', () {
          final jx = (rng.nextDouble() * 2 - 1) * jitter;
          final jy = (rng.nextDouble() * 2 - 1) * jitter;
          final jz = (rng.nextDouble() * 2 - 1) * jitter;
          positions
            ..add(o[0] + u[0] * lu * i / quads + v[0] * lv * j / quads + jx)
            ..add(o[1] + u[1] * lu * i / quads + v[1] * lv * j / quads + jy)
            ..add(o[2] + u[2] * lu * i / quads + v[2] * lv * j / quads + jz);
          return positions.length ~/ 3 - 1;
        });
    for (var i = 0; i < quads; i++) {
      for (var j = 0; j < quads; j++) {
        indices
          ..add(at(i, j))
          ..add(at(i + 1, j))
          ..add(at(i + 1, j + 1));
        indices
          ..add(at(i, j))
          ..add(at(i + 1, j + 1))
          ..add(at(i, j + 1));
      }
    }
  }

  face([0, 0, 0], [1, 0, 0], [0, 0, 1], w, d); // floor
  face([0, h, 0], [1, 0, 0], [0, 0, 1], w, d); // ceiling
  face([0, 0, 0], [0, 0, 1], [0, 1, 0], d, h); // wall x=0
  face([w, 0, 0], [0, 0, 1], [0, 1, 0], d, h); // wall x=w
  face([0, 0, 0], [1, 0, 0], [0, 1, 0], w, h); // wall z=0
  face([0, 0, d], [1, 0, 0], [0, 1, 0], w, h); // wall z=d

  return MeshData(
    positions: Float32List.fromList(positions),
    indices: Uint32List.fromList(indices),
  );
}

/// A fragmented thin-shell room at the real scan's shape: ~0.8 m patch grids
/// of 24×24 quads (the 1.84 triangles/vertex ratio), speckle islands, and —
/// the regression trigger — small TRIANGLED far-junk clusters (≥30 tris each,
/// so the LiDAR island cull keeps them) that inflate the bounding box.
MeshData _patchSoup({required bool withFarJunk}) {
  const w = 13.8, h = 4.0, d = 13.3;
  const spacing = 0.034; // ~3.4 cm vertex spacing, like the real scan
  const patchQuads = 24; // 24×24 quads/patch → 1152 tris / 625 verts = 1.84
  final rng = math.Random(7);
  final positions = <double>[];
  final indices = <int>[];

  void patch(List<double> o, List<double> du, List<double> dv) {
    final grid = <String, int>{};
    int at(int i, int j) => grid.putIfAbsent('$i:$j', () {
          positions
            ..add(o[0] + du[0] * i + dv[0] * j)
            ..add(o[1] + du[1] * i + dv[1] * j)
            ..add(o[2] + du[2] * i + dv[2] * j);
          return positions.length ~/ 3 - 1;
        });
    for (var i = 0; i < patchQuads; i++) {
      for (var j = 0; j < patchQuads; j++) {
        indices
          ..add(at(i, j))
          ..add(at(i + 1, j))
          ..add(at(i + 1, j + 1));
        indices
          ..add(at(i, j))
          ..add(at(i + 1, j + 1))
          ..add(at(i, j + 1));
      }
    }
  }

  void face(
      List<double> origin, List<double> u, List<double> v, double lu,
      double lv,) {
    final cols = (lu / (patchQuads * spacing)).round().clamp(1, 1000);
    final rows = (lv / (patchQuads * spacing)).round().clamp(1, 1000);
    final su = lu / cols, sv = lv / rows;
    for (var pi = 0; pi < cols; pi++) {
      for (var pj = 0; pj < rows; pj++) {
        patch(
          [
            origin[0] + u[0] * pi * su + v[0] * pj * sv,
            origin[1] + u[1] * pi * su + v[1] * pj * sv,
            origin[2] + u[2] * pi * su + v[2] * pj * sv,
          ],
          [
            u[0] * su / patchQuads,
            u[1] * su / patchQuads,
            u[2] * su / patchQuads,
          ],
          [
            v[0] * sv / patchQuads,
            v[1] * sv / patchQuads,
            v[2] * sv / patchQuads,
          ],
        );
      }
    }
  }

  face([0, 0, 0], [1, 0, 0], [0, 0, 1], w, d); // floor
  face([0, h, 0], [1, 0, 0], [0, 0, 1], w, d); // ceiling
  face([0, 0, 0], [0, 0, 1], [0, 1, 0], d, h); // wall x=0
  face([w, 0, 0], [0, 0, 1], [0, 1, 0], d, h); // wall x=w
  face([0, 0, 0], [1, 0, 0], [0, 1, 0], w, h); // wall z=0
  face([0, 0, d], [1, 0, 0], [0, 1, 0], w, h); // wall z=d

  // ~2,400 speckle islands, 1-2 triangles each (real record: 15,937 dropped)
  for (var s = 0; s < 2400; s++) {
    final cx = rng.nextDouble() * w,
        cy = rng.nextDouble() * h,
        cz = rng.nextDouble() * d;
    final b = positions.length ~/ 3;
    final e = 0.02 + rng.nextDouble() * 0.03;
    positions
      ..add(cx)
      ..add(cy)
      ..add(cz)
      ..add(cx + e)
      ..add(cy)
      ..add(cz)
      ..add(cx)
      ..add(cy + e)
      ..add(cz);
    indices
      ..add(b)
      ..add(b + 1)
      ..add(b + 2);
    if (s.isEven) {
      positions
        ..add(cx + e)
        ..add(cy + e)
        ..add(cz);
      indices
        ..add(b)
        ..add(b + 2)
        ..add(b + 3);
    }
  }

  if (withFarJunk) {
    // small far clusters — 32 tris each, above the LiDAR island threshold
    const junkCenters = [
      [320.0, 40.0, 120.0],
      [-280.0, 20.0, 90.0],
      [60.0, 50.0, 590.0],
      [-50.0, 10.0, -300.0],
    ];
    for (final c in junkCenters) {
      final b = positions.length ~/ 3;
      const n = 4; // 4×4 quads = 32 tris
      for (var i = 0; i <= n; i++) {
        for (var j = 0; j <= n; j++) {
          positions
            ..add(c[0] + i * 0.03)
            ..add(c[1] + j * 0.03)
            ..add(c[2]);
        }
      }
      int at(int i, int j) => b + i * (n + 1) + j;
      for (var i = 0; i < n; i++) {
        for (var j = 0; j < n; j++) {
          indices
            ..add(at(i, j))
            ..add(at(i + 1, j))
            ..add(at(i + 1, j + 1));
          indices
            ..add(at(i, j))
            ..add(at(i + 1, j + 1))
            ..add(at(i, j + 1));
        }
      }
    }
  }

  return MeshData(
    positions: Float32List.fromList(positions),
    indices: Uint32List.fromList(indices),
  );
}

void main() {
  // The exact stage sequence ScanProcessor._runProcess runs for a LiDAR scan
  // (weld ε=1.5mm, islands ≥30 tris, budget 200,000), returning the saved mesh.
  MeshData lidarPipeline(MeshData raw) {
    var m = MeshOptimizer.weld(raw, epsilon: 0.0015);
    m = MeshOptimizer.removeSmallIslands(m, minTriangles: 30);
    if (m.triangleCount > 200000) {
      m = MeshOptimizer.decimate(m, targetRatio: 200000 / m.triangleCount);
    }
    return m;
  }

  void expectUnderBudget(MeshData out, int budget, {required String label}) {
    expect(
      out.triangleCount,
      lessThanOrEqualTo(budget),
      reason:
          '$label: output ${out.triangleCount} tris exceeds the $budget budget',
    );
  }

  test('dense shell ~240k triangles → just under a 120k budget', () {
    final m = _shellRoom(quads: 140); // 12·140² = 235,200 tris
    expect(m.triangleCount, 235200);
    final sw = Stopwatch()..start();
    final out =
        MeshOptimizer.decimate(m, targetRatio: 120000 / m.triangleCount);
    sw.stop();
    expectUnderBudget(out, 120000, label: '240k shell');
    expect(
      out.triangleCount,
      greaterThanOrEqualTo(108000), // ≥90% of budget
      reason: 'decimation must not overshoot far below the budget',
    );
    expect(
      out.vertexCount,
      greaterThanOrEqualTo(m.vertexCount ~/ 4),
      reason: 'a ~2× reduction must keep a large share of the points',
    );
    // ignore: avoid_print
    print('240k shell: in ${m.vertexCount}v/${m.triangleCount}t → '
        '${out.vertexCount}v/${out.triangleCount}t in ${sw.elapsedMilliseconds} ms');
  });

  test('dense shell ~600k triangles → just under the 200k LiDAR budget', () {
    final m = _shellRoom(quads: 224); // 12·224² = 602,112 tris
    expect(m.triangleCount, 602112);
    final sw = Stopwatch()..start();
    final out =
        MeshOptimizer.decimate(m, targetRatio: 200000 / m.triangleCount);
    sw.stop();
    expectUnderBudget(out, 200000, label: '600k shell');
    expect(
      out.triangleCount,
      greaterThanOrEqualTo(180000),
      reason: 'decimation must not overshoot far below the budget',
    );
    expect(
      out.vertexCount,
      greaterThanOrEqualTo(m.vertexCount ~/ 5),
      reason: 'a ~3× reduction must keep a large share of the points',
    );
    // ignore: avoid_print
    print('600k shell: in ${m.vertexCount}v/${m.triangleCount}t → '
        '${out.vertexCount}v/${out.triangleCount}t in ${sw.elapsedMilliseconds} ms');
  });

  test(
      'real scan shape: ~1.1M-triangle patch soup (1.84 tris/vertex, 3.3k '
      'components) with far junk → 200k budget keeps the room', () {
    final raw = _patchSoup(withFarJunk: true);
    expect(raw.triangleCount, greaterThan(1000000));
    expect(
      raw.triangleCount / raw.vertexCount,
      closeTo(1.84, 0.15),
      reason: 'the real record shows 1.84 triangles per vertex',
    );
    final sw = Stopwatch()..start();
    final out = lidarPipeline(raw);
    sw.stop();
    // The v0.15.9 failure: this exact shape collapsed to ~0.1-1% of points.
    expectUnderBudget(out, 200000, label: '1.1M patch soup');
    expect(
      out.triangleCount,
      greaterThanOrEqualTo(180000),
      reason:
          'a 1.05M-triangle room must land just under 200k, not at 1% of it',
    );
    expect(
      out.vertexCount,
      greaterThan(20000),
      reason: 'the room surface must keep its points, not 5k of them',
    );
    // ignore: avoid_print
    print('1.1M patch soup: raw ${raw.vertexCount}v/${raw.triangleCount}t → '
        '${out.vertexCount}v/${out.triangleCount}t in ${sw.elapsedMilliseconds} ms');
  });

  test('far junk inflating the bounding box can no longer collapse the search',
      () {
    // Same soup WITHOUT far junk decimates to ~200k; WITH far junk v0.15.9
    // returned 735 points / 1,456 tris (0.14%). Both must land near the budget.
    final clean = lidarPipeline(_patchSoup(withFarJunk: false));
    expectUnderBudget(clean, 200000, label: 'soup without far junk');
    expect(clean.triangleCount, greaterThan(150000));
    final junky = lidarPipeline(_patchSoup(withFarJunk: true));
    expectUnderBudget(junky, 200000, label: 'soup with far junk');
    // within 25% of the clean outcome — the junk adds only a few triangles
    expect(
      junky.triangleCount,
      greaterThanOrEqualTo(clean.triangleCount * 3 ~/ 4),
      reason: 'far junk must not change the outcome by orders of magnitude',
    );
  });

  test('coarse search endpoint cannot return an over-budget fallback', () {
    // Every triangle is non-degenerate at the old maxDim/2 endpoint, so no
    // under-budget sample existed and `best ?? result` returned all 300k.
    final indices = Uint32List(300000 * 3);
    for (var t = 0; t < 300000; t++) {
      indices[t * 3] = 0;
      indices[t * 3 + 1] = 1;
      indices[t * 3 + 2] = 2;
    }
    final m = MeshData(
      positions: Float32List.fromList([0, 0, 0, 1, 0, 0, 0, 1, 0]),
      indices: indices,
    );
    final out = MeshOptimizer.decimate(m, targetRatio: 200000 / 300000);
    expectUnderBudget(out, 200000, label: 'coarse endpoint fallback');
  });

  test('coincident degenerate input cannot bypass the triangle budget', () {
    final indices = Uint32List(250000 * 3);
    for (var t = 0; t < 250000; t++) {
      indices[t * 3] = 0;
      indices[t * 3 + 1] = 1;
      indices[t * 3 + 2] = 2;
    }
    final m = MeshData(
      positions: Float32List(9), // three distinct indices, one coincident point
      indices: indices,
    );
    final out = MeshOptimizer.decimate(m, targetRatio: 200000 / 250000);
    expectUnderBudget(out, 200000, label: 'coincident degenerate mesh');
    expect(out.triangleCount, 0);
  });

  test('under-budget mesh is returned unchanged', () {
    final m = _shellRoom(quads: 30, jitter: 0.0, seed: 3); // 10,800 tris
    final out = MeshOptimizer.decimate(m, targetRatio: 20000 / m.triangleCount);
    expect(
      identical(out, m),
      isTrue,
      reason: 'ratio ≥ 1 → no decimation at all',
    );
    expect(out.triangleCount, m.triangleCount);
  });

  test('decimation is deterministic', () {
    final m = _shellRoom(quads: 100, seed: 5); // 120,000 tris
    final a = MeshOptimizer.decimate(m, targetRatio: 60000 / m.triangleCount);
    final b = MeshOptimizer.decimate(m, targetRatio: 60000 / m.triangleCount);
    expectUnderBudget(a, 60000, label: 'determinism run A');
    expect(a.triangleCount, b.triangleCount);
    expect(a.vertexCount, b.vertexCount);
    expect(a.positions, b.positions);
    expect(a.indices, b.indices);
  });
}
