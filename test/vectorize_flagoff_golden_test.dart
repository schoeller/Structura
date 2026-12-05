// Golden: with `vectorizePlanes` OFF, all existing output stays byte-identical.
//
// The digests below were captured from the pre-vectorize code (commit
// ea7d7fe) on deterministic inputs: a fixed noisy floor+two-walls mesh run
// through the real ScanProcessor, and the same scan's DXF/IFC encoders.
// Regenerate by checking out that commit and running the same test with the
// digests printed (see the probe snippet in git history).
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:crypto/crypto.dart';
import 'package:structura/capture/capture_channel.dart' show MeshCodec;
import 'package:structura/export/exporters.dart';
import 'package:structura/export/ifc_exporter.dart';
import 'package:structura/mesh/scan_processor.dart';
import 'package:structura/model/scan.dart';

String _sha(List<int> b) => sha256.convert(b).toString();

/// Deterministic raw "room" mesh: floor + 2 walls as 9×9-vertex grids,
/// ±1 cm of fixed hash noise (same construction as test/straighten_test.dart).
MeshData rawRoomMesh() {
  const steps = 8;
  const step = 0.25;
  final base = <double>[];
  final idx = <int>[];

  void grid(
    double Function(int i, int j) x,
    double Function(int i, int j) y,
    double Function(int i, int j) z,
  ) {
    final start = base.length ~/ 3;
    for (var i = 0; i <= steps; i++) {
      for (var j = 0; j <= steps; j++) {
        base..add(x(i, j))..add(y(i, j))..add(z(i, j));
      }
    }
    for (var i = 0; i < steps; i++) {
      for (var j = 0; j < steps; j++) {
        final a = start + i * (steps + 1) + j;
        final b = start + (i + 1) * (steps + 1) + j;
        final c = start + i * (steps + 1) + j + 1;
        final d = start + (i + 1) * (steps + 1) + j + 1;
        idx..add(a)..add(b)..add(c)..add(b)..add(d)..add(c);
      }
    }
  }

  grid((i, j) => -1 + i * step, (_, __) => 0, (_, j) => -1 + j * step);
  grid((_, __) => 1, (_, j) => j * step, (i, _) => -1 + i * step);
  grid((i, _) => -1 + i * step, (_, j) => j * step, (_, __) => 1);

  double hash01(int i, int c) {
    final s = math.sin(i * 12.9898 + c * 78.233) * 43758.5453;
    return s - s.floorToDouble();
  }

  final noisy = Float32List(base.length);
  for (var v = 0; v < base.length ~/ 3; v++) {
    noisy[v * 3] = base[v * 3] + 0.01 * (2 * hash01(v, 1) - 1);
    noisy[v * 3 + 1] = base[v * 3 + 1] + 0.01 * (2 * hash01(v, 2) - 1);
    noisy[v * 3 + 2] = base[v * 3 + 2] + 0.01 * (2 * hash01(v, 3) - 1);
  }
  final colors = Uint8List((base.length ~/ 3) * 4);
  for (var i = 0; i < colors.length; i++) {
    colors[i] = 200;
  }
  return MeshData(
    positions: noisy,
    indices: Uint32List.fromList(idx),
    colors: colors,
  );
}

/// Floor tilted 2°, wall x=+1 2° out of vertical, wall z=+1 exact — fixed
/// detected-plane records (same construction as test/straighten_test.dart).
List<ScanPlaneInfo> roomPlanes() {
  const deg = math.pi / 180.0;
  final s2 = math.sin(2 * deg), c2 = math.cos(2 * deg);
  ScanPlaneInfo plane(String type, List<double> c, List<double> n) =>
      ScanPlaneInfo(
        type: type,
        cx: c[0],
        cy: c[1],
        cz: c[2],
        nx: n[0],
        ny: n[1],
        nz: n[2],
        extentX: 2,
        extentZ: 2,
        polygonVertices: 0,
      );
  return [
    plane('HORIZONTAL_UPWARD', [0, 0, 0], [s2, c2, 0]),
    plane('VERTICAL', [1, 1, 0], [-c2, s2, 0]),
    plane('VERTICAL', [0, 1, 1], [0, 0, 1]),
  ];
}

Scan goldenScan({MeshData? mesh}) => Scan(
      id: 'golden-flag-off',
      createdAt: DateTime.utc(2026, 1, 1, 12, 30),
      quality: CaptureQuality.lidar,
      name: 'Golden probe',
      preset: ScanPreset.room,
      gravityAligned: true,
      mesh: mesh ?? rawRoomMesh(),
      planes: roomPlanes(),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('flag OFF: processing output is byte-identical', () async {
    final processed = await ScanProcessor.process(goldenScan());
    expect(
      _sha(MeshCodec.encodeMesh(processed.mesh)),
      'c46fb3a303206cfde6f686581742c4278288edfb2192ef650d31707af78f8647',
      reason: 'ScanProcessor.process with vectorizePlanes OFF must not '
          'change the cleaned mesh by a single byte',
    );
    // Flag OFF fits nothing: no vector objects ride on the scan.
    expect(processed.primitives, isNull);
  });

  test('flag OFF: DXF output is byte-identical', () {
    final dxf = MeshExporters.encodeDxfPlanes(roomPlanes());
    expect(
      _sha(utf8.encode(dxf)),
      // Digest updated by the DXF R12 correctness fix (3D polylines, plane-
      // basis 3DFACE rectangles, HEADER units + LAYER table) and again by the
      // strict-R12 fix (LTYPE table defining CONTINUOUS, SEQEND layer code):
      // the file format itself changed, not the vectorize flag's behaviour.
      'a0f912f3d8bdbaa51151b2f3869a0c519d49751723daf534afce51f3158019fb',
      reason: 'the DXF plane deliverable is untouched by the vectorize flag',
    );
  });

  test('flag OFF: IFC output is byte-identical', () {
    final ifc = encodeIfcPlanes(goldenScan());
    expect(
      _sha(ifc),
      // Digest updated by the TrueNorth fix: the direction now carries the
      // two ratios the IFC where-rule requires ((0.,1.0) — it was
      // (0.,1.0,0.)); that line is the only byte that changed.
      'c471d72111cad5e43931aa29a802658b9ba0ee0fbc9fe8fbc0f2fa0a7bd7ea8e',
      reason: 'the IFC 4x3 plane deliverable is untouched by the vectorize '
          'flag',
    );
  });
}
