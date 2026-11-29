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
}
