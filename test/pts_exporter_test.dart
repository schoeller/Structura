import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:structura/export/export_service.dart';
import 'package:structura/export/exporters.dart';
import 'package:structura/export/pts_exporter.dart';
import 'package:structura/model/scan.dart';

Scan _scan({
  PointCloud? cloud,
  MeshData? mesh,
  String id = 'scan-42',
  PointCloudOrigin? origin,
}) =>
    Scan(
      id: id,
      createdAt: DateTime.utc(2026, 1, 15, 10, 30),
      quality: CaptureQuality.lidar,
      mesh: mesh ?? MeshData(positions: Float32List(0), indices: Uint32List(0)),
      pointCloud: cloud,
    )..pointCloudOrigin = origin;

/// Three mm-exact points (float32-exact coordinates, primary colours), the
/// confidence values the iOS last-frame cloud would carry.
PointCloud _cloud({bool colors = true, bool confidence = true}) => PointCloud(
      positions: Float32List.fromList([
        10.125, -2.5, 30.0625, //
        10.5, -2.25, 30.25, //
        10.375, -2.375, 30.125,
      ]),
      colors: colors
          ? Uint8List.fromList([
              255, 0, 0, 255, //
              0, 255, 0, 255, //
              0, 0, 255, 255,
            ])
          : null,
      confidence: confidence ? Float32List.fromList([0.5, 1.0, 0.0]) : null,
    );

/// The file split into lines (byte-wise: the export is plain ASCII).
List<String> _lines(String pts) => pts.split('\n');

/// The provenance comment block (every line after the points).
List<String> _comments(String pts, int count) {
  final lines = _lines(pts);
  return lines.sublist(1 + count).where((l) => l.isNotEmpty).toList();
}

