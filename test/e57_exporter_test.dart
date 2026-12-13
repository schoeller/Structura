import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:structura/export/e57_exporter.dart';
import 'package:structura/model/scan.dart';

// ---------------------------------------------------------------------------
// Fixtures
// ---------------------------------------------------------------------------

Scan _scan({
  PointCloud? cloud,
  MeshData? mesh,
  ScanGeo? geo,
  String id = 'scan-42',
  String name = 'Corner',
}) =>
    Scan(
      id: id,
      createdAt: DateTime.utc(2026, 1, 15, 10, 30),
      quality: CaptureQuality.lidar,
      mesh: mesh ?? MeshData(positions: Float32List(0), indices: Uint32List(0)),
      pointCloud: cloud,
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

/// 5 points spanning negative and fractional coordinates (float32-exact).
PointCloud _cloud() => PointCloud(
      positions: Float32List.fromList([
        10.125, -2.5, 30.0625, //
        10.5, -2.25, 30.25, //
        10.375, -2.375, 30.125, //
        -0.5, 0.25, 1.5, //
        3.0, -7.75, 2.0,
      ]),
      colors: Uint8List.fromList([
        255, 0, 0, 255, //
        0, 128, 0, 255, //
        0, 0, 255, 255, //
        17, 34, 51, 255, //
        250, 251, 252, 255,
      ]),
      confidence: Float32List.fromList([0.5, 1.0, 0.0, 0.25, 0.75]),
    );

/// 999 mesh vertices (333 triangles) — the fallback source when there is no
/// point cloud.
MeshData _mesh({bool withColors = true}) {
  final positions = Float32List(999 * 3);
  for (var i = 0; i < 999; i++) {
    positions[i * 3] = i * 0.5;
    positions[i * 3 + 1] = -i * 0.25;
    positions[i * 3 + 2] = 2.0 + i * 0.125;
  }
  final indices = Uint32List(999);
  for (var i = 0; i < 999; i++) {
    indices[i] = i; // degenerate triangles — irrelevant to the exporter
  }
  final colors = Uint8List(999 * 4);
  if (withColors) {
    for (var i = 0; i < 999; i++) {
      colors[i * 4] = i % 256;
      colors[i * 4 + 1] = (i * 7) % 256;
      colors[i * 4 + 2] = (i * 13) % 256;
      colors[i * 4 + 3] = 255;
    }
  }
  return MeshData(positions: positions, indices: indices, colors: colors);
}

// ---------------------------------------------------------------------------
// Minimal E57 reader (mirror of the spec layout, for verification only)
// ---------------------------------------------------------------------------

class _E57File {
  _E57File(this.bytes) : bd = ByteData.sublistView(bytes) {
    final signature = String.fromCharCodes(bytes.sublist(0, 8));
    if (signature != 'ASTM-E57') {
      throw StateError('fileSignature (Table 1) is "$signature"');
    }
    fileLength = bd.getUint64(16, Endian.little);
    xmlOffset = bd.getUint64(24, Endian.little);
    xmlLength = bd.getUint64(32, Endian.little);
    pageSize = bd.getUint64(40, Endian.little);
    // xmlOffset is physical (Table 1); the reader works in logical bytes.
    xml = String.fromCharCodes(_logicalRead(physicalToLogical(xmlOffset), xmlLength));
  }

  final Uint8List bytes;
  final ByteData bd;
  late final int fileLength, xmlOffset, xmlLength, pageSize;
  late final String xml;

  int logicalToPhysical(int l) => (l ~/ 1020) * 1024 + (l % 1020);

  int physicalToLogical(int p) => (p ~/ 1024) * 1020 + (p % 1024);

  /// Reads [length] logical bytes starting at [logicalStart] (CRC skipped).
  Uint8List _logicalRead(int logicalStart, int length) {
    final out = Uint8List(length);
    var l = logicalStart;
    var read = 0;
    while (read < length) {
      final inPage = l % 1020;
      final n =
          (1020 - inPage) < (length - read) ? (1020 - inPage) : (length - read);
      out.setRange(read, read + n, bytes, logicalToPhysical(l));
      l += n;
      read += n;
    }
    return out;
  }

  /// All `<points type="CompressedVector" fileOffset="…" recordCount="…">`.
  RegExpMatch pointsMatchFor(int fileOffset) => RegExp(
        '<points type="CompressedVector" fileOffset="$fileOffset" '
        'recordCount="(\\d+)"',
      ).firstMatch(xml)!;

  int get pointsFileOffset => int.parse(
        RegExp('<points type="CompressedVector" fileOffset="(\\d+)"')
            .firstMatch(xml)!
            .group(1)!,
      );

  int get pointsRecordCount =>
      int.parse(pointsMatchFor(pointsFileOffset).group(1)!);

  /// Decodes the CompressedVector section referenced by [fileOffset] back to
  /// points, walking section header → DATA packets → SoA bytestreams.
  ({Float64List xyz, Uint8List rgb}) decodePoints(int fileOffset) {
    final recordCount = int.parse(pointsMatchFor(fileOffset).group(1)!);
    expect(bytes[fileOffset], 1,
        reason: 'sectionId: COMPRESSED_VECTOR_SECTION',);
    final sectionLogicalLength = bd.getUint64(fileOffset + 8, Endian.little);
    final dataPhysicalOffset = bd.getUint64(fileOffset + 16, Endian.little);
    final indexPhysicalOffset = bd.getUint64(fileOffset + 24, Endian.little);
    expect(bytes[fileOffset + 1] | bytes[fileOffset + 2], 0,
        reason: 'reserved1 must be zero',);
    expect(sectionLogicalLength % 4, 0);
    expect(indexPhysicalOffset, greaterThan(dataPhysicalOffset));

    // Index packet: one level-0 entry pointing at the first data packet.
    final idx = _logicalRead(physicalToLogical(indexPhysicalOffset), 32);
    expect(idx[0], 0, reason: 'INDEX_PACKET');
    expect(ByteData.sublistView(idx).getUint16(4, Endian.little), 1,
        reason: 'entryCount',);
    expect(idx[6], 0, reason: 'indexLevel 0');
    expect(ByteData.sublistView(idx).getUint64(16, Endian.little), 0,
        reason: 'chunkRecordNumber',);
    expect(
      ByteData.sublistView(idx).getUint64(24, Endian.little),
      dataPhysicalOffset,
      reason: 'entry points at the first data packet',
    );

    final xyz = <double>[];
    final rgb = <int>[];
    var logical = physicalToLogical(dataPhysicalOffset);
    var remaining = recordCount;
    var sawPacket = false;
    while (remaining > 0) {
      final header = _logicalRead(logical, 8);
      expect(header[0], 1, reason: 'packetType: DATA_PACKET');
      expect(header[1], 0, reason: 'packetFlags');
      final packetLength =
          ByteData.sublistView(header).getUint16(2, Endian.little) + 1;
      final bytestreamCount =
          ByteData.sublistView(header).getUint16(4, Endian.little);
      expect(packetLength % 4, 0, reason: 'packet length multiple of 4');
      expect(packetLength, lessThanOrEqualTo(64 * 1024));
      final packet = _logicalRead(logical, packetLength);
      final pbd = ByteData.sublistView(packet);
      final lengths = List<int>.generate(
        bytestreamCount,
        (s) => pbd.getUint16(6 + 2 * s, Endian.little),
      );
      final payloadBase = 6 + 2 * bytestreamCount;
      expect(
        payloadBase + lengths.fold<int>(0, (a, b) => a + b),
        lessThanOrEqualTo(packetLength),
      );

      // Each record: cartesianX/Y/Z Float double (8 bytes each) and, when the
      // prototype has colours, colorRed/Green/Blue Integer (1 byte each).
      final n = lengths.first ~/ 8;
      expect(n, lessThanOrEqualTo(remaining));
      final xs = Uint8List.sublistView(packet, payloadBase);
      for (var k = 0; k < n; k++) {
        xyz.add(pbd.getFloat64(payloadBase + k * 8, Endian.little));
        xyz.add(pbd.getFloat64(payloadBase + 8 * n + k * 8, Endian.little));
        xyz.add(pbd.getFloat64(payloadBase + 16 * n + k * 8, Endian.little));
        if (bytestreamCount == 6) {
          rgb.addAll([
            xs[24 * n + k],
            xs[25 * n + k],
            xs[26 * n + k],
          ]);
        } else {
          expect(bytestreamCount, 3, reason: 'xyz-only prototype');
        }
      }
      remaining -= n;
      logical += packetLength;
      sawPacket = true;
    }
    expect(sawPacket, isTrue);
    return (
      xyz: Float64List.fromList(xyz),
      rgb: Uint8List.fromList(rgb),
    );
  }
}

/// CRC-32C (Castagnoli, RFC 3720) — independent re-implementation for
/// verifying the exporter's page checksums.
int _crc32c(Uint8List data, int start, int length) {
  final table = List<int>.filled(256, 0);
  for (var i = 0; i < 256; i++) {
    var c = i;
    for (var b = 0; b < 8; b++) {
      c = (c & 1) != 0 ? (c >>> 1) ^ 0x82F63B78 : c >>> 1;
    }
    table[i] = c;
  }
  var crc = 0xFFFFFFFF;
  for (var i = start; i < start + length; i++) {
    crc = (crc >>> 8) ^ table[(crc ^ data[i]) & 0xFF];
  }
  return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

void main() {
  group('file header + page layer (E2807-11 §6.2, §7, Table 1)', () {
    final bytes = encodeE57PointCloud(_scan(cloud: _cloud()));
    final f = _E57File(bytes);

    test('48-byte header fields', () {
      final bd = ByteData.sublistView(bytes);
      // Layout verified against the reference reader: libE57Format reads the
      // header as a C struct with u32 versions and u64 offsets/lengths
      // (`E57FileHeader`, static-asserted to be 48 bytes) — the same layout
      // the reader itself writes. versionMajor is u32 at byte 8, NOT u8.
      expect(bd.getUint32(8, Endian.little), 1,
          reason: 'versionMajor: u32 at byte 8',);
      expect(bd.getUint32(12, Endian.little), 0,
          reason: 'versionMinor: u32 at byte 12',);
      expect(bd.getUint64(16, Endian.little), bytes.length,
          reason: 'fileLength matches actual length',);
      expect(bd.getUint64(24, Endian.little), greaterThanOrEqualTo(48),
          reason: 'xmlOffset is physical and after the header',);
      expect(bd.getUint64(32, Endian.little), greaterThan(0), reason: 'xmlLength');
      expect(bd.getUint64(32, Endian.little) % 4, 0,
          reason: 'xmlLength is padded to a multiple of 4',);
      expect(bd.getUint64(40, Endian.little), 1024, reason: 'pageSize');
      expect(f.xmlOffset, bd.getUint64(24, Endian.little));
      expect(f.xmlLength, bd.getUint64(32, Endian.little));
    });

    test('file length is an integral multiple of 1024 bytes (§6.2.2)', () {
      expect(bytes.length % 1024, 0);
      expect(f.fileLength, bytes.length);
    });

    test(
        'every page carries a valid big-endian CRC-32C of its payload '
        '(§6.2.1, §6.2.3)', () {
      for (var page = 0; page * 1024 < bytes.length; page++) {
        final stored = ByteData.sublistView(bytes)
            .getUint32(page * 1024 + 1020, Endian.big);
        expect(
          _crc32c(bytes, page * 1024, 1020),
          stored,
          reason: 'page $page CRC',
        );
      }
    });
  });

  group('XML section (§8)', () {
    final bytes = encodeE57PointCloud(
      _scan(cloud: _cloud(), geo: _geo()),
      includeLocation: true,
    );
    final f = _E57File(bytes);

    test('starts with the exact XML declaration, no BOM or leading space', () {
      const declaration = '<?xml version="1.0" encoding="UTF-8"?>';
      expect(f.xml.startsWith(declaration), isTrue);
    });

    test('ends with </e57Root> followed by newline and space padding', () {
      // The terminator is `</e57Root>\n` + zero or more spaces (what the
      // reference writer emits). The draft-era "\f\n" is NOT used: 0x0C is
      // not XML whitespace, so it would make the section ill-formed XML 1.0
      // (§8.2) for Xerces/expat readers. Verified against real files
      // (bunnyDouble.e57, las2e57_colour.e57): no 0x0C inside xmlLength.
      expect(f.xml.contains('</e57Root>\n'), isTrue);
      expect(f.xml.contains('\f'), isFalse,
          reason: 'form feed would break XML parsing of the section',);
      expect(f.xml.trimRight().endsWith('</e57Root>'), isTrue);
      final withoutPadding = f.xml.trimRight();
      final tail = f.xml.substring(withoutPadding.length);
      for (final c in tail.codeUnits) {
        expect(c, anyOf(equals(0x20), equals(0x0A)),
            reason: 'only spaces/newline pad the section',);
      }
    });

    test('ASCII-only for ASCII inputs', () {
      for (final c in f.xml.codeUnits) {
        expect(c, lessThan(128));
      }
    });

    test('xmlLength covers declaration through padding (§7 Table 1)', () {
      expect(f.xmlLength, greaterThan(0));
      expect(f.xmlLength % 4, 0,
          reason: 'reference writers pad the section to a multiple of 4',);
      final declared = f._logicalRead(f.xmlOffset, f.xmlLength);
      expect(String.fromCharCodes(declared), f.xml);
    });

    test('e57Root: type attribute, standard namespace, mandated children', () {
      expect(
        f.xml.contains('<e57Root type="Structure"\n         xmlns='
            '"http://www.astm.org/COMMIT/E57/2010-e57-v1.0">'),
        isTrue,
        reason: '§8.4.2.3 namespace (libE57Format VERSION_1_0_URI)',
      );
      expect(
        f.xml.contains(
          '<formatName type="String">'
          '<![CDATA[ASTM E57 3D Imaging Data File]]></formatName>',
        ),
        isTrue,
        reason: 'formatName text mandated by Table 12',
      );
      expect(
        RegExp('^<guid type="String"><!\\[CDATA\\[[0-9a-f-]{36}\\]\\]>')
            .hasMatch(
          f.xml
              .split('\n')
              .firstWhere((l) => l.trimLeft().startsWith('<guid'))
              .trimLeft(),
        ),
        isTrue,
        reason: 'root GUID is a lowercase 8-4-4-4-12 UUID (§8.4.22)',
      );
      expect(f.xml.contains('<versionMajor type="Integer">1</versionMajor>'),
          isTrue,);
      expect(f.xml.contains('<versionMinor type="Integer">0</versionMinor>'),
          isTrue,);
      expect(f.xml.contains('<creationDateTime type="Structure">'), isTrue);
    });

    test('geotagged scan records its WGS84 origin in coordinateMetadata', () {
      expect(f.xml.contains('<coordinateMetadata type="String">'), isTrue);
      expect(f.xml.contains('lat=48.8584'), isTrue);
      expect(f.xml.contains('lon=2.2945'), isTrue);
      expect(f.xml.contains('EPSG:4979'), isTrue);
    });

    test('un-geotagged scan omits coordinateMetadata', () {
      final plain = _E57File(encodeE57PointCloud(_scan(cloud: _cloud())));
      expect(plain.xml.contains('coordinateMetadata'), isFalse);
    });
  });

  group('location is opt-in (same gate as the PDF report / review bundle)',
      () {
    test('geotagged scan WITHOUT the flag: no coordinateMetadata, no GPS '
        'numbers anywhere in the XML', () {
      final f = _E57File(
        encodeE57PointCloud(_scan(cloud: _cloud(), geo: _geo())),
      );
      expect(f.xml.contains('coordinateMetadata'), isFalse);
      // The position must not leak through any other element either.
      expect(f.xml.contains('48.8584'), isFalse, reason: 'latitude');
      expect(f.xml.contains('2.2945'), isFalse, reason: 'longitude');
      expect(f.xml.contains('lat='), isFalse);
      expect(f.xml.contains('EPSG:4979'), isFalse);
    });

    test('flag OFF on a geotagged scan is byte-identical to an un-geotagged '
        'export of the same geometry', () {
      final off = encodeE57PointCloud(_scan(cloud: _cloud(), geo: _geo()));
      final untagged = encodeE57PointCloud(_scan(cloud: _cloud()));
      expect(off, untagged);
    });

    test('flag ON on an un-geotagged scan changes nothing (there is no '
        'position to write)', () {
      final on = encodeE57PointCloud(
        _scan(cloud: _cloud()),
        includeLocation: true,
      );
      expect(on, encodeE57PointCloud(_scan(cloud: _cloud())));
    });

    test('the flag defaults to OFF', () {
      final byDefault = encodeE57PointCloud(
        _scan(cloud: _cloud(), geo: _geo()),
      );
      expect(
        _E57File(byDefault).xml.contains('coordinateMetadata'),
        isFalse,
      );
    });
  });

  group('data3D structure and section consistency', () {
    final bytes = encodeE57PointCloud(_scan(cloud: _cloud()));
    final f = _E57File(bytes);

    test('one vectorChild per chunk; recordCounts sum to the input count', () {
      expect('<vectorChild type="Structure">'.allMatches(f.xml).length, 1);
      expect(f.pointsRecordCount, 5);
      expect(f.xml.contains('recordCount="5"'), isTrue);
    });

    test('scan position name and sensor metadata are present', () {
      expect(f.xml.contains('<![CDATA[Corner #1 of 1]]>'), isTrue);
      expect(f.xml.contains("<![CDATA[Structura]]>"), isTrue);
      expect(f.xml.contains('<![CDATA[Structura LiDAR]]>'), isTrue);
    });

    test('the scan position states the saved cloud origin when known', () {
      // A processed scan: Table 13's description carries the honest
      // provenance — mesh vertices, no per-point confidence.
      final processedScan = _scan(cloud: _cloud())
        ..pointCloudOrigin = PointCloudOrigin.processedMesh;
      final processed = _E57File(encodeE57PointCloud(processedScan));
      expect(
        processed.xml.contains(
          '<![CDATA[Point cloud derived from the processed mesh '
          '(5 points), no confidence values; points in the scan-local '
          'world frame (gravity-aligned, Y up, metres).]]>',
        ),
        isTrue,
        reason: 'one description per vectorChild, with the point count',
      );
      expect(
        '<description type="String">'
            .allMatches(processed.xml)
            .length,
        1,
      );
      // A fused (Android TSDF) origin reads differently — whole scan.
      final fusedScan =
          _scan(cloud: _cloud())..pointCloudOrigin = PointCloudOrigin.fusedDepth;
      final fused = _E57File(encodeE57PointCloud(fusedScan));
      expect(
        fused.xml.contains('Point cloud fused depth of the whole scan'),
        isTrue,
      );
    });

    test('unknown origin omits <description> (old exports stay identical)',
        () {
      final f2 = _E57File(encodeE57PointCloud(_scan(cloud: _cloud())));
      expect(f2.xml.contains('<description'), isFalse);
    });

    test('points fileOffset is physical and inside the file (Table 9)', () {
      expect(f.pointsFileOffset, greaterThanOrEqualTo(48));
      expect(f.pointsFileOffset, lessThan(bytes.length));
    });

    test('section header, data and index offsets agree with the file (§9.3)',
        () {
      final sectionLogicalStart = f.physicalToLogical(f.pointsFileOffset);
      final sectionLogicalLength =
          f.bd.getUint64(f.pointsFileOffset + 8, Endian.little);
      final dataPhysicalOffset =
          f.bd.getUint64(f.pointsFileOffset + 16, Endian.little);
      final indexPhysicalOffset =
          f.bd.getUint64(f.pointsFileOffset + 24, Endian.little);
      final sectionPhysicalEnd =
          f.logicalToPhysical(sectionLogicalStart + sectionLogicalLength);
      expect(sectionPhysicalEnd, lessThanOrEqualTo(bytes.length));

      // The section is the last binary content: it ends exactly where the
      // XML section begins.
      expect(sectionPhysicalEnd, f.xmlOffset);

      // Data starts after the 32-byte section header.
      expect(
        f.physicalToLogical(dataPhysicalOffset),
        sectionLogicalStart + 32,
      );
      // Index packet is the last packet of the section.
      final indexLogical = f.physicalToLogical(indexPhysicalOffset);
      expect(
        f.logicalToPhysical(indexLogical + 32),
        sectionPhysicalEnd,
      );
    });

    test('prototype declares double floats and 8-bit colours', () {
      expect(
        f.xml.contains('<cartesianX type="Float" precision="double"/>'),
        isTrue,
      );
      expect(
        f.xml.contains('<colorRed type="Integer" minimum="0" maximum="255"/>'),
        isTrue,
      );
      expect(f.xml.contains('<colorLimits type="Structure">'), isTrue);
      expect(f.xml.contains('<colorBlueMaximum type="Integer">255'), isTrue);
      expect(
          f.xml.contains('<codecs type="Vector" '
              'allowHeterogeneousChildren="1"/>'),
          isTrue,);
    });

    test('cartesianBounds match the decoded point extremes', () {
      final decoded = f.decodePoints(f.pointsFileOffset);
      double? minX, maxX, minY, maxY, minZ, maxZ;
      for (var i = 0; i < decoded.xyz.length; i += 3) {
        final x = decoded.xyz[i],
            y = decoded.xyz[i + 1],
            z = decoded.xyz[i + 2];
        minX = (minX == null || x < minX) ? x : minX;
        maxX = (maxX == null || x > maxX) ? x : maxX;
        minY = (minY == null || y < minY) ? y : minY;
        maxY = (maxY == null || y > maxY) ? y : maxY;
        minZ = (minZ == null || z < minZ) ? z : minZ;
        maxZ = (maxZ == null || z > maxZ) ? z : maxZ;
      }
      double bound(String tag) => double.parse(
            RegExp('<$tag type="Float">([^<]+)</$tag>')
                .firstMatch(f.xml)!
                .group(1)!,
          );
      expect(bound('xMinimum'), closeTo(minX!, 1e-6));
      expect(bound('xMaximum'), closeTo(maxX!, 1e-6));
      expect(bound('yMinimum'), closeTo(minY!, 1e-6));
      expect(bound('yMaximum'), closeTo(maxY!, 1e-6));
      expect(bound('zMinimum'), closeTo(minZ!, 1e-6));
      expect(bound('zMaximum'), closeTo(maxZ!, 1e-6));
    });
  });

  group('binary point round trip', () {
    test('decode points within 1e-6 m', () {
      final f = _E57File(encodeE57PointCloud(_scan(cloud: _cloud())));
      final decoded = f.decodePoints(f.pointsFileOffset);
      final source = _cloud().positions;
      expect(decoded.xyz.length, source.length);
      for (var i = 0; i < source.length; i++) {
        expect(decoded.xyz[i], closeTo(source[i], 1e-6),
            reason: 'coordinate $i',);
      }
    });

    test('colours round trip within ±1 of the 8-bit source', () {
      final f = _E57File(encodeE57PointCloud(_scan(cloud: _cloud())));
      final decoded = f.decodePoints(f.pointsFileOffset);
      final source = _cloud().colors;
      expect(decoded.rgb.length, 5 * 3);
      for (var p = 0; p < 5; p++) {
        expect(decoded.rgb[p * 3], closeTo(source[p * 4], 1),
            reason: 'red point $p',);
        expect(decoded.rgb[p * 3 + 1], closeTo(source[p * 4 + 1], 1),
            reason: 'green point $p',);
        expect(decoded.rgb[p * 3 + 2], closeTo(source[p * 4 + 2], 1),
            reason: 'blue point $p',);
      }
    });

    test('mesh vertices are the source when there is no point cloud', () {
      final f = _E57File(encodeE57PointCloud(_scan(mesh: _mesh())));
      expect(f.pointsRecordCount, 999);
      final decoded = f.decodePoints(f.pointsFileOffset);
      final mesh = _mesh();
      for (var i = 0; i < 999; i++) {
        expect(decoded.xyz[i * 3], closeTo(mesh.positions[i * 3], 1e-6));
        expect(
            decoded.xyz[i * 3 + 1], closeTo(mesh.positions[i * 3 + 1], 1e-6),);
        expect(
            decoded.xyz[i * 3 + 2], closeTo(mesh.positions[i * 3 + 2], 1e-6),);
      }
    });
  });

  group('colour presence is all-or-nothing', () {
    test('no colours → no colorRed fields, no colorLimits, 3 bytestreams', () {
      final cloud = PointCloud(positions: _cloud().positions);
      final f = _E57File(encodeE57PointCloud(_scan(cloud: cloud)));
      expect(f.xml.contains('colorRed'), isFalse);
      expect(f.xml.contains('colorGreen'), isFalse);
      expect(f.xml.contains('colorLimits'), isFalse);
      // Decode still works; the rgb buffer stays empty (3 bytestreams).
      final decoded = f.decodePoints(f.pointsFileOffset);
      expect(decoded.rgb, isEmpty);
      expect(decoded.xyz.length, 5 * 3);
    });
  });

  group('vector3D grouping (bounded scan positions)', () {
    test('e57PointChunks splits, preserves order and coverage', () {
      final chunks = e57PointChunks(2500000, 1000000);
      expect(chunks.length, 3);
      expect(chunks[0], (0, 1000000));
      expect(chunks[1], (1000000, 1000000));
      expect(chunks[2], (2000000, 500000));
      var covered = 0;
      for (final (start, count) in chunks) {
        expect(start, covered);
        covered += count;
      }
      expect(covered, 2500000);
    });

    test('small totals produce a single chunk', () {
      expect(e57PointChunks(5, 1000000), [(0, 5)]);
      expect(e57PointChunks(0, 1000000), isEmpty);
    });

    test('a tiny configurable chunk size splits every maxPointsPerChunk', () {
      final chunks = e57PointChunks(20, 7);
      expect(chunks, [
        (0, 7),
        (7, 7),
        (14, 6),
      ]);
    });

    test('maxPointsPerChunk < 1 is rejected', () {
      expect(() => e57PointChunks(10, 0), throwsRangeError);
    });
  });

  group('multi-packet sections (more than one DATA packet per vector3D)', () {
    // 2730 records fit in one 64 KiB DATA packet for a double-XYZ prototype
    // ((65536 - 6 - 6) ~/ 24), so 6000 points need three packets.
    // Regression: the packet builder used to hand a zero-copy BytesBuilder
    // views into one reused 64 KB buffer, so every packet but the last was
    // silently overwritten with the final packet's bytes — libE57Format
    // rejected such files with ErrorBadCVPacket. Single-packet files (the
    // small fixtures above) could not catch it.
    PointCloud bigCloud(int n, {bool withColors = false}) {
      final positions = Float32List(n * 3);
      for (var i = 0; i < n; i++) {
        positions[i * 3] = (i % 401) * 0.25 - 50.0;
        positions[i * 3 + 1] = (i % 257) * 0.5 - 64.0;
        positions[i * 3 + 2] = (i % 127) * 0.25;
      }
      final colors = withColors ? Uint8List(n * 4) : null;
      if (colors != null) {
        for (var i = 0; i < n; i++) {
          colors[i * 4] = i % 256;
          colors[i * 4 + 1] = (i * 7) % 256;
          colors[i * 4 + 2] = (i * 13) % 256;
          colors[i * 4 + 3] = 255;
        }
      }
      return PointCloud(positions: positions, colors: colors);
    }

    test('three DATA packets round trip point-for-point', () {
      final cloud = bigCloud(6000);
      final f = _E57File(encodeE57PointCloud(_scan(cloud: cloud)));
      expect(f.pointsRecordCount, 6000);
      final decoded = f.decodePoints(f.pointsFileOffset);
      final source = cloud.positions;
      expect(decoded.xyz.length, source.length);
      for (var i = 0; i < source.length; i++) {
        expect(decoded.xyz[i], closeTo(source[i], 1e-6), reason: 'coordinate $i');
      }
    });

    test('coloured multi-packet round trip keeps every channel in sync', () {
      final cloud = bigCloud(6000, withColors: true);
      final f = _E57File(encodeE57PointCloud(_scan(cloud: cloud)));
      final decoded = f.decodePoints(f.pointsFileOffset);
      final positions = cloud.positions;
      final colors = cloud.colors;
      expect(decoded.xyz.length, positions.length);
      expect(decoded.rgb.length, 6000 * 3);
      for (var p = 0; p < 6000; p++) {
        expect(decoded.xyz[p * 3], closeTo(positions[p * 3], 1e-6));
        expect(decoded.rgb[p * 3], closeTo(colors[p * 4], 1), reason: 'red $p');
        expect(decoded.rgb[p * 3 + 1], closeTo(colors[p * 4 + 1], 1),
            reason: 'green $p',);
        expect(decoded.rgb[p * 3 + 2], closeTo(colors[p * 4 + 2], 1),
            reason: 'blue $p',);
      }
    });
  });

  group('multiple vector3D sections (bounded chunking end to end)', () {
    test('three chunks: record counts, offsets, and per-section round trip', () {
      const n = 8000, chunkSize = 3000;
      final positions = Float32List(n * 3);
      final colors = Uint8List(n * 4);
      for (var i = 0; i < n; i++) {
        positions[i * 3] = (i % 509) * 0.5 - 120.0;
        positions[i * 3 + 1] = (i % 251) * 0.25;
        positions[i * 3 + 2] = (i % 101) * 0.5 - 25.0;
        colors[i * 4] = (i * 3) % 256;
        colors[i * 4 + 1] = (i * 11) % 256;
        colors[i * 4 + 2] = (i * 29) % 256;
        colors[i * 4 + 3] = 255;
      }
      final cloud = PointCloud(positions: positions, colors: colors);
      final bytes = encodeE57PointCloud(
        _scan(cloud: cloud),
        maxPointsPerVector3D: chunkSize,
      );
      final f = _E57File(bytes);

      expect('<vectorChild type="Structure">'.allMatches(f.xml).length, 3);
      final matches = RegExp('fileOffset="(\\d+)" recordCount="(\\d+)"')
          .allMatches(f.xml)
          .toList();
      expect(matches.length, 3);
      expect(
        matches.map((m) => int.parse(m.group(2)!)).toList(),
        [3000, 3000, 2000],
      );
      // Sections are laid out in order, each after the previous one.
      final offsets = matches.map((m) => int.parse(m.group(1)!)).toList();
      expect(offsets[0], lessThan(offsets[1]));
      expect(offsets[1], lessThan(offsets[2]));

      // Every section decodes back to its slice of the source, colours
      // included (3000 coloured records need two DATA packets per section).
      for (var s = 0; s < 3; s++) {
        final decoded = f.decodePoints(offsets[s]);
        final start = [0, 3000, 6000][s];
        final count = [3000, 3000, 2000][s];
        expect(decoded.xyz.length, count * 3);
        for (var i = 0; i < count * 3; i++) {
          expect(decoded.xyz[i], closeTo(positions[(start * 3) + i], 1e-6),
              reason: 'section $s coordinate $i',);
        }
        for (var p = 0; p < count; p++) {
          expect(decoded.rgb[p * 3], closeTo(colors[(start + p) * 4], 1));
          expect(decoded.rgb[p * 3 + 1], closeTo(colors[(start + p) * 4 + 1], 1));
          expect(decoded.rgb[p * 3 + 2], closeTo(colors[(start + p) * 4 + 2], 1));
        }
      }
    });

    test('maxPointsPerVector3D < 1 is rejected', () {
      expect(() => encodeE57PointCloud(_scan(cloud: _cloud()),
          maxPointsPerVector3D: 0,), throwsRangeError,);
    });
  });

  group('determinism and edge cases', () {
    test('re-encoding a scan is byte-identical; scan id changes GUIDs', () {
      final a = encodeE57PointCloud(_scan(cloud: _cloud()));
      final b = encodeE57PointCloud(_scan(cloud: _cloud()));
      expect(a, b);
      final other = encodeE57PointCloud(_scan(cloud: _cloud(), id: 'scan-7'));
      expect(a, isNot(other));
    });

    test('CDATA-safe names never break the XML', () {
      final f = _E57File(
        encodeE57PointCloud(_scan(cloud: _cloud(), name: 'a]]>b<c&d')),
      );
      expect(f.xml.contains('a]]]]><![CDATA[>b<c&d'), isTrue);
      // The section still parses as text up to the real terminator.
      expect(f.xml.trimRight().endsWith('</e57Root>'), isTrue);
    });

    test('empty scan: valid file with an empty data3D and no binary section',
        () {
      final f = _E57File(encodeE57PointCloud(_scan()));
      expect(
          f.xml.contains('<data3D type="Vector" '
              'allowHeterogeneousChildren="1"/>'),
          isTrue,);
      expect(f.xml.contains('<points'), isFalse);
      for (var page = 0; page * 1024 < f.bytes.length; page++) {
        final stored = f.bd.getUint32(page * 1024 + 1020, Endian.big);
        expect(_crc32c(f.bytes, page * 1024, 1020), stored);
      }
    });
  });
}
