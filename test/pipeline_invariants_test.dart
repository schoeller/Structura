import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:structura/mesh/optimize.dart';
import 'package:structura/mesh/scan_processor.dart';
import 'package:structura/model/scan.dart';

/// Milestone 9 pipeline invariants: metadata preservation, opt-in de-drift,
/// and NON-DESTRUCTIVE processing (inputs are never written).
void main() {
  Scan scanOf(MeshData mesh) => Scan(
        id: 'invariants',
        createdAt: DateTime.fromMillisecondsSinceEpoch(0),
        quality: CaptureQuality.depthFromMotion,
        mesh: mesh,
        loop:
            const ScanLoopInfo(closed: true, driftMeters: 0.21, pathMeters: 8),
        planes: const [
          ScanPlaneInfo(
            type: 'HORIZONTAL_UPWARD',
            cx: 0,
            cy: -1.2,
            cz: 0,
            nx: 0,
            ny: 1,
            nz: 0,
            extentX: 3,
            extentZ: 4,
            polygonVertices: 0,
          ),
        ],
      );

  /// A 10 cm-spacing grid plane with seam-duplicated verts and a speck island.
  /// Duplicates are emitted AFTER the primary lattice so the triangle indices
  /// reference primaries; in a real capture the dupes sit anywhere — weld must
  /// find them regardless.
  MeshData noisyPlane({double spacing = 0.1, int n = 12}) {
    final pos = <double>[];
    final idx = <int>[];
    for (var i = 0; i < n; i++) {
      for (var j = 0; j < n; j++) {
        pos
          ..add(i * spacing)
          ..add(0.0)
          ..add(j * spacing);
      }
    }
    for (var i = 0; i < n; i++) {
      for (var j = 0; j < n; j++) {
        if (i > 0 && j > 0 && i < n - 1 && j < n - 1) {
          // seam duplicate ON a seam (interior vertices duplicated at +0.5 mm)
          pos
            ..add(i * spacing + 0.0005)
            ..add(0.0)
            ..add(j * spacing + 0.0005);
        }
      }
    }
    for (var i = 0; i < n - 1; i++) {
      for (var j = 0; j < n - 1; j++) {
        final a = i * n + j, b = (i + 1) * n + j;
        final c = i * n + j + 1, d = (i + 1) * n + j + 1;
        idx
          ..add(a)
          ..add(b)
          ..add(c)
          ..add(b)
          ..add(d)
          ..add(c);
      }
    }
    // a small floating speck (island)
    final speck = pos.length ~/ 3;
    pos
      ..add(50.0)
      ..add(1.0)
      ..add(50.0);
    pos
      ..add(50.1)
      ..add(1.0)
      ..add(50.0);
    pos
      ..add(50.0)
      ..add(1.0)
      ..add(50.1);
    idx
      ..add(speck)
      ..add(speck + 1)
      ..add(speck + 2);
    return MeshData(
      positions: Float32List.fromList(pos),
      indices: Uint32List.fromList(idx),
    );
  }

  test('processing preserves loop + plane metadata', () async {
    final raw = scanOf(noisyPlane());
    final out = await ScanProcessor.process(raw);

    expect(
      out.loop,
      isNotNull,
      reason: 'loop metadata must survive processing',
    );
    expect(out.loop!.closed, true);
    expect(out.loop!.driftMeters, closeTo(0.21, 1e-12));
    expect(out.loop!.pathMeters, 8);
    expect(out.planes.length, 1);
    expect(out.planes.first.type, 'HORIZONTAL_UPWARD');
    expect(out.planes.first.extentX, 3);
    expect(out.id, raw.id);
    expect(out.quality, raw.quality);
    expect(out.gravityAligned, raw.gravityAligned);
  });

  test('processing preserves geo and calibration when present', () async {
    final raw = scanOf(noisyPlane())
      ..geo = ScanGeo(
        latitude: 47.3769,
        longitude: 8.5417,
        altitude: 408,
        horizontalAccuracy: 4,
        headingDegrees: 91,
        worldYawOffsetDegrees: 91,
        capturedAt: DateTime.fromMillisecondsSinceEpoch(0),
      )
      ..calibration = ScanCalibration(
        referenceMeters: 1.0,
        measuredMeters: 0.98,
        factor: 1.0204,
        createdAt: DateTime.fromMillisecondsSinceEpoch(0),
      );
    final out = await ScanProcessor.process(raw);
    expect(out.geo, isNotNull, reason: 'geo must survive processing');
    expect(out.geo!.latitude, closeTo(47.3769, 1e-9));
    expect(out.calibration, isNotNull, reason: 'calibration must survive');
    expect(out.calibration!.factor, closeTo(1.0204, 1e-9));
  });

  test('processing is NON-DESTRUCTIVE: input buffers are never written',
      () async {
    final mesh = noisyPlane();
    final positionsBefore = Float32List.fromList(mesh.positions);
    final indicesBefore = Uint32List.fromList(mesh.indices);
    final raw = scanOf(mesh);

    await ScanProcessor.process(raw);

    for (var i = 0; i < positionsBefore.length; i++) {
      expect(
        mesh.positions[i],
        positionsBefore[i],
        reason: 'position $i was mutated by the pipeline',
      );
    }
    for (var i = 0; i < indicesBefore.length; i++) {
      expect(
        mesh.indices[i],
        indicesBefore[i],
        reason: 'index $i was mutated by the pipeline',
      );
    }
    // and the raw scan object itself is untouched
    expect(raw.mesh.vertexCount, mesh.vertexCount);
    expect(raw.mesh.triangleCount, mesh.triangleCount);
  });

  test('metrics report the measured before/after geometry', () async {
    final raw = scanOf(noisyPlane());
    ProcessMetrics? metrics;
    await ScanProcessor.process(raw, onMetrics: (m) => metrics = m);

    expect(metrics, isNotNull);
    const seamVerts = (12 - 2) * (12 - 2); // duplicated interior seam verts
    expect(metrics!.verticesBefore, 12 * 12 + seamVerts + 3);
    expect(
      metrics!.weldMerged,
      seamVerts,
      reason: 'each +0.5 mm seam duplicate welds to its original',
    );
    expect(
      metrics!.islandTrianglesDropped,
      1,
      reason: 'the 1-triangle speck is dropped',
    );
    expect(metrics!.trianglesAfter, metrics!.trianglesBefore - 1);
    expect(metrics!.decimated, false, reason: 'a tiny mesh is not decimated');
    expect(
      metrics!.verticesAfter,
      metrics!.verticesBefore - seamVerts - 3,
      reason: 'weld removes the dupes; island removal compacts the speck',
    );
    expect(metrics!.componentsBefore, 2, reason: 'plane + speck');
    expect(metrics!.componentsAfter, 1);
  });

  test('weld merges across spatial-hash CELL boundaries', () {
    // epsilon 1 mm → cells of 1 mm. These two verts are 0.9 mm apart but sit
    // in ADJACENT cells (0.0006 rounds to cell 1, -0.0003 to cell 0) — the
    // shipped same-cell-only search silently missed every such pair.
    final m = MeshData(
      positions: Float32List.fromList([
        0.0006, 0.0, 0.0, //
        -0.0003, 0.0, 0.0,
        1.0, 0.0, 0.0,
        1.0009, 0.0, 0.0,
      ]),
      indices: Uint32List.fromList([0, 1, 2]),
    );
    final out = MeshOptimizer.weld(m, epsilon: 0.001);
    expect(out.vertexCount, 2, reason: 'both cross-cell pairs must merge');
    // triangle collapsed to use the two merged positions? The tri (0,1,2):
    // 0+1 merge into one, 2 stays → degenerate → dropped.
    expect(out.triangleCount, 0);
  });

  test('weld leaves far-apart vertices untouched (no false merges)', () {
    final m = MeshData(
      positions: Float32List.fromList([
        0.0, 0.0, 0.0,
        0.01, 0.0, 0.0, // 10 mm apart at 1 mm epsilon
      ]),
      indices: Uint32List.fromList([]),
    );
    final out = MeshOptimizer.weld(m, epsilon: 0.001);
    expect(out.vertexCount, 2);
  });

  test('weld is idempotent', () {
    final m = MeshData(
      positions: Float32List.fromList([
        0.0006, 0, 0, //
        -0.0003, 0, 0,
        5, 5, 5,
      ]),
      indices: Uint32List.fromList([0, 1, 2, 0, 1, 2]),
    );
    final once = MeshOptimizer.weld(m, epsilon: 0.001);
    final twice = MeshOptimizer.weld(once, epsilon: 0.001);
    expect(twice.vertexCount, once.vertexCount);
    expect(twice.triangleCount, once.triangleCount);
  });
}
