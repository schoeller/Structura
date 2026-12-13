import 'dart:math' as math;
import 'dart:typed_data';

import 'package:vector_math/vector_math_64.dart';

import '../model/scan.dart';

/// On-device mesh cleanup + reduction. The "optimized data" half of Structura:
/// raw depth fusion is dense and noisy; these make it small, watertight-ish, and
/// pleasant to hand to another tool.
///
/// All ops are pure (return a new [MeshData]); nothing here touches the platform.
class MeshOptimizer {
  /// Weld vertices that share a position within [epsilon] metres, rewriting the
  /// index buffer. Depth fusion emits many near-duplicate verts along chunk
  /// seams; welding them is the cheapest big win and a prerequisite for good
  /// decimation. Default 1mm.
  ///
  /// The spatial hash is searched over the 3×3×3 CELL NEIGHBOURHOOD of each
  /// vertex: two verts within epsilon can sit in adjacent cells (epsilon-sized
  /// cells, rounded keys), and the shipped same-cell-only search silently
  /// missed every merge across a cell boundary.
  static MeshData weld(MeshData m, {double epsilon = 0.001}) {
    if (m.isEmpty) return m;
    final inv = 1.0 / epsilon;
    final buckets = <int, List<int>>{}; // spatial-hash key → candidate indices
    final remap = Int32List(m.vertexCount); // old index → new index
    final newPos = <double>[];
    final newCol = <int>[];
    final hasColors = m.hasColors;

    int hashCells(int ix, int iy, int iz) =>
        (ix * 73856093) ^ (iy * 19349663) ^ (iz * 83492791);

    int hash(double x, double y, double z) {
      final ix = (x * inv).round();
      final iy = (y * inv).round();
      final iz = (z * inv).round();
      // 3D → 1D hash (large primes). XOR collisions between distant cells are
      // possible — candidates are distance-checked below before merging.
      return hashCells(ix, iy, iz);
    }

    double d2(int a, double x, double y, double z) {
      final dx = newPos[a * 3] - x, dy = newPos[a * 3 + 1] - y, dz = newPos[a * 3 + 2] - z;
      return dx * dx + dy * dy + dz * dz;
    }

    for (var v = 0; v < m.vertexCount; v++) {
      final x = m.positions[v * 3];
      final y = m.positions[v * 3 + 1];
      final z = m.positions[v * 3 + 2];
      final cx = (x * inv).round();
      final cy = (y * inv).round();
      final cz = (z * inv).round();
      final eps2 = epsilon * epsilon;
      int? found;
      // nearest-cell-first ordering: (0,0,0), then ring distance outward, so
      // when several candidates are within epsilon the closest cell wins —
      // deterministic and the best merge target.
      for (var ring = 0; ring <= 1 && found == null; ring++) {
        for (var dx = -ring; dx <= ring && found == null; dx++) {
          for (var dy = -ring; dy <= ring && found == null; dy++) {
            for (var dz = -ring; dz <= ring && found == null; dz++) {
              // only the shell of this ring (interior cells were searched at
              // ring−1)
              if (ring > 0 &&
                  dx.abs() != ring && dy.abs() != ring && dz.abs() != ring) {
                continue;
              }
              final bucket = buckets[hashCells(cx + dx, cy + dy, cz + dz)];
              if (bucket == null) continue;
              for (final cand in bucket) {
                if (d2(cand, x, y, z) <= eps2) { found = cand; break; }
              }
            }
          }
        }
      }
      if (found == null) {
        final ni = newPos.length ~/ 3;
        buckets.putIfAbsent(hash(x, y, z), () => <int>[]).add(ni);
        remap[v] = ni;
        newPos..add(x)..add(y)..add(z);
        if (hasColors) {
          newCol
            ..add(m.colors[v * 4])
            ..add(m.colors[v * 4 + 1])
            ..add(m.colors[v * 4 + 2])
            ..add(m.colors[v * 4 + 3]);
        }
      } else {
        remap[v] = found;
      }
    }

    // rewrite indices, dropping degenerate triangles the weld collapsed
    final newIdx = <int>[];
    for (var t = 0; t < m.indices.length; t += 3) {
      final a = remap[m.indices[t]];
      final b = remap[m.indices[t + 1]];
      final c = remap[m.indices[t + 2]];
      if (a != b && b != c && a != c) newIdx..add(a)..add(b)..add(c);
    }

    return MeshData(
      positions: Float32List.fromList(newPos),
      indices: Uint32List.fromList(newIdx),
      colors: hasColors ? Uint8List.fromList(newCol) : null,
    );
  }

