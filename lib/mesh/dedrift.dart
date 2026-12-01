import 'dart:math' as math;
import 'dart:typed_data';

import '../model/scan.dart';

/// dedrift — detect and fix the "two toilets" problem.
///
/// Handheld LiDAR loses tracking on shiny / feature-poor surfaces (mirrors, glossy
/// tile, blank walls — bathrooms are the worst) and lays a SECOND copy of the same
/// surface slightly offset. The result is duplicated fixtures, doubled tables,
/// merged bunk beds. On a real condo scan we measured ~3× more geometry than the
/// space can hold — the tell-tale of drift-doubling.
///
/// Two tools:
///   • [overlapRatio] — a metric: vertices ÷ occupied voxels. ~1.0 for a clean
///     single shell; >~1.4 means overlapping/doubled geometry.
///   • [merge] — collapse near-duplicate geometry: bin verts into a drift-scale
///     grid and average each cell to ONE vertex (colours averaged too), fusing the
///     offset copies into a single surface. Honest: this removes duplication, it
///     does not invent detail; small real features within a cell are merged, so the
///     cell size is a deliberate trade (default 4 cm ≈ the drift offset we saw).
///
/// Pure Dart, isolate-friendly, no platform. Complements MeshOptimizer.weld (which
/// only merges COINCIDENT verts); de-drift merges verts that are NEAR but offset
/// across separate shells — a different failure weld can't touch.
class DeDrift {
  /// vertices ÷ occupied voxels at [voxel] size. A cheap duplication signal.
  static double overlapRatio(MeshData m, {double voxel = 0.05}) {
    if (m.isEmpty) return 0;
    final occupied = <int>{};
    final (min, _) = m.bounds();
    final inv = 1.0 / voxel;
    for (var v = 0; v < m.vertexCount; v++) {
      final ix = ((m.positions[v * 3] - min.x) * inv).floor();
      final iy = ((m.positions[v * 3 + 1] - min.y) * inv).floor();
      final iz = ((m.positions[v * 3 + 2] - min.z) * inv).floor();
      occupied.add((ix & 0x1FFFFF) | ((iy & 0x1FFFFF) << 21) | ((iz & 0x1FFFFF) << 42));
    }
    return m.vertexCount / math.max(1, occupied.length);
  }

  /// True when the mesh looks drift-doubled (worth offering the user a fix).
  static bool looksDoubled(MeshData m, {double threshold = 1.4}) =>
      overlapRatio(m) >= threshold;

  /// Collapse near-duplicate geometry into one surface. [cell] is the merge scale
  /// (metres) — bigger merges more aggressively (removes more doubling but more
  /// detail). Returns a new mesh; colours are cell-averaged so texture survives.
  static MeshData merge(MeshData m, {double cell = 0.04}) {
    if (m.isEmpty) return m;
    final (min, max) = m.bounds();
    final size = max - min;
    final maxDim = math.max(size.x, math.max(size.y, size.z));
    if (maxDim <= 0 || cell <= 0) return m;
    final inv = 1.0 / cell;

    int key(double x, double y, double z) {
      final ix = ((x - min.x) * inv).floor();
      final iy = ((y - min.y) * inv).floor();
      final iz = ((z - min.z) * inv).floor();
      return (ix & 0x1FFFFF) | ((iy & 0x1FFFFF) << 21) | ((iz & 0x1FFFFF) << 42);
    }

    // accumulate a single averaged vertex per cell (position + colour)
    final acc = <int, _Acc>{};
    for (var v = 0; v < m.vertexCount; v++) {
      final x = m.positions[v * 3], y = m.positions[v * 3 + 1], z = m.positions[v * 3 + 2];
      final a = acc.putIfAbsent(key(x, y, z), () => _Acc());
      a.n++; a.x += x; a.y += y; a.z += z;
      if (m.hasColors) {
        a.r += m.colors[v * 4]; a.g += m.colors[v * 4 + 1]; a.b += m.colors[v * 4 + 2];
      }
    }

    // assign new indices + build reduced buffers
    final cellIndex = <int, int>{};
    final newPos = <double>[];
    final newCol = <int>[];
    var ni = 0;
    for (final e in acc.entries) {
      cellIndex[e.key] = ni++;
      final a = e.value;
      newPos..add(a.x / a.n)..add(a.y / a.n)..add(a.z / a.n);
      if (m.hasColors) {
        newCol..add((a.r / a.n).round())..add((a.g / a.n).round())..add((a.b / a.n).round())..add(255);
      }
    }

    // remap triangles, dropping any that collapse within a cell
    final newIdx = <int>[];
    for (var t = 0; t < m.indices.length; t += 3) {
      final ia = cellIndex[key(m.positions[m.indices[t] * 3], m.positions[m.indices[t] * 3 + 1], m.positions[m.indices[t] * 3 + 2])]!;
      final ib = cellIndex[key(m.positions[m.indices[t + 1] * 3], m.positions[m.indices[t + 1] * 3 + 1], m.positions[m.indices[t + 1] * 3 + 2])]!;
      final ic = cellIndex[key(m.positions[m.indices[t + 2] * 3], m.positions[m.indices[t + 2] * 3 + 1], m.positions[m.indices[t + 2] * 3 + 2])]!;
      if (ia != ib && ib != ic && ia != ic) newIdx..add(ia)..add(ib)..add(ic);
    }

    return MeshData(
      positions: Float32List.fromList(newPos),
      indices: Uint32List.fromList(newIdx),
      colors: m.hasColors ? Uint8List.fromList(newCol) : null,
    );
  }

