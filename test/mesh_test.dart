import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:structura/capture/capture_channel.dart';
import 'package:structura/export/exporters.dart';
import 'package:structura/export/gltf_exporter.dart';
import 'package:structura/mesh/optimize.dart';
import 'package:structura/model/scan.dart';
import 'package:vector_math/vector_math_64.dart';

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
