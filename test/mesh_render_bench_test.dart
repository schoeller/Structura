// Benchmarks the mesh painter's rasterization: the legacy per-triangle
// drawPath painter vs the batched drawVertices / drawRawPoints renderer.
//
// Absolute timings vary by machine, so nothing is asserted on them — the test
// only prints the comparison table and asserts the batch carries exactly one
// vertex triple per mesh triangle (golden-free; the benchmark heightfield is
// built fully front-facing to the orbit camera, so nothing is back-face
// culled and every mesh triangle must reach the GPU call).

// Bench output is the point of this test.
// ignore_for_file: avoid_print

import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:structura/model/scan.dart';
import 'package:structura/ui/mesh_render.dart';
import 'package:vector_math/vector_math_64.dart' as vm;

/// A gently bumpy n×n grid in the XZ plane (height along Y) — n² × 2
/// triangles, all front-facing to the orbit camera at yaw 0.6 / pitch 0.5,
/// so nothing is culled and the batch must carry every mesh triangle.
MeshData _heightfield(int cellsPerSide) {
  final n = cellsPerSide;
  final positions = Float32List((n + 1) * (n + 1) * 3);
  var p = 0;
  for (var gz = 0; gz <= n; gz++) {
    for (var gx = 0; gx <= n; gx++) {
      final x = gx / n * 10 - 5;
      final z = gz / n * 10 - 5;
      positions[p++] = x;
      positions[p++] = 0.15 * math.sin(x * 1.3) * math.cos(z * 0.9);
      positions[p++] = z;
    }
  }
  final indices = Uint32List(n * n * 6);
  var t = 0;
  for (var gz = 0; gz < n; gz++) {
    for (var gx = 0; gx < n; gx++) {
      final v00 = gz * (n + 1) + gx;
      final v10 = v00 + 1;
      final v01 = v00 + n + 1;
      final v11 = v01 + 1;
      // CCW seen from above (+Y)
      indices[t++] = v00;
      indices[t++] = v10;
      indices[t++] = v11;
      indices[t++] = v00;
      indices[t++] = v11;
      indices[t++] = v01;
    }
  }
  return MeshData(positions: positions, indices: indices);
}

Scan _scanOf(MeshData mesh) => Scan(
      id: 'mesh-render-bench',
      createdAt: DateTime(2026),
      quality: CaptureQuality.unknown,
      mesh: mesh,
    );

MeshFrame _frameFor(MeshData mesh) {
  final (bmin, bmax) = mesh.bounds();
  return MeshFrame.build(
    boundsMin: bmin,
    boundsMax: bmax,
    size: const ui.Size(1200, 1200),
    yaw: 0.6,
    pitch: 0.5,
    distance: 1.0,
    pan: vm.Vector2.zero(),
  );
}

/// Best-of-[reps] wall time (µs) of record + paint for the OLD approach: one
/// drawPath per triangle, everything allocated per call — verbatim pre-batch
/// behaviour.
double _timeLegacy(MeshData mesh, MeshFrame frame, {required int reps}) {
  var best = double.infinity;
  for (var i = 0; i < reps; i++) {
    final rec = ui.PictureRecorder();
    final canvas = ui.Canvas(rec);
    final sw = Stopwatch()..start();
    paintTrianglesPerPathLegacy(
      canvas,
      mesh,
      frame,
      wire: false,
      heat: false,
      heatBaseArgb: 0xFF33CC88,
    );
    rec.endRecording();
    best = math.min(best, sw.elapsedMicroseconds.toDouble());
  }
  return best;
}

/// Best-of-[reps] wall time (µs) of record + paint for the NEW approach.
double _timeBatched(
  MeshData mesh,
  MeshFrame frame,
  Scan scan,
  ShadeMode mode, {
  required int reps,
}) {
  var best = double.infinity;
  for (var i = 0; i < reps; i++) {
    final rec = ui.PictureRecorder();
    final canvas = ui.Canvas(rec);
    final sw = Stopwatch()..start();
    MeshRender.paintTriangles(canvas, mesh, frame, mode: mode, scan: scan);
    rec.endRecording();
    best = math.min(best, sw.elapsedMicroseconds.toDouble());
  }
  return best;
}