  /// Remove floating islands smaller than [minTriangles] triangles — the specks
  /// of noise depth sensors throw off. Uses union-find over shared vertices.
  ///
  /// Component-relative ceiling: the corrected Surface-Nets output can be
  /// legitimately FRAGMENTED (unobserved cells split the surface into many
  /// pieces), and a fixed threshold then deletes real geometry whenever one
  /// large component exists. Components under 10% of the LARGEST are treated as
  /// specks when that relative cutoff is lower than [minTriangles] — the biggest
  /// piece and its real neighbours survive; isolated small specks still drop.
  static MeshData removeSmallIslands(MeshData m, {int minTriangles = 40}) {
    if (m.isEmpty) return m;
    final parent = Int32List(m.vertexCount);
    for (var i = 0; i < parent.length; i++) {
      parent[i] = i;
    }
    int find(int x) {
      while (parent[x] != x) {
        parent[x] = parent[parent[x]];
        x = parent[x];
      }
      return x;
    }

    void union(int a, int b) {
      final ra = find(a), rb = find(b);
      if (ra != rb) parent[ra] = rb;
    }

    for (var t = 0; t < m.indices.length; t += 3) {
      union(m.indices[t], m.indices[t + 1]);
      union(m.indices[t + 1], m.indices[t + 2]);
    }
    // count triangles per component
    final triPerComp = <int, int>{};
    for (var t = 0; t < m.indices.length; t += 3) {
      final root = find(m.indices[t]);
      triPerComp[root] = (triPerComp[root] ?? 0) + 1;
    }
    var largestSize = 0;
    for (final e in triPerComp.entries) {
      if (e.value > largestSize) {
        largestSize = e.value;
      }
    }
    // Cap the absolute cutoff relative to the largest piece (never 0 — keep at
    // least the largest). Applying the absolute cutoff merely because ONE
    // component qualifies would still delete every smaller valid fragment.
    final relativeThreshold = largestSize < 10 ? largestSize : largestSize ~/ 10;
    final effectiveMin = math.min(minTriangles, relativeThreshold);
    final keep = <int>[];
    for (var t = 0; t < m.indices.length; t += 3) {
      final root = find(m.indices[t]);
      final size = triPerComp[root] ?? 0;
      if (size >= effectiveMin) {
        keep..add(m.indices[t])..add(m.indices[t + 1])..add(m.indices[t + 2]);
      }
    }
    return _compact(m, Uint32List.fromList(keep));
  }

  /// Recompute smooth per-vertex normals (area-weighted face normals accumulated
  /// onto vertices). Depth meshes often ship without normals; the viewer + most
  /// exporters want them.
  static MeshData recomputeNormals(MeshData m) {
    if (m.isEmpty) return m;
    final n = Float32List(m.vertexCount * 3);
    for (var t = 0; t < m.indices.length; t += 3) {
      final ia = m.indices[t], ib = m.indices[t + 1], ic = m.indices[t + 2];
      final a = _vec(m.positions, ia);
      final b = _vec(m.positions, ib);
      final c = _vec(m.positions, ic);
      final fn = (b - a).cross(c - a); // magnitude = 2*area → area-weighting
      for (final i in [ia, ib, ic]) {
        n[i * 3] += fn.x;
        n[i * 3 + 1] += fn.y;
        n[i * 3 + 2] += fn.z;
      }
    }
    for (var v = 0; v < m.vertexCount; v++) {
      final x = n[v * 3], y = n[v * 3 + 1], z = n[v * 3 + 2];
      final len = math.sqrt(x * x + y * y + z * z);
      if (len > 1e-9) {
        n[v * 3] = x / len;
        n[v * 3 + 1] = y / len;
        n[v * 3 + 2] = z / len;
      }
    }
    return MeshData(
      positions: m.positions,
      indices: m.indices,
      normals: n,
      colors: m.hasColors ? m.colors : null,
    );
  }

