import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:structura/export/exporters.dart';
import 'package:structura/model/scan.dart';

/// The OBJ export of a points-only scan (Android before meshing) must contain
/// real geometry — vertices — not just a header. Regression guard for the
/// "CAD says the OBJ file is empty" report.
void main() {
  test('encodePlyCloud states the cloud origin in a comment when known', () {
    final cloud = PointCloud(
      positions: Float32List.fromList([0, 0, 0, 1, 0, 0, 0, 1, 0]),
    );
    String header(Uint8List ply) {
      // latin1 keeps every byte 1:1 and never throws on the binary body.
      final text = latin1.decode(ply);
      return text.substring(0, text.indexOf('end_header') + 'end_header'.length);
    }

    // Known origin: a provenance comment line that answers "is this a
    // LiDAR cloud?" honestly.
    final mesh = MeshExporters.encodePlyCloud(
      cloud,
      origin: PointCloudOrigin.processedMesh,
    );
    final meshHeader = header(mesh);
    expect(
      meshHeader,
      contains('comment cloud origin: processed-mesh; confidence: none'),
    );

    // The native iOS product carries confidence — say so.
    final lidar = MeshExporters.encodePlyCloud(
      PointCloud(
        positions: cloud.positions,
        confidence: Float32List.fromList([1, 0.5, 0]),
      ),
      origin: PointCloudOrigin.lastFrameDepth,
    );
    expect(
      header(lidar),
      contains('comment cloud origin: last-frame-depth; confidence: present'),
    );

    // Unknown origin (old scans): the header is byte-identical to the
    // historical one — no invented statement.
    final plain = MeshExporters.encodePlyCloud(cloud);
    expect(header(plain), isNot(contains('origin')));
    expect(
      header(plain).split('\n').take(3),
      ['ply', 'format binary_little_endian 1.0', 'comment Structura point cloud'],
    );
  });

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
      // R12 3D polyline: POLYLINE flag 70 = 9 (bit 1 closed + bit 8 3D) and
      // every VERTEX flagged 32 — a 2D polyline would flatten the heights.
      final records = _dxfRecords(dxf);
      final poly = records.firstWhere((r) => r.$1 == 'POLYLINE').$2;
      expect(_group(poly, 70), '9');
      final vertexFlags = [
        for (final r in records)
          if (r.$1 == 'VERTEX') _group(r.$2, 70),
      ];
      expect(vertexFlags, everyElement('32'));
      expect(vertexFlags, hasLength(4), reason: 'one flag per outline vertex');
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

    test('header units + LAYER table: every referenced layer is defined', () {
      final dxf = MeshExporters.encodeDxfPlanes([wall, legacy]);
      // units: metres ($INSUNITS 6), metric measurement
      expect(dxf, contains('\$INSUNITS\n70\n6'));
      expect(dxf, contains('\$MEASUREMENT\n70\n1'));
      final records = _dxfRecords(dxf);
      // LAYER table entries (group 2 = name, 62 = colour, 6 = linetype)
      final defined = {
        for (final r in records)
          if (r.$1 == 'LAYER') _group(r.$2, 2),
      };
      expect(defined, containsAll(['STRUCTURA', 'STRUCTURAOutline']));
      for (final r in records) {
        if (r.$1 != 'LAYER') continue;
        expect(_group(r.$2, 70), '0', reason: 'R12 layer flags');
        expect(_group(r.$2, 6), 'CONTINUOUS');
        final colour = int.parse(_group(r.$2, 62));
        expect(colour, inInclusiveRange(1, 255));
      }
      // every layer an entity references (group 8) must be defined
      final referenced = {
        for (final r in records)
          if (r.$1 != 'LAYER' && r.$1 != 'TABLE')
            for (final p in r.$2)
              if (p.$1 == 8) p.$2,
      };
      expect(referenced, isNotEmpty);
      expect(
        defined.containsAll(referenced),
        true,
        reason: 'entities on undefined layers: '
            'referenced=$referenced defined=$defined',
      );
    });

    test('R12 strictness: LTYPE table defines CONTINUOUS; SEQEND names its '
        'layer', () {
      final dxf = MeshExporters.encodeDxfPlanes([wall]);
      final records = _dxfRecords(dxf);

      // Tables in order: LTYPE before LAYER — layers reference CONTINUOUS,
      // so the linetype must exist first, and strict R12 readers reject
      // undefined linetype references.
      final tables = [
        for (final r in records)
          if (r.$1 == 'TABLE') _group(r.$2, 2),
      ];
      expect(tables, ['LTYPE', 'LAYER']);

      final ltypes = [
        for (final r in records)
          if (r.$1 == 'LTYPE') r.$2,
      ];
      expect(ltypes, hasLength(1), reason: 'one CONTINUOUS entry');
      expect(_group(ltypes.first, 2), 'CONTINUOUS');
      expect(_group(ltypes.first, 72), '65', reason: "alignment 'A'");
      expect(_group(ltypes.first, 73), '0', reason: 'solid, no dashes');
      expect(_group(ltypes.first, 40), '0.0');

      // Every layer entry still references the (now defined) linetype.
      for (final r in records) {
        if (r.$1 != 'LAYER') continue;
        expect(_group(r.$2, 6), 'CONTINUOUS');
      }

      // SEQEND records carry the polyline's layer (group 8).
      final seqendLayers = [
        for (final r in records)
          if (r.$1 == 'SEQEND') _group(r.$2, 8),
      ];
      expect(seqendLayers, isNotEmpty);
      expect(seqendLayers, everyElement('STRUCTURAOutline'));
    });

    test('the 3DFACE extent rectangle follows the plane basis', () {
      const floor = ScanPlaneInfo(
        type: 'HORIZONTAL_UPWARD',
        cx: 0, cy: 0, cz: 0,
        nx: 0, ny: 1, nz: 0,
        extentX: 4, extentZ: 3.2,
        polygonVertices: 4,
        polygon: [-2, 0, -1.6, 2, 0, -1.6, 2, 0, 1.6, -2, 0, 1.6],
      );
      const wall = ScanPlaneInfo(
        type: 'VERTICAL',
        cx: 0, cy: 1.3, cz: 1.6,
        nx: 0, ny: 0, nz: 1,
        extentX: 4, extentZ: 2.6,
        polygonVertices: 4,
        polygon: [-2, 0, 1.6, 2, 0, 1.6, 2, 2.6, 1.6, -2, 2.6, 1.6],
      );
      final faces = [
        for (final r in _dxfRecords(MeshExporters.encodeDxfPlanes([floor, wall])))
          if (r.$1 == '3DFACE') _faceCorners(r.$2),
      ];
      expect(faces, hasLength(2));

      // The wall stands upright: four DISTINCT corners spanning y 0..2.6 at
      // z 1.6 (the old tangent frame collapsed all four into one point).
      final wallFace = faces[1];
      expect(wallFace, hasLength(4), reason: 'corners must be distinct');
      expect(wallFace, {
        (-2.0, 0.0, 1.6),
        (2.0, 0.0, 1.6),
        (2.0, 2.6, 1.6),
        (-2.0, 2.6, 1.6),
      });

      // The floor lies flat: spans world X and world Z like its outline.
      final floorFace = faces[0];
      expect(floorFace, {
        (-2.0, 0.0, -1.6),
        (2.0, 0.0, -1.6),
        (2.0, 0.0, 1.6),
        (-2.0, 0.0, 1.6),
      });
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

/// Parsed group-code/value pairs of the ASCII R12 DXF the encoders write
/// (strictly alternating `code` / `value` lines).
List<(int, String)> _dxfPairs(String dxf) {
  final lines = dxf.split('\n');
  final pairs = <(int, String)>[];
  for (var i = 0; i + 1 < lines.length; i += 2) {
    pairs.add((int.parse(lines[i]), lines[i + 1]));
  }
  return pairs;
}

/// The DXF as records: each (record name, its pairs after the code-0 tag) —
/// POLYLINE, VERTEX, 3DFACE, LAYER, …
List<(String, List<(int, String)>)> _dxfRecords(String dxf) {
  final records = <(String, List<(int, String)>)>[];
  for (final p in _dxfPairs(dxf)) {
    if (p.$1 == 0) {
      records.add((p.$2, []));
    } else {
      records.last.$2.add(p);
    }
  }
  return records;
}

/// The value of group [code] in a record's pairs.
String _group(List<(int, String)> pairs, int code) =>
    pairs.firstWhere((p) => p.$1 == code).$2;

/// A 3DFACE's four corners (vtx0..vtx3 = groups 10..13 + 20/30 offsets) as
/// world-space xyz records.
Set<(double, double, double)> _faceCorners(List<(int, String)> face) => {
      for (var i = 10; i <= 13; i++)
        (
          double.parse(_group(face, i)),
          double.parse(_group(face, i + 10)),
          double.parse(_group(face, i + 20)),
        ),
    };
