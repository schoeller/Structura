import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:structura/capture/capture_channel.dart';
import 'package:structura/export/exporters.dart';
import 'package:structura/export/gltf_exporter.dart';
import 'package:structura/mesh/optimize.dart';
import 'package:structura/model/scan.dart';
import 'package:vector_math/vector_math_64.dart';

/// Element-wise buffer equality (bit-identical output checks).
bool _sameBuffers(List<num> a, List<num> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// A unit cube (8 verts, 12 tris) as a tiny fixture. Enough to exercise the
/// exporters + optimizer without a device.
MeshData _cube() {
  final positions = Float32List.fromList([
    0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0, // back face
    0, 0, 1, 1, 0, 1, 1, 1, 1, 0, 1, 1, // front face
  ]);
  final indices = Uint32List.fromList([
    0, 1, 2, 0, 2, 3, // back
    4, 6, 5, 4, 7, 6, // front
    0, 4, 5, 0, 5, 1, // bottom
    3, 2, 6, 3, 6, 7, // top
    0, 3, 7, 0, 7, 4, // left
    1, 5, 6, 1, 6, 2, // right
  ]);
  return MeshData(positions: positions, indices: indices);
}

/// A thin box-room SHELL (rooms are surfaces, not filled volumes): every face
/// is a regular grid with ~[step] m cells, and faces keep their own verts at
/// the edges, like real scan seams. With [bandQuads] set, every third band of
/// grid rows is skipped — unobserved strips that split each face into
/// several pieces, the fragmentation a real room scan shows.
MeshData _boxShell({
  double w = 9,
  double h = 2.9,
  double d = 4.3,
  double step = 0.037,
  int? bandQuads,
}) {
  final pos = <double>[];
  final idx = <int>[];
  void grid(int nu, int nv, Vector3 Function(int i, int j) at) {
    final base = pos.length ~/ 3;
    final lines = <int, int>{}; // grid line i → vertex row base (kept bands)
    var next = 0;
    for (var i = 0; i <= nu; i++) {
      if (bandQuads != null && i < nu && ((i ~/ bandQuads) % 3) == 2) {
        continue; // missing-data band
      }
      lines[i] = next;
      for (var j = 0; j <= nv; j++) {
        final p = at(i, j);
        pos..add(p.x)..add(p.y)..add(p.z);
      }
      next += nv + 1;
    }
    int? v(int i, int j) {
      final a = lines[i], b = lines[i + 1];
      if (a == null || b == null) return null;
      if (b - a != nv + 1) return null; // across a band gap
      return base + a + j;
    }

    for (var i = 0; i < nu; i++) {
      for (var j = 0; j < nv; j++) {
        final a = v(i, j), b = v(i + 1, j), c = v(i + 1, j + 1),
            d2 = v(i, j + 1);
        if (a == null || b == null || c == null || d2 == null) continue;
        idx..add(a)..add(b)..add(c);
        idx..add(a)..add(c)..add(d2);
      }
    }
  }

  int n(double len) => (len / step).round();
  final nw = n(w), nd = n(d), nh = n(h);
  for (final z in [0.0, h]) {
    grid(nw, nd, (i, j) => Vector3(i * step, j * step, z));
  }
  for (final y in [0.0, d]) {
    grid(nw, nh, (i, j) => Vector3(i * step, y, j * step));
  }
  for (final x in [0.0, w]) {
    grid(nd, nh, (i, j) => Vector3(x, i * step, j * step));
  }
  return MeshData(
    positions: Float32List.fromList(pos),
    indices: Uint32List.fromList(idx),
  );
}

void main() {
  group('MeshData', () {
    test('counts and bounds', () {
      final m = _cube();
      expect(m.vertexCount, 8);
      expect(m.triangleCount, 12);
      final dims = m.dimensions();
      expect(dims.x, closeTo(1, 1e-6));
      expect(dims.y, closeTo(1, 1e-6));
      expect(dims.z, closeTo(1, 1e-6));
    });

    test('bounds skip non-finite vertices: one ±inf/NaN vertex no longer '
        'poisons either corner', () {
      MeshData withPositions(List<double> xyz) => MeshData(
            positions: Float32List.fromList(xyz),
            indices: Uint32List(0),
          );
      // +inf used to become the maximum.
      final inf = withPositions([
        0, 0, 0, //
        1, 1, 1, //
        double.infinity, 0.5, 0.5,
      ]);
      var (min, max) = inf.bounds();
      expect((min.x, min.y, min.z), (0.0, 0.0, 0.0));
      expect((max.x, max.y, max.z), (1.0, 1.0, 1.0));
      // NaN compares false against everything, so it used to slip past every
      // update and leave +inf / -inf in the corners.
      final nan = withPositions([
        double.nan, double.nan, double.nan, //
        -1, 2, -3, //
        4, -5, 6, //
      ]);
      (min, max) = nan.bounds();
      expect((min.x, min.y, min.z), (-1.0, -5.0, -3.0));
      expect((max.x, max.y, max.z), (4.0, 2.0, 6.0));
      // A vertex with only ONE bad coordinate is skipped as a whole: its
      // finite coordinates must not leak into the box.
      final halfBad = withPositions([
        0, 0, 0, //
        10, double.negativeInfinity, 10, //
        1, 1, 1, //
      ]);
      (min, max) = halfBad.bounds();
      expect((min.x, min.y, min.z), (0.0, 0.0, 0.0));
      expect((max.x, max.y, max.z), (1.0, 1.0, 1.0));
      // Nothing finite left → two zero vectors, exactly like an empty mesh.
      final none = withPositions([
        double.nan, 0, 0, //
        double.infinity, double.negativeInfinity, double.nan, //
      ]);
      (min, max) = none.bounds();
      expect(min, Vector3.zero());
      expect(max, Vector3.zero());
      // …and no NaN/infinity escapes into the derived dimensions either.
      final d = none.dimensions();
      expect(d.x.isFinite && d.y.isFinite && d.z.isFinite, isTrue);
      // A fully finite mesh is bounded exactly as before.
      (min, max) = _cube().bounds();
      expect(min, Vector3.zero());
      expect((max.x, max.y, max.z), (1.0, 1.0, 1.0));
    });
  });

  group('MeshOptimizer', () {
    test('recomputeNormals produces unit normals', () {
      final m = MeshOptimizer.recomputeNormals(_cube());
      expect(m.hasNormals, isTrue);
      for (var v = 0; v < m.vertexCount; v++) {
        final x = m.normals[v * 3], y = m.normals[v * 3 + 1], z = m.normals[v * 3 + 2];
        final len = (x * x + y * y + z * z);
        expect(len, closeTo(1, 1e-3));
      }
    });

    test('weld is idempotent on an already-clean cube', () {
      final m = MeshOptimizer.weld(_cube(), epsilon: 0.0001);
      expect(m.vertexCount, 8);
      expect(m.triangleCount, 12);
    });

    test('island cleanup preserves valid fragments below the absolute cutoff', () {
      final positions = <double>[];
      final indices = <int>[];
      void addFan(int triangles, double offset) {
        final base = positions.length ~/ 3;
        positions..add(offset)..add(0)..add(0);
        for (var i = 0; i <= triangles; i++) {
          positions..add(offset + i)..add(1)..add(0);
        }
        for (var i = 0; i < triangles; i++) {
          indices..add(base)..add(base + i + 1)..add(base + i + 2);
        }
      }

      addFan(20, 0); // largest component
      addFan(4, 100); // real fragment: 20% of the largest, but below cutoff
      addFan(1, 200); // isolated speck
      final mesh = MeshData(
        positions: Float32List.fromList(positions),
        indices: Uint32List.fromList(indices),
      );

      final cleaned = MeshOptimizer.removeSmallIslands(mesh, minTriangles: 10);

      expect(cleaned.triangleCount, 24);
      expect(cleaned.vertexCount, 28);
      // The four-triangle fragment still contributes its far extent, while the
      // one-triangle speck at x=200 is removed.
      expect(cleaned.dimensions().x, closeTo(104, 1e-6));
    });

    test('decimate reduces triangle count', () {
      // A dense grid: an 8-vert cube is already minimal (12 tris is the
      // floor for a closed box), so decimation needs real density to show.
      final pos = <double>[];
      final idx = <int>[];
      const n = 10, spacing = 0.1;
      for (var i = 0; i < n; i++) {
        for (var j = 0; j < n; j++) {
          pos..add(i * spacing)..add(0)..add(j * spacing);
        }
      }
      for (var i = 0; i < n - 1; i++) {
        for (var j = 0; j < n - 1; j++) {
          final a = i * n + j, b = a + 1, c = a + n, d = c + 1;
          idx..add(a)..add(b)..add(c)..add(b)..add(d)..add(c);
        }
      }
      final m = MeshData(
        positions: Float32List.fromList(pos),
        indices: Uint32List.fromList(idx),
      );
      final reduced = MeshOptimizer.decimate(m, targetRatio: 0.3);
      expect(reduced.triangleCount, lessThan(m.triangleCount));
      expect(reduced.triangleCount, greaterThan(0));
      for (final i in reduced.indices) {
        expect(i, lessThan(reduced.vertexCount));
      }
    });

    test('decimate does not touch a mesh at or above ratio 1', () {
      final m = _boxShell(step: 0.5);
      // Under budget → the pipeline never decimates, and a ratio ≥ 1 makes
      // that explicit: the same instance comes back, bit for bit.
      expect(identical(MeshOptimizer.decimate(m, targetRatio: 1.0), m), isTrue);
      expect(identical(MeshOptimizer.decimate(m, targetRatio: 1.5), m), isTrue);
    });

    test('decimate is deterministic on an over-budget room shell', () {
      final m = _boxShell(step: 0.1);
      final a = MeshOptimizer.decimate(m, targetRatio: 0.6);
      final b = MeshOptimizer.decimate(m, targetRatio: 0.6);
      expect(a.triangleCount, b.triangleCount);
      expect(_sameBuffers(a.positions, b.positions), isTrue);
      expect(_sameBuffers(a.indices, b.indices), isTrue);
    });

    test('decimate is safe on empty and degenerate meshes', () {
      final empty = MeshData(positions: Float32List(0), indices: Uint32List(0));
      expect(
        identical(MeshOptimizer.decimate(empty, targetRatio: 0.5), empty),
        isTrue,
      );
      // All vertices identical → degenerate bounds (maxDim = 0).
      final point = MeshData(
        positions: Float32List.fromList([1, 2, 3, 1, 2, 3]),
        indices: Uint32List.fromList([0, 1, 0, 1, 0, 1]),
      );
      // Over-target coincident triangles collapse instead of bypassing the
      // budget through the degenerate-bounds early return.
      final pointOut = MeshOptimizer.decimate(point, targetRatio: 0.5);
      expect(pointOut.triangleCount, 0);
      // Zero surface area (collinear vertices): the surface-based cell guess
      // falls back to the volume rule and must still return a valid mesh.
      final line = MeshData(
        positions: Float32List.fromList([0, 0, 0, 1, 0, 0, 2, 0, 0, 3, 0, 0]),
        indices: Uint32List.fromList([0, 1, 2, 1, 2, 3, 0, 1, 3]),
      );
      final out = MeshOptimizer.decimate(line, targetRatio: 0.5);
      for (final i in out.indices) {
        expect(i, lessThan(out.vertexCount));
      }
    });

    test('over-budget thin room shell keeps 90% of what the budget holds', () {
      // The measure: a legal clustering result can never exceed the triangle
      // budget, so the budget IS what is geometrically representable — and a
      // quad-grid surface then carries ≈ budget/2 vertices. A 9 × 2.9 × 4.3 m
      // shell with ~225k triangles over the room preset's 200k budget must
      // keep ≥ 90% of both (the old volume rule kept 4,140 of 114,134 points
      // here: it sized cells off the bounding VOLUME of a thin shell).
      final room = _boxShell();
      expect(room.triangleCount, inInclusiveRange(220000, 230000));
      final out = MeshOptimizer.decimate(
        room,
        targetRatio: 200000 / room.triangleCount,
      );
      expect(out.triangleCount, lessThanOrEqualTo(200000));
      expect(out.triangleCount, greaterThanOrEqualTo(180000));
      expect(out.vertexCount, greaterThanOrEqualTo(90000));
    });

    test(
        'regression: fragmented 9 × 2.9 × 4.3 m iPhone-corridor shell over a '
        '200k budget keeps >100k points', () {
      // Numbers of the real case (127,502 points, ~225k triangles, 200k
      // budget): bands of missing data split the shell into strips the way
      // unobserved cells split a real scan (~dozens of components). The old
      // volume rule collapsed this to a few thousand points; a ~19 cm cell
      // erased 98% of the surface.
      final room = _boxShell(step: 0.029, bandQuads: 12);
      expect(room.triangleCount, inInclusiveRange(220000, 240000));
      expect(room.vertexCount, inInclusiveRange(120000, 135000));
      final out = MeshOptimizer.decimate(
        room,
        targetRatio: 200000 / room.triangleCount,
      );
      expect(out.triangleCount, lessThanOrEqualTo(200000));
      expect(out.vertexCount, greaterThan(100000));
    });

    test('a flat wall is thinned, not flattened', () {
      // 10 × 2.7 m wall at 2 cm resolution over a 60k budget. The old volume
      // rule treated the wall as a slab and collapsed it to ~300 points; the
      // surface rule must keep a wall worth of detail and its extent.
      final wall = _boxShell(w: 10, h: 2.7, d: 0.02, step: 0.02);
      expect(wall.triangleCount, greaterThan(60000));
      final out = MeshOptimizer.decimate(
        wall,
        targetRatio: 60000 / wall.triangleCount,
      );
      expect(out.triangleCount, lessThanOrEqualTo(60000));
      expect(out.triangleCount, greaterThanOrEqualTo(50000));
      expect(out.vertexCount, greaterThan(10000));
      expect(out.dimensions().x, closeTo(10, 0.05));
    });

    test('a mesh just over the budget loses only a few percent', () {
      // 125k triangles, target 95%: the outcome must sit between the target
      // and 10% of the mesh — a trim, not a purge.
      final pos = <double>[];
      const n = 250, spacing = 0.02;
      for (var y = 0; y <= n; y++) {
        for (var x = 0; x <= n; x++) {
          pos..add(x * spacing)..add(y * spacing)..add(0);
        }
      }
      final idx = <int>[];
      int at(int x, int y) => y * (n + 1) + x;
      for (var y = 0; y < n; y++) {
        for (var x = 0; x < n; x++) {
          idx..add(at(x, y))..add(at(x + 1, y))..add(at(x + 1, y + 1));
          idx..add(at(x, y))..add(at(x + 1, y + 1))..add(at(x, y + 1));
        }
      }
      final m = MeshData(
        positions: Float32List.fromList(pos),
        indices: Uint32List.fromList(idx),
      );
      final out = MeshOptimizer.decimate(m, targetRatio: 0.95);
      expect(out.triangleCount, lessThanOrEqualTo(118750));
      expect(out.triangleCount, greaterThanOrEqualTo(112500));
    });

    test('a small isolated part survives decimation of a big shell', () {
      // The decimation search may coarsen the cell while chasing the budget,
      // but a part spanning several cells at the coarsest tested size must
      // keep its triangles.
      final shell = _boxShell(step: 0.05);
      final island = _boxShell(w: 0.5, h: 0.5, d: 0.02, step: 0.05);
      final pos = <double>[...shell.positions];
      for (var v = 0; v < island.vertexCount; v++) {
        // Place the island beside the room so the two never share cells.
        pos..add(island.positions[v * 3] - 3)
          ..add(island.positions[v * 3 + 1])
          ..add(island.positions[v * 3 + 2]);
      }
      final idx = <int>[...shell.indices];
      for (final i in island.indices) {
        idx.add(shell.vertexCount + i);
      }
      final placed = MeshData(
        positions: Float32List.fromList(pos),
        indices: Uint32List.fromList(idx),
      );
      final out = MeshOptimizer.decimate(
        placed,
        targetRatio: 100000 / placed.triangleCount,
      );
      expect(out.triangleCount, lessThanOrEqualTo(100000));
      var islandVerts = 0;
      var islandTris = 0;
      for (var v = 0; v < out.vertexCount; v++) {
        if (out.positions[v * 3] < -2) islandVerts++;
      }
      for (var t = 0; t + 2 < out.indices.length; t += 3) {
        final a = out.indices[t], b = out.indices[t + 1], c = out.indices[t + 2];
        if (out.positions[a * 3] < -2 &&
            out.positions[b * 3] < -2 &&
            out.positions[c * 3] < -2) {
          islandTris++;
        }
      }
      expect(islandVerts, greaterThan(8));
      expect(islandTris, greaterThan(4));
    });

    test('autoClean returns a valid indexed mesh with normals', () {
      final m = MeshOptimizer.autoClean(_cube());
      expect(m.hasNormals, isTrue);
      expect(m.triangleCount, greaterThan(0));
      for (final i in m.indices) {
        expect(i, lessThan(m.vertexCount));
      }
    });
  });

  group('Exporters', () {
    test('OBJ has the right vertex + face counts', () {
      final obj = MeshExporters.encodeObj(_cube());
      final vLines = 'v '.allMatches(obj).length;
      final fLines = RegExp(r'^f ', multiLine: true).allMatches(obj).length;
      expect(vLines, greaterThanOrEqualTo(8));
      expect(fLines, 12);
    });

    test('STL binary has correct header + triangle count', () {
      final stl = MeshExporters.encodeStl(_cube());
      final bd = ByteData.sublistView(stl);
      final tri = bd.getUint32(80, Endian.little);
      expect(tri, 12);
      expect(stl.length, 84 + 12 * 50);
    });

    test('PLY mesh starts with the ply magic', () {
      final ply = MeshExporters.encodePlyMesh(_cube());
      expect(String.fromCharCodes(ply.sublist(0, 3)), 'ply');
    });

    test('GLB has a valid header and JSON+BIN chunks', () {
      final glb = GltfExporter.encodeGlb(_cube());
      final bd = ByteData.sublistView(glb);
      expect(bd.getUint32(0, Endian.little), 0x46546C67); // 'glTF'
      expect(bd.getUint32(4, Endian.little), 2); // version
      expect(bd.getUint32(8, Endian.little), glb.length); // total length
    });
  });

  group('MeshCodec round-trip', () {
    test('mesh survives encode → decode via the STM1 blob', () {
      // build an STM1 blob the way the export service does, decode it back
      final m = MeshOptimizer.recomputeNormals(_cube());
      final blob = _packMesh(m);
      final back = MeshCodec.decodeMesh(blob);
      expect(back.vertexCount, m.vertexCount);
      expect(back.triangleCount, m.triangleCount);
      expect(back.hasNormals, isTrue);
      for (var i = 0; i < m.positions.length; i++) {
        expect(back.positions[i], closeTo(m.positions[i], 1e-6));
      }
    });
  });
}

/// Mirror of ExportService._packMeshForNative for the round-trip test.
Uint8List _packMesh(MeshData m) {
  var flags = 0;
  if (m.hasNormals) flags |= 0x1;
  if (m.hasColors) flags |= 0x2;
  final size = 16 +
      m.positions.lengthInBytes +
      (m.hasNormals ? m.normals.lengthInBytes : 0) +
      (m.hasColors ? m.colors.lengthInBytes : 0) +
      m.indices.lengthInBytes;
  final out = Uint8List(size);
  final bd = ByteData.sublistView(out);
  var o = 0;
  bd.setUint32(o, 0x53544D31, Endian.little);
  bd.setUint32(o + 4, m.vertexCount, Endian.little);
  bd.setUint32(o + 8, m.indices.length, Endian.little);
  bd.setUint32(o + 12, flags, Endian.little);
  o += 16;
  for (final v in m.positions) {
    bd.setFloat32(o, v, Endian.little);
    o += 4;
  }
  if (m.hasNormals) {
    for (final v in m.normals) {
      bd.setFloat32(o, v, Endian.little);
      o += 4;
    }
  }
  for (final v in m.indices) {
    bd.setUint32(o, v, Endian.little);
    o += 4;
  }
  return out;
}
