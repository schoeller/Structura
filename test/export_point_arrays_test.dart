import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:structura/export/e57_exporter.dart';
import 'package:structura/export/exporters.dart';
import 'package:structura/export/las_exporter.dart';
import 'package:structura/export/pts_exporter.dart';
import 'package:structura/model/scan.dart';

/// The per-point arrays of a `fused-voxels` cloud reach every point-cloud
/// export (CONTRACT v2 section 2, item D-1d):
///
/// * LAS 1.4 (format 10): the classification byte per point — ASPRS-valid
///   codes 0–31 verbatim, the app-only codes ≥32 folded to 1 (unclassified;
///   the 5-bit field would corrupt) — sample count has NO LAS slot and is
///   documented as not carried.
/// * E57: non-standard prototype elements `sampleCount` (u32) and
///   `classification` (u8) in the SoA packet lanes.
/// * PLY: `property uint sample_count` + `property uchar classification`.
/// * PTS: trailing `class` + `sample_count` columns, named in the comment
///   block.
///
/// A scan WITHOUT the arrays (every scan of today) exports exactly the
/// historical layout — the absence of the new fields is asserted
/// structurally per format, which with the untouched writers is byte
/// identity.
void main() {
  // Three coloured, confident points with the full array set.
  Scan scanWithArrays() => Scan(
        id: 'export-arrays-1',
        createdAt: DateTime.utc(2026, 1, 15, 10, 30),
        quality: CaptureQuality.lidar,
        mesh: MeshData(positions: Float32List(0), indices: Uint32List(0)),
        pointCloudOrigin: PointCloudOrigin.fusedVoxels,
        pointCloud: PointCloud(
          positions: Float32List.fromList([
            10.125, -2.5, 30.0625, //
            10.5, -2.25, 30.25, //
            10.375, -2.375, 30.125,
          ]),
          colors: Uint8List.fromList([
            255, 0, 0, 255, //
            0, 255, 0, 255, //
            0, 0, 255, 255,
          ]),
          confidence: Float32List.fromList([0.5, 1.0, 0.0]),
          sampleCount: Uint32List.fromList([17, 1, 4294967295]),
          pointClass: Uint8List.fromList([2, 32, 11]),
        ),
      );

  /// The same scan WITHOUT the new arrays — the shape every scan of today
  /// produces.
  Scan scanWithoutArrays() {
    final s = scanWithArrays();
    return Scan(
      id: s.id,
      createdAt: s.createdAt,
      quality: s.quality,
      mesh: s.mesh,
      pointCloudOrigin: s.pointCloudOrigin,
      pointCloud: PointCloud(
        positions: s.pointCloud!.positions,
        colors: s.pointCloud!.colors,
        confidence: s.pointCloud!.confidence,
      ),
    );
  }

  group('LAS: classification byte', () {
    int classByte(Uint8List las, int i) {
      final bd = ByteData.sublistView(las);
      final off = bd.getUint32(96, Endian.little);
      return bd.getUint8(off + 67 * i + 16);
    }

    test('LAS-valid codes 0–31 are written verbatim', () {
      final las = encodeLasPointCloud(scanWithArrays());
      expect(classByte(las, 0), 2, reason: 'floor → LAS ground');
      expect(classByte(las, 2), 11, reason: 'road → LAS road surface');
    });

    test('app-only codes ≥32 fold to 1 (unclassified), never corrupt', () {
      final las = encodeLasPointCloud(scanWithArrays());
      expect(classByte(las, 1), 1, reason: 'wall (32) → unclassified');
    });

    test('a zero class is LAS 0 (created, never classified)', () {
      final s = scanWithArrays();
      final withZero = Scan(
        id: s.id,
        createdAt: s.createdAt,
        quality: s.quality,
        mesh: s.mesh,
        pointCloud: PointCloud(
          positions: s.pointCloud!.positions,
          colors: s.pointCloud!.colors,
          pointClass: Uint8List.fromList([0, 0, 0]),
        ),
      );
      final las = encodeLasPointCloud(withZero);
      expect(classByte(las, 0), 0);
      expect(classByte(las, 1), 0);
      expect(classByte(las, 2), 0);
    });

    test('no class array → the historical constant 1, layout unchanged', () {
      final las = encodeLasPointCloud(scanWithoutArrays());
      for (var i = 0; i < 3; i++) {
        expect(classByte(las, i), 1, reason: 'point $i');
      }
      final bd = ByteData.sublistView(las);
      expect(
        bd.getUint16(105, Endian.little),
        67,
        reason: 'point record length unchanged',
      );
    });
  });

  group('E57: sampleCount + classification prototype elements', () {
    /// Minimal reader: page layer (payload 1020 / page 1024) → XML → the
    /// points CompressedVector → DATA packets. Returns (streamCount,
    /// samples, classes); the array lanes are read only when present.
    (int, List<int>, List<int>) readPoints(Uint8List bytes) {
      final bd = ByteData.sublistView(bytes);
      final xmlOffset = bd.getUint64(24, Endian.little);
      final xmlLength = bd.getUint64(32, Endian.little);
      int logicalToPhysical(int l) => (l ~/ 1020) * 1024 + (l % 1020);
      int physicalToLogical(int p) => (p ~/ 1024) * 1020 + (p % 1024);
      Uint8List logicalRead(int logicalStart, int length) {
        final out = Uint8List(length);
        var l = logicalStart, read = 0;
        while (read < length) {
          final inPage = l % 1020;
          final n = (1020 - inPage) < (length - read)
              ? (1020 - inPage)
              : length - read;
          out.setRange(read, read + n, bytes, logicalToPhysical(l));
          l += n;
          read += n;
        }
        return out;
      }

      final xml = String.fromCharCodes(
        logicalRead(physicalToLogical(xmlOffset), xmlLength),
      );
      final m = RegExp(
        '<points type="CompressedVector" fileOffset="(\\d+)" recordCount="(\\d+)"',
      ).firstMatch(xml)!;
      final physical = int.parse(m.group(1)!);
      final recordCount = int.parse(m.group(2)!);

      final section = logicalRead(physicalToLogical(physical), 32);
      final sectionBd = ByteData.sublistView(section);
      expect(section[0], 1, reason: 'COMPRESSED_VECTOR_SECTION');
      final dataPhysical = sectionBd.getUint64(16, Endian.little);

      final samples = <int>[];
      final classes = <int>[];
      var streamCountSeen = -1;
      var logical = physicalToLogical(dataPhysical);
      var remaining = recordCount;
      while (remaining > 0) {
        final header = logicalRead(logical, 8);
        final packetLength =
            ByteData.sublistView(header).getUint16(2, Endian.little) + 1;
        final streamCount =
            ByteData.sublistView(header).getUint16(4, Endian.little);
        streamCountSeen = streamCount;
        final packet = logicalRead(logical, packetLength);
        final pbd = ByteData.sublistView(packet);
        final lengths = List<int>.generate(
          streamCount,
          (s) => pbd.getUint16(6 + 2 * s, Endian.little),
        );
        final n = lengths.first ~/ 8;
        final base = 6 + 2 * streamCount;
        if (streamCount == 8) {
          // Lanes: 3 × xyz (8n), 3 × rgb (n), sampleCount (4n), class (n).
          final sampleLane = base + 24 * n + 3 * n;
          final classLane = sampleLane + 4 * n;
          for (var k = 0; k < n; k++) {
            samples.add(pbd.getUint32(sampleLane + 4 * k, Endian.little));
            classes.add(packet[classLane + k]);
          }
        }
        remaining -= n;
        logical += packetLength;
      }
      return (streamCountSeen, samples, classes);
    }

    test('per-point sample count and class ride the packet lanes', () {
      final e57 = encodeE57PointCloud(scanWithArrays());
      final xml = _xmlText(e57);
      expect(xml, contains('<sampleCount type="Integer"'));
      expect(xml, contains('maximum="4294967295"'));
      expect(xml, contains('<classification type="Integer"'));

      final (streamCount, samples, classes) = readPoints(e57);
      expect(streamCount, 8, reason: 'xyz + rgb + sampleCount + class');
      expect(samples, [17, 1, 4294967295]);
      expect(classes, [2, 32, 11]);
    });

    test("without the arrays the prototype and lanes are today's", () {
      final e57 = encodeE57PointCloud(scanWithoutArrays());
      final xml = _xmlText(e57);
      expect(xml, isNot(contains('sampleCount')));
      expect(xml, isNot(contains('classification')));
      final (streamCount, samples, classes) = readPoints(e57);
      expect(streamCount, 6, reason: 'xyz + rgb — the layout of today');
      expect(samples, isEmpty);
      expect(classes, isEmpty);
    });
  });

  group('PLY: sample_count + classification properties', () {
    test('header properties and per-vertex values', () {
      final ply = MeshExporters.encodePlyCloud(
        scanWithArrays().pointCloud!,
        origin: PointCloudOrigin.fusedVoxels,
      );
      final text = String.fromCharCodes(ply);
      expect(text, contains('property uint sample_count'));
      expect(text, contains('property uchar classification'));
      // Property ORDER: colour, then sample_count, then classification.
      final redAt = text.indexOf('property uchar red');
      final samplesAt = text.indexOf('property uint sample_count');
      final classAt = text.indexOf('property uchar classification');
      expect(samplesAt, greaterThan(redAt));
      expect(classAt, greaterThan(samplesAt));

      // Binary: stride 12 + 3 + 4 + 4 + 1 = 24. Vertex layout: x y z (12),
      // r g b (offsets 12–14), confidence f32 (15–18), sample_count u32
      // (19–22), class u8 (23) — the codec's section order (CONTRACT v2
      // section 2: positions, colours, confidence, sample count, class).
      final headerEnd = text.indexOf('end_header') + 'end_header\n'.length;
      final bd = ByteData.sublistView(ply, headerEnd);
      for (var i = 0; i < 3; i++) {
        final o = i * 24;
        expect(
          bd.getFloat32(o, Endian.little),
          scanWithArrays().pointCloud!.positions[i * 3],
        );
        expect(
          bd.getFloat32(o + 15, Endian.little),
          scanWithArrays().pointCloud!.confidence[i],
          reason: 'vertex $i confidence',
        );
        final sc = bd.getUint32(o + 19, Endian.little);
        final cl = bd.getUint8(o + 23);
        expect(sc, [17, 1, 4294967295][i], reason: 'vertex $i sample count');
        expect(cl, [2, 32, 11][i], reason: 'vertex $i class');
      }
    });

    test('without the arrays the header is the historical one', () {
      final ply = MeshExporters.encodePlyCloud(
        scanWithoutArrays().pointCloud!,
        origin: PointCloudOrigin.fusedVoxels,
      );
      final text = String.fromCharCodes(ply);
      expect(text, isNot(contains('sample_count')));
      expect(text, isNot(contains('classification')));
      expect(text, contains('property float x'));
      expect(text, contains('property uchar red'));
    });
  });

  group('PTS: class + sample_count columns', () {
    test('trailing columns and naming comment lines', () {
      final pts = encodePtsPointCloud(scanWithArrays());
      final lines = pts.split('\n');
      expect(lines.first, '3', reason: 'count line');
      final p0 = lines[1].split(' ');
      expect(p0.length, 9, reason: 'x y z intensity r g b class sample_count');
      expect(p0[7], '2', reason: 'class verbatim');
      expect(p0[8], '17', reason: 'sample count');
      expect(pts, contains('// class: per-point app code'));
      expect(pts, contains('// sample_count: samples or observations'));
    });

    test('without the arrays the historical layout and comments', () {
      final pts = encodePtsPointCloud(scanWithoutArrays());
      final lines = pts.split('\n');
      expect(lines[1].split(' ').length, 7, reason: 'x y z intensity r g b');
      expect(pts, isNot(contains('// class:')));
      expect(pts, isNot(contains('// sample_count:')));
    });
  });
}

/// The E57 XML as text: logical bytes (CRC-skipping page layer) from the
/// physical offset/length in the 48-byte file header.
String _xmlText(Uint8List e57) {
  final bd = ByteData.sublistView(e57);
  final xmlOffset = bd.getUint64(24, Endian.little);
  final xmlLength = bd.getUint64(32, Endian.little);
  int logicalToPhysical(int l) => (l ~/ 1020) * 1024 + (l % 1020);
  int physicalToLogical(int p) => (p ~/ 1024) * 1020 + (p % 1024);
  final out = Uint8List(xmlLength);
  var l = physicalToLogical(xmlOffset), read = 0;
  while (read < xmlLength) {
    final inPage = l % 1020;
    final n =
        (1020 - inPage) < (xmlLength - read) ? (1020 - inPage) : xmlLength - read;
    out.setRange(read, read + n, e57, logicalToPhysical(l));
    l += n;
    read += n;
  }
  return String.fromCharCodes(out);
}