void main() {
  group('PTS structure', () {
    final pts = encodePtsPointCloud(
      _scan(cloud: _cloud(), origin: PointCloudOrigin.fusedDepth),
    );
    final lines = _lines(pts);

    test('line 1 is the point count, then one line per point', () {
      expect(lines.first, '3', reason: 'the PTS count line');
      final pointLines = lines.sublist(1, 1 + 3);
      for (final l in pointLines) {
        expect(l.split(' ').length, 7, reason: 'x y z i r g b — 7 columns');
      }
      expect(
        lines.skip(1 + 3).every((l) => l.isEmpty || l.startsWith('// ')),
        isTrue,
        reason: 'everything after the points is the comment block',
      );
    });

    test('points round-trip byte-wise: coordinates, intensity, colour', () {
      final src = _cloud();
      final pointLines = lines.sublist(1, 1 + 3);
      final expectedIntensity = [(0.5 * 255).round(), 255, 0];
      for (var i = 0; i < 3; i++) {
        final cols = pointLines[i].split(' ');
        expect(cols.length, 7);
        expect(
          double.parse(cols[0]),
          closeTo(src.positions[i * 3], 1e-6),
          reason: 'x, metre',
        );
        expect(
          double.parse(cols[1]),
          closeTo(src.positions[i * 3 + 1], 1e-6),
          reason: 'y, metre',
        );
        expect(
          double.parse(cols[2]),
          closeTo(src.positions[i * 3 + 2], 1e-6),
          reason: 'z, metre',
        );
        expect(
          int.parse(cols[3]),
          expectedIntensity[i],
          reason: 'confidence scaled to 0-255',
        );
        expect(
          [int.parse(cols[4]), int.parse(cols[5]), int.parse(cols[6])],
          [
            src.colors[i * 4],
            src.colors[i * 4 + 1],
            src.colors[i * 4 + 2],
          ],
          reason: 'rgb 0-255 unchanged',
        );
      }
    });

    test('the provenance block states unit, colour, intensity and origin', () {
      final c = _comments(pts, 3).join('\n');
      expect(c, contains('// Structura point cloud'));
      expect(c, contains('// unit: metre'));
      expect(c, contains('// colour: rgb'));
      expect(c, contains('// intensity: confidence 0-255'));
      expect(c, contains('// origin: fused-depth'));
    });

    test('encoding is deterministic (no Random, no wall clock)', () {
      expect(
        encodePtsPointCloud(_scan(cloud: _cloud())),
        encodePtsPointCloud(_scan(cloud: _cloud())),
      );
    });
  });

  group('PTS honesty rules', () {
    test('unknown origin: no origin line, everything else byte-identical', () {
      final unknown = encodePtsPointCloud(_scan(cloud: _cloud()));
      final known = encodePtsPointCloud(
        _scan(cloud: _cloud(), origin: PointCloudOrigin.processedMesh),
      );
      expect(unknown, isNot(contains('// origin:')));
      // The known-origin file differs ONLY by the origin comment line.
      expect(
        known,
        unknown.replaceFirst(
          '// intensity: confidence 0-255\n',
          '// intensity: confidence 0-255\n// origin: processed-mesh\n',
        ),
      );
      // Each known origin is named with its wire name.
      expect(
        encodePtsPointCloud(
          _scan(cloud: _cloud(), origin: PointCloudOrigin.lastFrameDepth),
        ),
        contains('// origin: last-frame-depth'),
      );
      expect(
        encodePtsPointCloud(
          _scan(cloud: _cloud(), origin: PointCloudOrigin.fusedDepth),
        ),
        contains('// origin: fused-depth'),
      );
    });

    test('no colour → 4 columns, colour: none — no invented white', () {
      final pts = encodePtsPointCloud(_scan(cloud: _cloud(colors: false)));
      final firstPoint = _lines(pts)[1].split(' ');
      expect(firstPoint.length, 4, reason: 'x y z i only');
      expect(_comments(pts, 3).join('\n'), contains('// colour: none'));
      expect(_comments(pts, 3).join('\n'), isNot(contains('colour: rgb')));
    });

    test('no confidence → intensity column 0 and stated as none', () {
      // The usual saved cloud: processed mesh vertices carry no confidence.
      // The column stays (the layout is fixed per file) but every value is 0
      // and the block says "none" — never a faked plausible value.
      final pts = encodePtsPointCloud(
        _scan(
          cloud: _cloud(confidence: false),
          origin: PointCloudOrigin.processedMesh,
        ),
      );
      final pointLines = _lines(pts).sublist(1, 1 + 3);
      for (final l in pointLines) {
        expect(int.parse(l.split(' ')[3]), 0, reason: 'intensity none → 0');
      }
      expect(
        _comments(pts, 3).join('\n'),
        contains('// intensity: none'),
      );
    });

    test('no point cloud → mesh vertices, the same source as LAS', () {
      final mesh = MeshData(
        positions: Float32List.fromList([0, 0, 0, 1, 0, 0]),
        indices: Uint32List.fromList([0, 1, 1]),
      );
      final pts = encodePtsPointCloud(_scan(mesh: mesh));
      expect(_lines(pts).first, '2', reason: 'mesh vertex count');
      final firstPoint = _lines(pts)[1].split(' ');
      expect(firstPoint.length, 4, reason: 'mesh colours absent → x y z i');
      expect(double.parse(firstPoint[0]), 0);
      expect(double.parse(firstPoint[1]), 0);
      expect(double.parse(firstPoint[2]), 0);
    });

    test('an empty cloud is an honest 0-count file', () {
      final pts = encodePtsPointCloud(_scan());
      expect(_lines(pts).first, '0');
      expect(_comments(pts, 0).join('\n'), contains('// colour: none'));
    });

    test('a NaN point fails typed, naming the point (no NaN lines)', () {
      expect(
        () => encodePtsPointCloud(
          _scan(
            cloud: PointCloud(
              positions: Float32List.fromList([1, 2, 3, double.nan, 0, 0]),
            ),
          ),
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            allOf(contains('finite'), contains('point 1')),
          ),
        ),
      );
    });
  });

  group('PTS export sheet entry', () {
    test('PTS is offered, next to LAS, with the points-only gate', () {
      expect(ExportService.offered, contains(ExportFormat.pts));
      expect(
        ExportService.offered.indexOf(ExportFormat.pts),
        6,
        reason: 'right after LAS',
      );
      expect(ExportFormat.pts.ext, 'pts');
      expect(ExportFormat.pts.label, 'PTS point cloud (.pts)');
      // Same gate as LAS: points-only by definition.
      expect(
        ExportService.disabledReason(_scan(cloud: _cloud()), ExportFormat.pts),
        isNull,
      );
      expect(
        ExportService.disabledReason(_scan(), ExportFormat.pts),
        'No points in this scan',
      );
    });

    test('the summary line states the point count and the cloud origin', () {
      expect(
        ExportService.ptsExportSummary(
          _scan(cloud: _cloud(), origin: PointCloudOrigin.fusedDepth),
          ExportFormat.pts,
        ),
        'PTS: 3 points, cloud origin: fused-depth',
      );
      // Unknown origin stays unknown: only the count, nothing guessed.
      expect(
        ExportService.ptsExportSummary(_scan(cloud: _cloud()), ExportFormat.pts),
        'PTS: 3 points',
      );
      // Only PTS carries this summary; no points → no summary at all.
      expect(
        ExportService.ptsExportSummary(_scan(), ExportFormat.pts),
        isNull,
      );
      expect(
        ExportService.ptsExportSummary(_scan(cloud: _cloud()), ExportFormat.las),
        isNull,
      );
    });
  });
}
