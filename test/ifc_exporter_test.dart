import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:structura/export/ifc_exporter.dart';
import 'package:structura/model/scan.dart';

const _wall = ScanPlaneInfo(
  type: 'VERTICAL',
  cx: 1,
  cy: 1.2,
  cz: 0,
  nx: 0,
  ny: 0,
  nz: 1,
  extentX: 2.0,
  extentZ: 0.1,
  polygonVertices: 4,
  polygon: [
    0, 0.2, 0, // world-space outline, flat xyz triplets (CCW from +normal)
    2, 0.2, 0,
    2, 2.2, 0,
    0, 2.2, 0,
  ],
);

const _legacyFloor = ScanPlaneInfo(
  type: 'HORIZONTAL_UPWARD',
  cx: 0,
  cy: 0,
  cz: 0,
  nx: 0,
  ny: 1,
  nz: 0,
  extentX: 1.0,
  extentZ: 1.0,
  polygonVertices: 4, // outline never recorded → extent rectangle fallback
);

Scan _scan({
  List<ScanPlaneInfo> planes = const [],
  ScanGeo? geo,
  String name = 'probe',
}) =>
    Scan(
      id: 'scan-ifc',
      createdAt: DateTime.utc(2026, 1, 15, 10, 30),
      quality: CaptureQuality.lidar,
      mesh: MeshData(positions: Float32List(0), indices: Uint32List(0)),
      planes: planes,
      geo: geo,
      name: name,
    );

ScanGeo _geo() => ScanGeo(
      latitude: 48.8584,
      longitude: 2.2945,
      altitude: 33.0,
      horizontalAccuracy: 4.0,
      headingDegrees: 90,
      worldYawOffsetDegrees: 90,
      capturedAt: DateTime.utc(2026, 1, 15, 10, 30),
    );

/// The STEP file is ASCII-only by construction.
String _text(Uint8List bytes) => String.fromCharCodes(bytes);