/// Best-of-[reps] wall time (µs) of the wireframe alternative: one Path with
/// every edge segment, drawn with a single drawPath.
double _timeWireSinglePath(MeshData mesh, MeshFrame frame, {required int reps}) {
  var best = double.infinity;
  for (var i = 0; i < reps; i++) {
    final rec = ui.PictureRecorder();
    final canvas = ui.Canvas(rec);
    final sw = Stopwatch()..start();
    paintWireframeSinglePath(canvas, mesh, frame);
    rec.endRecording();
    best = math.min(best, sw.elapsedMicroseconds.toDouble());
  }
  return best;
}

double _ms(double micros) => micros / 1000;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('mesh paint benchmark: legacy per-triangle drawPath vs batched GPU call',
      () {
    final rows = <String>[
      'paint wall time @1200×1200, best of 3 runs',
      'triangles | legacy drawPath | batched drawVertices | speed-up | '
          'wire lines batch | wire single Path',
    ];
    for (final cells in const [173, 316]) {
      final mesh = _heightfield(cells); // 59,858 / 199,712 triangles
      final scan = _scanOf(mesh);
      final frame = _frameFor(mesh);

      // JIT warm-up, untimed.
      _timeLegacy(mesh, frame, reps: 1);
      _timeBatched(mesh, frame, scan, ShadeMode.solid, reps: 1);
      _timeBatched(mesh, frame, scan, ShadeMode.wireframe, reps: 1);
      _timeWireSinglePath(mesh, frame, reps: 1);

      final legacyUs = _timeLegacy(mesh, frame, reps: 3);
      final solidUs = _timeBatched(mesh, frame, scan, ShadeMode.solid, reps: 3);
      final wireLinesUs =
          _timeBatched(mesh, frame, scan, ShadeMode.wireframe, reps: 3);
      final wirePathUs = _timeWireSinglePath(mesh, frame, reps: 3);

      // Golden-free anchor: the heightfield is fully front-facing, so the
      // batch must hand exactly one vertex triple (and colour) per mesh
      // triangle to drawVertices.
      final batch = MeshRender.prepareTriangles(
        mesh,
        frame,
        mode: ShadeMode.solid,
        scan: scan,
      );
      expect(
        batch.triangleCount,
        mesh.triangleCount,
        reason: 'every mesh triangle must reach drawVertices',
      );
      expect(batch.vertexCount, mesh.triangleCount * 3);
      expect(batch.colors!.length, mesh.triangleCount * 3);
      final wireBatch = MeshRender.prepareTriangles(
        mesh,
        frame,
        mode: ShadeMode.wireframe,
      );
      expect(wireBatch.triangleCount, mesh.triangleCount);
      expect(wireBatch.positions.length, mesh.triangleCount * 12);

      rows.add('${mesh.triangleCount} triangles | '
          '${_ms(legacyUs).toStringAsFixed(1)} ms | '
          '${_ms(solidUs).toStringAsFixed(1)} ms | '
          '${(legacyUs / solidUs).toStringAsFixed(1)}× | '
          '${_ms(wireLinesUs).toStringAsFixed(1)} ms | '
          '${_ms(wirePathUs).toStringAsFixed(1)} ms');
    }
    print(rows.join('\n'));
  });

  test('a smaller mesh painted after a larger one is sorted correctly', () {
    // The depth sort reuses one scratch buffer sized for the largest mesh
    // painted so far. It must only sort the live prefix: stale entries past
    // the current triangle count hold indices of the earlier, larger mesh
    // and used to be sorted into the live slots (RangeError on the index
    // buffer of the smaller mesh).
    final big = _heightfield(200); // 80,000 triangles
    final small = _heightfield(100); // 20,000 triangles
    MeshRender.prepareTriangles(big, _frameFor(big), mode: ShadeMode.solid);
    for (final mode in [ShadeMode.solid, ShadeMode.wireframe]) {
      final batch = MeshRender.prepareTriangles(
        small,
        _frameFor(small),
        mode: mode,
      );
      expect(batch.triangleCount, small.triangleCount);
    }
    // And the larger one still paints correctly afterwards.
    final again = MeshRender.prepareTriangles(
      big,
      _frameFor(big),
      mode: ShadeMode.solid,
    );
    expect(again.triangleCount, big.triangleCount);
  });
}
