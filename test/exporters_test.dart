import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:structura/export/exporters.dart';
import 'package:structura/model/scan.dart';

/// The OBJ export of a points-only scan (Android before meshing) must contain
/// real geometry — vertices — not just a header. Regression guard for the
/// "CAD says the OBJ file is empty" report.
void main() {
  test('encodeObjCloud writes v records (and colours) for every point', () {
    final cloud = PointCloud(
      positions: Float32List.fromList([0, 0, 0, 1, 0, 0, 0, 1, 0]),
      colors: Uint8List.fromList([255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255]),
    );
    final obj = MeshExporters.encodeObjCloud(cloud, name: 'probe');

    final lines = obj.trim().split('\n');
    final vLines = lines.where((l) => l.startsWith('v ')).toList();
    expect(vLines, hasLength(3), reason: 'one v record per point');
    expect(
        vLines.first, startsWith('v 0.000000 0.000000 0.000000 1.000000'),
        reason: 'position + vertex colour in one record');
    expect(obj, contains('1.000000 0.000000 0.000000 0.000000 1.000000'),
        reason: 'vertex colours present');
    expect(obj, isNot(contains('f ')), reason: 'no faces exist in a point cloud');
    // guard against the old header-only bug: body must be substantial
    expect(obj.length, greaterThan(200));
  });

  test('encodeObj of an EMPTY mesh still produces a parseable file', () {
    final obj = MeshExporters.encodeObj(
      MeshData(positions: Float32List(0), indices: Uint32List(0)),
      name: 'empty',
    );
    expect(obj, contains('# 0 verts'));
  });

  group('DXF plane export (§6.4)', () {
    const wall = ScanPlaneInfo(
      type: 'VERTICAL',
      cx: 1, cy: 1.2, cz: 0,
      nx: 0, ny: 0, nz: 1,
      extentX: 2.0, extentZ: 0.1,
      polygonVertices: 4,
      polygon: [
        0, 0.2, 0, // world-space outline, flat xyz triplets
        2, 0.2, 0,
        2, 2.2, 0,
        0, 2.2, 0,
      ],
    );
    const legacy = ScanPlaneInfo(
      type: 'HORIZONTAL_UPWARD',
      cx: 0, cy: 0, cz: 0,
      nx: 0, ny: 1, nz: 0,
      extentX: 1.0, extentZ: 1.0,
      polygonVertices: 4,
    );

    test('a plane with a polygon exports its real outline as a closed polyline',
        () {
      final dxf = MeshExporters.encodeDxfPlanes([wall]);
      expect(dxf, contains('POLYLINE'));
      expect(dxf, contains('STRUCTURAOutline'));
      expect(dxf, contains('SEQEND'));
      // world vertices survive the round-trip into the entity records
      expect(dxf, contains('0.2000'));
      expect(dxf, contains('2.2000'));
      // the closed flag (70 = 1) is set on the polyline
      expect(RegExp(r'70\n1').hasMatch(dxf), true);
    });

    test('a legacy plane (no polygon) still exports its extent 3DFACE', () {
      final dxf = MeshExporters.encodeDxfPlanes([legacy]);
      expect(dxf, contains('3DFACE'));
      expect(dxf, isNot(contains('POLYLINE')));
    });

    test('both entity kinds coexist for a mixed scan', () {
      final dxf = MeshExporters.encodeDxfPlanes([wall, legacy]);
      expect(dxf, contains('POLYLINE'));
      expect(dxf, contains('3DFACE'));
      expect(dxf, endsWith('0\nENDSEC\n0\nEOF\n'));
    });

    test('plane polygon round-trips through scan metadata json', () {
      final back = ScanPlaneInfo.fromJson(wall.toJson());
      expect(back.polygon.length, 12);
      expect(back.polygon[3], 2.0);
      expect(back.polygon[11], 0.0);
      // legacy metadata without a polygon parses to an empty outline
      final l = ScanPlaneInfo.fromJson(legacy.toJson());
      expect(l.polygon, isEmpty);
    });
  });
}