void main() {
  group('IFC 4x3 STEP envelope', () {
    final text = _text(encodeIfcPlanes(_scan(planes: [_wall])));

    test('header, schema and balanced sections', () {
      expect(text, startsWith('ISO-10303-21;\n'));
      expect(text, contains("FILE_SCHEMA(('IFC4X3_ADD2'));"));
      expect(text, contains("FILE_NAME('Structura probe.ifc'"));
      expect(text, contains('2026-01-15T10:30:00'));
      expect('ENDSEC;'.allMatches(text).length, 2, reason: 'HEADER + DATA');
      expect('DATA;'.allMatches(text).length, 1);
      expect(text, endsWith('ENDSEC;\nEND-ISO-10303-21;\n'));
    });

    test('non-ASCII names are \\X2-escaped, output stays pure ASCII', () {
      final t = _text(encodeIfcPlanes(_scan(planes: [_wall], name: 'Café')));
      expect(t, contains(r'\X2\00E9\X0\'), reason: 'é escaped');
      expect(t.codeUnits.any((c) => c > 127), isFalse);
    });

    test('deterministic bytes (stable ids, GUIDs and timestamps)', () {
      expect(
        encodeIfcPlanes(_scan(planes: [_wall, _legacyFloor])),
        encodeIfcPlanes(_scan(planes: [_wall, _legacyFloor])),
      );
    });

    test('FILE_DESCRIPTION states the saved cloud origin when known', () {
      // The IFC carries PLANES, not the point cloud — the provenance
      // sentence keeps a reader from assuming the cloud travelled with it.
      final originScan = _scan(planes: [_wall])
        ..pointCloud = PointCloud(
          positions: Float32List.fromList([0, 0, 0, 1, 0, 0]),
        )
        ..pointCloudOrigin = PointCloudOrigin.processedMesh;
      final withOrigin = _text(encodeIfcPlanes(originScan));
      expect(
        withOrigin,
        contains('Structura structural planes as 0.05 m solids. '
            'Saved point cloud (not in this file): '
            'derived from the processed mesh (2 points), no confidence values'),
      );

      // Unknown origin (old scans): the historical line, byte-identical.
      final without = _text(encodeIfcPlanes(_scan(planes: [_wall])));
      expect(
        without,
        contains("FILE_DESCRIPTION(('Structura structural planes as "
            "0.05 m solids'),'2;1');"),
      );
      expect(without.contains('Saved point cloud'), isFalse);
    });
  });

  group('IFC spatial structure', () {
    test('one IfcBuildingElementProxy per plane, project→building→storey', () {
      final text = _text(encodeIfcPlanes(_scan(planes: [_wall, _legacyFloor])));
      expect('IFCBUILDINGELEMENTPROXY('.allMatches(text).length, 2);
      expect(text, contains('IFCPROJECT('));
      expect(text, contains('IFCBUILDING('));
      expect(text, contains('IFCBUILDINGSTOREY('));
      expect(text, contains('IFCRELCONTAINEDINSPATIALSTRUCTURE('));
      expect(text, contains('.METRE.'), reason: 'SI length unit');
      expect(text, contains('.RADIAN.'), reason: 'SI plane angle unit');
      expect(text, contains('.USERDEFINED.'), reason: 'PredefinedType');
      expect(text, contains("'Structura plane'"), reason: 'ObjectType');
      expect(text, contains("'Wall'"), reason: 'Name = surface kind');
    });

    test('geotagged scan + includeLocation: IfcSite with '
        'RefLatitude/RefLongitude/RefElevation', () {
      final text = _text(
        encodeIfcPlanes(
          _scan(planes: [_wall], geo: _geo()),
          includeLocation: true,
        ),
      );
      expect(text, contains('IFCSITE('));
      expect(text, contains('(48,51,30,240000)'), reason: '48.8584° N');
      expect(text, contains('(2,17,40,200000)'), reason: '2.2945° E');
      expect(text, contains('33.0'), reason: 'RefElevation in metres');
      expect(
        'IFCRELAGGREGATES('.allMatches(text).length,
        3,
        reason: 'project→site→building→storey',
      );
    });

    test('untagged scan: no IfcSite, building hangs straight off the project',
        () {
      final text = _text(encodeIfcPlanes(_scan(planes: [_wall])));
      expect(text.contains('IFCSITE('), isFalse);
      expect(
        'IFCRELAGGREGATES('.allMatches(text).length,
        2,
        reason: 'project→building, building→storey',
      );
    });
  });

  group('IFC location is opt-in (same gate as the PDF report / review bundle)',
      () {
    test('geotagged scan WITHOUT the flag: no IfcSite and no position', () {
      final text = _text(encodeIfcPlanes(_scan(planes: [_wall], geo: _geo())));
      expect(text.contains('IFCSITE('), isFalse);
      expect(text.contains('RefLatitude'), isFalse);
      expect(text.contains('(48,51,30,240000)'), isFalse);
      expect(text.contains('(2,17,40,200000)'), isFalse);
      expect(
        'IFCRELAGGREGATES('.allMatches(text).length,
        2,
        reason: 'project→building, building→storey — as on an untagged scan',
      );
    });

    test('flag OFF on a geotagged scan is byte-identical to an un-geotagged '
        'export of the same planes', () {
      expect(
        encodeIfcPlanes(_scan(planes: [_wall, _legacyFloor], geo: _geo())),
        encodeIfcPlanes(_scan(planes: [_wall, _legacyFloor])),
      );
    });

    test('flag ON on an un-geotagged scan changes nothing', () {
      expect(
        encodeIfcPlanes(_scan(planes: [_wall]), includeLocation: true),
        encodeIfcPlanes(_scan(planes: [_wall])),
      );
    });

    test('the flag defaults to OFF', () {
      final byDefault = encodeIfcPlanes(_scan(planes: [_wall], geo: _geo()));
      expect(_text(byDefault).contains('IFCSITE('), isFalse);
    });
  });

  group('IFC geometric representation context', () {
    test('TrueNorth is a 2-ratio IfcDirection (0,1) — the where-rule forbids '
        'a third ratio', () {
      final text = _text(encodeIfcPlanes(_scan(planes: [_wall])));
      // The context is the only entity that takes a TrueNorth: its LAST
      // argument is the reference to the direction.
      final context = RegExp(
        r'IFCGEOMETRICREPRESENTATIONCONTEXT\([^;]*\);',
      ).firstMatch(text)![0]!;
      final refs = RegExp(r'#\d+').allMatches(context).toList();
      final northRef = refs.last[0]!;
      final north = RegExp(
        '${RegExp.escape('$northRef=IFCDIRECTION((')}([^)]*)\\)\\);',
      ).firstMatch(text)!;
      final ratios = north.group(1)!.split(',');
      expect(ratios, hasLength(2), reason: 'exactly 2 ratios for TrueNorth');
      expect(ratios.map(double.parse), [0.0, 1.0]);
      // Pinned literally, so a regression to three ratios cannot hide.
      expect(text, contains('IFCDIRECTION((0.,1.0));'));
      expect(text, isNot(contains('IFCDIRECTION((0.,1.0,0.))')));
    });
  });

  group('IFC plane geometry', () {
    test('IfcCartesianPoints round-trip the polygon within 1e-6', () {
      final text = _text(encodeIfcPlanes(_scan(planes: [_wall])));
      final pts = RegExp(r'IFCCARTESIANPOINT\(\(([^)]+)\)\)')
          .allMatches(text)
          .map((m) => m.group(1)!.split(',').map(double.parse).toList())
          .toList();
      // 1 context origin + 4 boundary vertices + 4 extruded top vertices.
      expect(pts.length, 9);
      for (var i = 0; i < _wall.polygon.length; i += 3) {
        final hit = pts.any(
          (p) =>
              (p[0] - _wall.polygon[i]).abs() < 1e-6 &&
              (p[1] - _wall.polygon[i + 1]).abs() < 1e-6 &&
              (p[2] - _wall.polygon[i + 2]).abs() < 1e-6,
        );
        expect(hit, isTrue, reason: 'boundary vertex ${i ~/ 3} survives');
      }
    });

    test('a legacy plane (no polygon) builds its 4-corner extent rectangle',
        () {
      final text = _text(encodeIfcPlanes(_scan(planes: [_legacyFloor])));
      expect(
        RegExp('IFCCARTESIANPOINT').allMatches(text).length,
        9,
        reason: '1 origin + 4 bottom + 4 top',
      );
      expect('IFCBUILDINGELEMENTPROXY('.allMatches(text).length, 1);
    });

    test('each plane is a closed 0.05 m solid brep with fan-triangulated caps',
        () {
      final text = _text(encodeIfcPlanes(_scan(planes: [_wall])));
      expect('IFCFACETEDBREP('.allMatches(text).length, 1);
      expect('IFCCLOSEDSHELL('.allMatches(text).length, 1);
      expect(
        'IFCFACE('.allMatches(text).length,
        8,
        reason: '2 top + 2 bottom cap triangles, 4 side quads',
      );
      expect('IFCPOLYLOOP('.allMatches(text).length, 8);
      expect(text, contains("'Body','Brep'"));
    });

    test('empty plane list: still a valid file with zero proxies', () {
      final text = _text(encodeIfcPlanes(_scan()));
      expect(text.contains('IFCBUILDINGELEMENTPROXY'), isFalse);
      expect(
        text.contains('IFCRELCONTAINEDINSPATIALSTRUCTURE'),
        isFalse,
        reason: 'the relationship needs ≥1 element, so it is omitted',
      );
      expect(text, contains('IFCPROJECT('));
      expect(text, contains('IFCBUILDINGSTOREY('));
      expect('ENDSEC;'.allMatches(text).length, 2);
      expect(text, endsWith('ENDSEC;\nEND-ISO-10303-21;\n'));
    });
  });
}