  /// The honest report the UI shows: how doubled, and what a merge would do.
  ///
  /// Density-normalized: [overlapRatio] alone is verts-per-voxel, which reads
  /// high on ANY dense mesh (a 5 cm voxel holds dozens of TSDF verts whether
  /// or not anything is doubled). So the ratio is compared against the
  /// single-shell expectation for the mesh's own vertex spacing, estimated
  /// from triangle area: s = sqrt(A / verts). Area and vertex count scale
  /// TOGETHER when copies are added, so s is drift-invariant — a doubled mesh
  /// estimates the same spacing as a clean one. factor = ratio / expected;
  /// >1.4 means 40%+ more verts-per-voxel than one surface at this density
  /// can produce.
  static DriftReport analyze(MeshData m) {
    if (m.isEmpty || m.triangleCount == 0) {
      return DriftReport(overlapRatio: 0, expected: 1, factor: 0, vertexCount: m.vertexCount);
    }
    final s = _spacing(m);
    final voxel = (3.0 * s).clamp(0.02, 0.08);
    final ratio = overlapRatio(m, voxel: voxel);
    // verts-per-occupied-voxel a SINGLE surface of spacing s produces in a
    // voxel of side v. For v <= s a lattice surface puts ~1 vert per voxel;
    // for v > s it fills ~ (v/s)² of the voxel face.
    final expected = math.max(1.0, math.pow(voxel / s, 2).toDouble());
    final factor = ratio / expected;
    return DriftReport(
      overlapRatio: ratio,
      expected: expected,
      factor: factor,
      vertexCount: m.vertexCount,
      suggestedCell: (2.0 * s).clamp(0.02, 0.05),
    );
  }

  /// Median surface spacing estimate: s = sqrt(area / verts). Cheap O(tris),
  /// isolate-safe, and duplication-invariant (both terms scale together).
  static double _spacing(MeshData m) {
    var area = 0.0;
    for (var t = 0; t + 2 < m.indices.length; t += 3) {
      final ia = m.indices[t] * 3, ib = m.indices[t + 1] * 3, ic = m.indices[t + 2] * 3;
      final ax = m.positions[ib] - m.positions[ia];
      final ay = m.positions[ib + 1] - m.positions[ia + 1];
      final az = m.positions[ib + 2] - m.positions[ia + 2];
      final bx = m.positions[ic] - m.positions[ia];
      final by = m.positions[ic + 1] - m.positions[ia + 1];
      final bz = m.positions[ic + 2] - m.positions[ia + 2];
      // cross product / 2
      final cx = ay * bz - az * by;
      final cy = az * bx - ax * bz;
      final cz = ax * by - ay * bx;
      area += math.sqrt(cx * cx + cy * cy + cz * cz) * 0.5;
    }
    final verts = math.max(1, m.vertexCount);
    return math.sqrt(area / verts);
  }
}

class DriftReport {
  DriftReport({
    required this.overlapRatio,
    this.expected = 1.0,
    required this.factor,
    required this.vertexCount,
    this.suggestedCell = 0.04,
  });
  final double overlapRatio;

  /// verts-per-voxel a single surface of this mesh's spacing would produce.
  final double expected;

  /// overlapRatio ÷ expected — the duplication signal. ~1.0 clean, ≥1.4 doubled.
  final double factor;
  final int vertexCount;

  /// merge cell size matched to this mesh's spacing (for callers that fix it).
  final double suggestedCell;

  bool get doubled => factor >= 1.4;

  String get summary => doubled
      ? 'This scan looks drift-doubled (${factor.toStringAsFixed(1)}× the overlap '
          'a single surface shows) — likely duplicate copies from tracking loss '
          'on shiny/blank surfaces. Merging will fuse them into one surface.'
      : 'No significant duplication (${factor.toStringAsFixed(1)}× expected overlap).';
}

class _Acc {
  int n = 0;
  double x = 0, y = 0, z = 0;
  int r = 0, g = 0, b = 0;
}