  /// Vertex-clustering decimation toward a [targetRatio] of the current triangle
  /// count (0..1). Fast + robust for scan data: snap vertices to a grid sized to
  /// hit the target, average each cell, rebuild triangles, drop degenerates.
  ///
  /// The grid cell is chosen from the mesh's SURFACE, not its bounding box:
  /// scan meshes are thin room shells, so a cell sized as maxDim / cbrt(verts)
  /// treats the room as a filled volume and lands on huge cells that erase the
  /// surface (a 9 m corridor lost 98% of its points that way). The first cell ≈
  /// sqrt(surfaceArea / targetVerts) — roughly one vertex per surface cell.
  ///
  /// From there the cell size is found by SEARCHING THE MEASURED outcome, never
  /// an assumed count law: a geometric halve/double walk brackets the largest
  /// cell whose result is under the budget, then a geometric-mean bisection on
  /// the measured triangle counts walks the bracket in until the result is
  /// within 1% of the budget. Every outcome is recorded, and the mesh returned
  /// is always the most detailed UNDER-BUDGET one — a far-from-target first
  /// guess can never ship. (v0.15.9 could ship one: its cell-size floor of
  /// maxDim/1000 turned the search into a single sample whenever stray far
  /// geometry inflated the bounding box — a 1.05M-triangle room collapsed to
  /// 10k triangles; see DECISIONS R26. The floor now sits at maxDim/2e6, made
  /// legal by the 21-bit-per-axis cluster key, and the search refines from
  /// every starting point.)
  ///
  /// This is not quadric-error-metric (QEM) — it trades a little shape accuracy
  /// for speed and never fails on non-manifold scan meshes. A QEM pass can be
  /// layered on later for hero exports; see docs/ARCHITECTURE.md.
  static MeshData decimate(MeshData m, {required double targetRatio}) {
    if (m.isEmpty || targetRatio >= 1.0) return m;
    final (min, max) = m.bounds();
    final size = max - min;
    final maxDim = math.max(size.x, math.max(size.y, size.z));
    // Coincident positions still need degenerate triangles removed: returning
    // the input here could ship more triangles than the requested budget.
    if (maxDim <= 0) return _cluster(m, min, 1.0);

    final targetTris = math.max(1, (m.triangleCount * targetRatio).round());

    // First guess from the surface: ~one kept vertex per surface cell.
    final targetVerts = math.max(8, (m.vertexCount * targetRatio).round());
    final area = _surfaceArea(m);
    var cell = area > 0
        ? math.sqrt(area / targetVerts)
        : maxDim / math.max(2, _cbrt(targetVerts.toDouble()).ceil());
    // The floor only has to keep grid indices inside the 21-bit-per-axis cell
    // key in [_cluster] (2e6 < 2^21); it sits far below any useful cell, so it
    // can no longer clamp the search the way the old maxDim/1000 floor did.
    final minCell = maxDim / 2e6;
    // At twice the bounding box's longest axis, every finite vertex
    // is in cell zero on every axis. This guarantees an under-budget endpoint
    // even for disconnected/duplicated triangles that survive maxDim / 2.
    final maxCell = maxDim * 2;
    cell = cell.clamp(minCell, maxCell);

    MeshData run(double c) => _cluster(m, min, c);

    // Bookkeeping for one clustering outcome: classify it against the target
    // and keep the most detailed under-budget result as [best] — the one
    // closest to the budget from below. [best] is the guaranteed safe answer:
    // whatever the search does, it can only return a result at or under the
    // target.
    MeshData? best; // most detailed under-budget result seen so far
    double? over; // coarsest tested cell whose result missed the target
    double? under; // finest tested cell whose result met the target
    void record(double c, MeshData r) {
      if (r.triangleCount > targetTris) {
        over = c;
      } else {
        under = c;
        final b = best;
        if (b == null || r.triangleCount > b.triangleCount) best = r;
      }
    }

    // "Not far below the target": within 1%. Each clustering sweep costs a
    // full pass over the mesh, so the search exits as soon as it lands there.
    bool inBand(MeshData r) =>
        r.triangleCount <= targetTris && r.triangleCount >= targetTris * 0.99;

    var result = run(cell);
    record(cell, result);
    if (inBand(result)) return result;

    // ── phase 1: bracket the target by halving/doubling the cell ─────────
    // Every step moves toward the missing bracket side only, so it cannot
    // ping-pong; the cap bounds a walk between the key floor and the coarse
    // endpoint (a 4e6× span ≈ 22 doublings) with headroom.
    for (var pass = 0; pass < 24 && (over == null || under == null); pass++) {
      final double next;
      if (result.triangleCount > targetTris) {
        next = math.min(cell * 2, maxCell); // too fine → coarsen
      } else {
        next = math.max(cell / 2, minCell); // under target → recover detail
      }
      if (next == cell) break; // clamped at a bound — that side is final
      cell = next;
      result = run(cell);
      record(cell, result);
      if (inBand(result)) return result;
    }

    // ── phase 2: bisect the bracket on the MEASURED counts ───────────────
    // The geometric mean keeps the search scale-free; each pass squares the
    // bracket ratio's root (2× → ~0.3% in 8 passes). Exits early once the
    // remaining CELL SIZES differ by at most ~1%. Non-monotonic measured
    // counts can still step by more; [best] remains the safe answer.
    for (var pass = 0; pass < 12; pass++) {
      final b = best;
      if (b != null && inBand(b)) return b;
      final lo = over, hi = under; // over < hi; copies promote past the check
      if (lo == null || hi == null) break; // no bracket → [best] is the answer
      if (hi <= lo * 1.01) break;
      final mid = math.sqrt(lo * hi);
      if (mid <= lo || mid >= hi) break;
      result = run(mid);
      record(mid, result);
    }

    // Never fall back to an over-budget [result]. The coarse endpoint puts all
    // finite vertices in one cell, so it is the guaranteed safe last resort.
    return best ?? run(maxCell);
  }

