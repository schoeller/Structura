import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:structura/mesh/scan_processor.dart';
import 'package:structura/model/scan.dart';

/// Guards the pipeline de-drift wiring (handover §6.2): a drift-doubled raw
/// scan is auto-fused during processing — with the density-normalized
/// analysis, so clean scans (even dense TSDF meshes) are left untouched.
void main() {
  Scan scanOf(MeshData mesh) => Scan(
        id: 'test',
        createdAt: DateTime.fromMillisecondsSinceEpoch(0),
        quality: CaptureQuality.lidar,
        mesh: mesh,
      );

  // two grids: a floor plane and a drift-doubled copy offset by 2 cm —
  // weld (1.5 mm for lidar) can't fuse those; only DeDrift.merge can.
  MeshData doubledPlane({
    bool doubled = true,
    double spacing = 0.1,
    int n = 20,
  }) {
    final pos = <double>[];
    final idx = <int>[];
    void grid(double dx) {
      final base = pos.length ~/ 3;
      for (var i = 0; i < n; i++) {
        for (var j = 0; j < n; j++) {
          pos
            ..add(i * spacing + dx)
            ..add(0.0)
            ..add(j * spacing);
        }
      }
      for (var i = 0; i < n - 1; i++) {
        for (var j = 0; j < n - 1; j++) {
          final a = base + i * n + j, b = a + 1, c = a + n, d = c + 1;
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

    grid(0);
    if (doubled) grid(0.02);
    return MeshData(
      positions: Float32List.fromList(pos),
      indices: Uint32List.fromList(idx),
    );
  }

  test('a drift-doubled raw scan is fused when autoDeDrift is opted in',
      () async {
    final raw = scanOf(doubledPlane());
    final rawVerts = raw.mesh.vertexCount; // 800 (two 400-vert grids)

    double? factor;
    var merged = false;
    final out = await ScanProcessor.process(
      raw,
      autoDeDrift: true, // explicit opt-in — automatic merge is OFF by default
      onDrift: (f, m) {
        factor = f;
        merged = m;
      },
    );

    expect(merged, true, reason: 'opted-in merge should fuse the doubled copy');
    expect(factor, greaterThanOrEqualTo(1.4));
    expect(out.mesh.vertexCount, lessThan(rawVerts));
    expect(out.mesh.triangleCount, greaterThan(0)); // never empty
    expect(out.mesh.hasNormals, true);
  });

  test('automatic DeDrift.merge is OFF by default: doubled scans ship raw',
      () async {
    // Milestone 9: without a measured registration-based improvement, the
    // pipeline must not silently rewrite geometry. The doubling is still
    // MEASURED and reported; the merge happens only from the viewer.
    final raw = scanOf(doubledPlane());
    final rawVerts = raw.mesh.vertexCount;

    double? factor;
    var merged = true; // flipped false only if the pipeline merged
    final out = await ScanProcessor.process(
      raw,
      onDrift: (f, m) {
        factor = f;
        merged = m;
      },
    );

    expect(merged, false, reason: 'no automatic merge without opt-in');
    expect(
      factor,
      greaterThanOrEqualTo(1.4),
      reason: 'the duplication analysis still reports',
    );
    expect(
      out.mesh.vertexCount,
      rawVerts,
      reason: 'the doubled surface ships untouched',
    );
    expect(out.mesh.triangleCount, greaterThan(0));
  });

  test('a clean scan is processed without touching dedrift', () async {
    final raw = scanOf(doubledPlane(doubled: false));
    final rawVerts = raw.mesh.vertexCount;

    var merged = false;
    final out = await ScanProcessor.process(raw, onDrift: (_, m) => merged = m);

    expect(merged, false);
    // no 4 cm cluster-merge on clean geometry: vertex count unchanged
    // (weld at lidar epsilon can't merge a 10 cm-spacing grid)
    expect(out.mesh.vertexCount, rawVerts);
  });
}