  /// One clustering sweep at a fixed [cell] size — the original decimation
  /// math, unchanged: snap vertices to a grid, average each cell, rebuild
  /// triangles, drop the ones that collapsed within a cell.
  static MeshData _cluster(MeshData m, Vector3 min, double cell) {
    final inv = 1.0 / cell;

    final accum = <int, _Cell>{};
    final remap = Int32List(m.vertexCount);

    int key(double x, double y, double z) {
      final ix = ((x - min.x) * inv).floor();
      final iy = ((y - min.y) * inv).floor();
      final iz = ((z - min.z) * inv).floor();
      // 21 bits per axis packed into a non-negative 63-bit int: exact for
      // grids up to ~2M cells per axis ([decimate]'s cell floor is
      // maxDim/2e6, so the masks can never actually bind).
      return (ix & 0x1FFFFF) | ((iy & 0x1FFFFF) << 21) | ((iz & 0x1FFFFF) << 42);
    }

    // first pass: accumulate cell centroids
    for (var v = 0; v < m.vertexCount; v++) {
      final x = m.positions[v * 3];
      final y = m.positions[v * 3 + 1];
      final z = m.positions[v * 3 + 2];
      final k = key(x, y, z);
      final c = accum.putIfAbsent(k, () => _Cell());
      c.add(x, y, z,
          m.hasColors ? m.colors[v * 4] : 0,
          m.hasColors ? m.colors[v * 4 + 1] : 0,
          m.hasColors ? m.colors[v * 4 + 2] : 0,
      );
    }
    // assign each cell a new index + build the reduced vertex buffers
    final cellIndex = <int, int>{};
    final newPos = <double>[];
    final newCol = <int>[];
    var ni = 0;
    for (final entry in accum.entries) {
      cellIndex[entry.key] = ni++;
      final c = entry.value;
      newPos..add(c.x / c.n)..add(c.y / c.n)..add(c.z / c.n);
      if (m.hasColors) {
        newCol
          ..add((c.r / c.n).round())
          ..add((c.g / c.n).round())
          ..add((c.b / c.n).round())
          ..add(255);
      }
    }
    for (var v = 0; v < m.vertexCount; v++) {
      remap[v] = cellIndex[key(
        m.positions[v * 3],
        m.positions[v * 3 + 1],
        m.positions[v * 3 + 2],
      )]!;
    }
    // rebuild triangles, dropping any that collapsed within a cell
    final newIdx = <int>[];
    for (var t = 0; t < m.indices.length; t += 3) {
      final a = remap[m.indices[t]];
      final b = remap[m.indices[t + 1]];
      final c = remap[m.indices[t + 2]];
      if (a != b && b != c && a != c) newIdx..add(a)..add(b)..add(c);
    }
    return MeshData(
      positions: Float32List.fromList(newPos),
      indices: Uint32List.fromList(newIdx),
      colors: m.hasColors ? Uint8List.fromList(newCol) : null,
    );
  }

  /// Total surface area (sum of triangle areas). One linear pass; used to size
  /// the decimation grid against the SURFACE instead of the bounding volume.
  static double _surfaceArea(MeshData m) {
    var area = 0.0;
    for (var t = 0; t + 2 < m.indices.length; t += 3) {
      final ia = m.indices[t], ib = m.indices[t + 1], ic = m.indices[t + 2];
      final ax = m.positions[ia * 3], ay = m.positions[ia * 3 + 1], az = m.positions[ia * 3 + 2];
      final bx = m.positions[ib * 3], by = m.positions[ib * 3 + 1], bz = m.positions[ib * 3 + 2];
      final cx = m.positions[ic * 3], cy = m.positions[ic * 3 + 1], cz = m.positions[ic * 3 + 2];
      final ux = bx - ax, uy = by - ay, uz = bz - az;
      final vx = cx - ax, vy = cy - ay, vz = cz - az;
      final nx = uy * vz - uz * vy;
      final ny = uz * vx - ux * vz;
      final nz = ux * vy - uy * vx;
      area += math.sqrt(nx * nx + ny * ny + nz * nz) / 2;
    }
    return area;
  }

  /// A one-call "clean up for export" pipeline with a triangle budget.
  static MeshData autoClean(MeshData m, {int triangleBudget = 150000}) {
    var out = weld(m, epsilon: 0.002);
    out = removeSmallIslands(out, minTriangles: 40);
    if (out.triangleCount > triangleBudget) {
      out = decimate(out, targetRatio: triangleBudget / out.triangleCount);
    }
    out = recomputeNormals(out);
    return out;
  }

  // ── helpers ──────────────────────────────────────────────────────────────

  static MeshData _compact(MeshData m, Uint32List keptIndices) {
    // remove now-unused vertices and reindex
    final used = <int, int>{};
    final newPos = <double>[];
    final newCol = <int>[];
    final newNorm = <double>[];
    final out = Uint32List(keptIndices.length);
    for (var i = 0; i < keptIndices.length; i++) {
      final old = keptIndices[i];
      var ni = used[old];
      if (ni == null) {
        ni = newPos.length ~/ 3;
        used[old] = ni;
        newPos..add(m.positions[old * 3])..add(m.positions[old * 3 + 1])..add(m.positions[old * 3 + 2]);
        if (m.hasColors) {
          newCol..add(m.colors[old * 4])..add(m.colors[old * 4 + 1])..add(m.colors[old * 4 + 2])..add(m.colors[old * 4 + 3]);
        }
        if (m.hasNormals) {
          newNorm..add(m.normals[old * 3])..add(m.normals[old * 3 + 1])..add(m.normals[old * 3 + 2]);
        }
      }
      out[i] = ni;
    }
    return MeshData(
      positions: Float32List.fromList(newPos),
      indices: out,
      colors: m.hasColors ? Uint8List.fromList(newCol) : null,
      normals: m.hasNormals ? Float32List.fromList(newNorm) : null,
    );
  }

  static Vector3 _vec(Float32List p, int i) =>
      Vector3(p[i * 3], p[i * 3 + 1], p[i * 3 + 2]);

  static double _cbrt(double x) => math.pow(x, 1 / 3).toDouble();
}

class _Cell {
  double x = 0, y = 0, z = 0;
  int r = 0, g = 0, b = 0, n = 0;
  void add(double px, double py, double pz, int cr, int cg, int cb) {
    x += px;
    y += py;
    z += pz;
    r += cr;
    g += cg;
    b += cb;
    n++;
  }
}
