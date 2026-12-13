import 'dart:convert';
import 'dart:math' show max, min;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:structura/export/las_exporter.dart';
import 'package:structura/model/scan.dart';

Scan _scan({
  PointCloud? cloud,
  MeshData? mesh,
  ScanGeo? geo,
  String id = 'scan-42',
}) =>
    Scan(
      id: id,
      createdAt: DateTime.utc(2026, 1, 15, 10, 30),
      quality: CaptureQuality.lidar,
      mesh: mesh ?? MeshData(positions: Float32List(0), indices: Uint32List(0)),
      pointCloud: cloud,
      geo: geo,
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

/// Three mm-exact points (float32-exact coordinates, primary colours).
PointCloud _cloud() => PointCloud(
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
    );

void main() {
  group('LAS 1.4 header', () {
    final bytes = encodeLasPointCloud(_scan(cloud: _cloud()));
    final bd = ByteData.sublistView(bytes);

    test('signature, version, identifiers and creation date', () {
      expect(ascii.decode(bytes.sublist(0, 4)), 'LASF');
      expect(bd.getUint8(24), 1);
      expect(bd.getUint8(25), 4, reason: 'LAS 1.4');
      expect(
        ascii.decode(bytes.sublist(26, 35)),
        'Structura',
        reason: 'system identifier',
      );
      expect(
        ascii.decode(bytes.sublist(58, 67)),
        'Structura',
        reason: 'generating software',
      );
      expect(bd.getUint16(90, Endian.little), 15, reason: 'day of year');
      expect(bd.getUint16(92, Endian.little), 2026, reason: 'creation year');
      expect(bd.getUint16(94, Endian.little), 375, reason: 'header size');
    });

    test('project GUID is derived deterministically from scan.id', () {
      final again = encodeLasPointCloud(_scan(cloud: _cloud()));
      expect(
        bytes.sublist(8, 24),
        again.sublist(8, 24),
        reason: 'same scan id → same GUID bytes',
      );
      final other = encodeLasPointCloud(_scan(cloud: _cloud(), id: 'scan-43'));
      expect(bytes.sublist(8, 24), isNot(other.sublist(8, 24)));
    });

    test('point format 10, record length 67, counts, scale and offset', () {
      expect(bd.getUint8(104), 10, reason: 'point data record format');
      expect(bd.getUint16(105, Endian.little), 67, reason: 'record length');
      expect(bd.getUint64(247, Endian.little), 3, reason: 'point count');
      expect(bd.getUint64(255, Endian.little), 3, reason: 'all on return 1');
      expect(
        bd.getUint32(107, Endian.little),
        0,
        reason: 'legacy point count must be 0 for formats 6–10',
      );
      expect(
        bd.getUint32(111, Endian.little),
        0,
        reason: 'legacy by-return counts must be 0 for formats 6–10',
      );
      expect(bd.getFloat64(131, Endian.little), 0.001, reason: 'mm scale');
      expect(
        bd.getFloat64(155, Endian.little),
        10.125,
        reason: 'offset = per-axis minimum',
      );
    });

    test('header bounds follow the ASPRS order MaxX, MinX, MaxY, MinY, MaxZ, '
        'MinZ (bytes 179–226) and equal the point bounding box', () {
      // An asymmetric cloud, so a swapped max/min pair cannot pass by luck.
      const off = 179;
      const field = 8;
      expect(bd.getFloat64(off, Endian.little), 10.5, reason: 'MaxX @179');
      expect(
        bd.getFloat64(off + field, Endian.little),
        10.125,
        reason: 'MinX @187',
      );
      expect(
        bd.getFloat64(off + 2 * field, Endian.little),
        -2.25,
        reason: 'MaxY @195',
      );
      expect(
        bd.getFloat64(off + 3 * field, Endian.little),
        -2.5,
        reason: 'MinY @203',
      );
      expect(
        bd.getFloat64(off + 4 * field, Endian.little),
        30.25,
        reason: 'MaxZ @211',
      );
      expect(
        bd.getFloat64(off + 5 * field, Endian.little),
        30.0625,
        reason: 'MinZ @219',
      );
      // The minimum corner is the header offset (bytes 155/163/171).
      expect(
        bd.getFloat64(off + field, Endian.little),
        bd.getFloat64(155, Endian.little),
      );
      expect(
        bd.getFloat64(off + 3 * field, Endian.little),
        bd.getFloat64(163, Endian.little),
      );
      expect(
        bd.getFloat64(off + 5 * field, Endian.little),
        bd.getFloat64(171, Endian.little),
      );
      // …and the box really is the points' box: the decoded records' own
      // extremes equal the six header fields.
      final s = bd.getFloat64(131, Endian.little);
      final dataOff = bd.getUint32(96, Endian.little);
      final xs = <double>[], ys = <double>[], zs = <double>[];
      for (var i = 0; i < 3; i++) {
        final o = dataOff + i * 67;
        xs.add(
          bd.getFloat64(155, Endian.little) + bd.getInt32(o, Endian.little) * s,
        );
        ys.add(
          bd.getFloat64(163, Endian.little) +
              bd.getInt32(o + 4, Endian.little) * s,
        );
        zs.add(
          bd.getFloat64(171, Endian.little) +
              bd.getInt32(o + 8, Endian.little) * s,
        );
      }
      // The records are quantised to whole millimetres, hence the 1 mm band.
      expect(bd.getFloat64(179, Endian.little), closeTo(xs.reduce(max), 0.001));
      expect(bd.getFloat64(187, Endian.little), closeTo(xs.reduce(min), 0.001));
      expect(bd.getFloat64(195, Endian.little), closeTo(ys.reduce(max), 0.001));
      expect(bd.getFloat64(203, Endian.little), closeTo(ys.reduce(min), 0.001));
      expect(bd.getFloat64(211, Endian.little), closeTo(zs.reduce(max), 0.001));
      expect(bd.getFloat64(219, Endian.little), closeTo(zs.reduce(min), 0.001));
    });

    test('an empty scan writes an all-zero box (no infinities reach the '
        'header)', () {
      final empty = ByteData.sublistView(encodeLasPointCloud(_scan()));
      for (var i = 0; i < 6; i++) {
        expect(empty.getFloat64(179 + 8 * i, Endian.little), 0.0);
      }
    });
  });

  group('LAS finiteness guard', () {
    Scan withPoints(Float32List positions) => _scan(
          cloud: PointCloud(positions: positions),
        );

    test('a NaN point fails with a typed ArgumentError naming the point', () {
      expect(
        () => encodeLasPointCloud(
          withPoints(Float32List.fromList([1, 2, 3, double.nan, 0, 0])),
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

    test('an infinite point fails the same way (mesh vertices too)', () {
      expect(
        () => encodeLasPointCloud(
          withPoints(Float32List.fromList([double.infinity, 0, 0])),
        ),
        throwsA(
          isA<ArgumentError>()
              .having((e) => e.message, 'message', contains('finite')),
        ),
      );
      expect(
        () => encodeLasPointCloud(
          _scan(
            mesh: MeshData(
              positions: Float32List.fromList(
                [0, 0, 0, 0, double.negativeInfinity, 0],
              ),
              indices: Uint32List.fromList([0, 1, 1]),
            ),
          ),
        ),
        throwsA(isA<ArgumentError>()),
      );
    });

    test('finite points are untouched: the guard changes no output bytes', () {
      expect(
        encodeLasPointCloud(_scan(cloud: _cloud())),
        encodeLasPointCloud(_scan(cloud: _cloud())),
      );
    });
  });

  group('LAS 1.4 point records', () {
    final bytes = encodeLasPointCloud(_scan(cloud: _cloud()));
    final bd = ByteData.sublistView(bytes);

    test('total length == offset to point data + count * 67', () {
      final off = bd.getUint32(96, Endian.little);
      expect(off, 375, reason: 'no VLRs on an untagged scan');
      expect(bytes.length, off + 3 * 67);
    });

    test('XYZ decode back within 1 mm of the source points', () {
      final off = bd.getUint32(96, Endian.little);
      final s = bd.getFloat64(131, Endian.little);
      final ox = bd.getFloat64(155, Endian.little);
      final oy = bd.getFloat64(163, Endian.little);
      final oz = bd.getFloat64(171, Endian.little);
      final src = _cloud();
      for (var i = 0; i < 3; i++) {
        final o = off + i * 67;
        final x = bd.getInt32(o, Endian.little) * s + ox;
        final y = bd.getInt32(o + 4, Endian.little) * s + oy;
        final z = bd.getInt32(o + 8, Endian.little) * s + oz;
        expect((x - src.positions[i * 3]).abs(), lessThan(0.001));
        expect((y - src.positions[i * 3 + 1]).abs(), lessThan(0.001));
        expect((z - src.positions[i * 3 + 2]).abs(), lessThan(0.001));
      }
    });

    test('RGB round trips through the 16-bit fields', () {
      final off = bd.getUint32(96, Endian.little);
      final src = _cloud();
      for (var i = 0; i < 3; i++) {
        final o = off + i * 67 + 30;
        expect(
          (bd.getUint16(o, Endian.little) / 257).round(),
          src.colors[i * 4],
          reason: 'red',
        );
        expect(
          (bd.getUint16(o + 2, Endian.little) / 257).round(),
          src.colors[i * 4 + 1],
          reason: 'green',
        );
        expect(
          (bd.getUint16(o + 4, Endian.little) / 257).round(),
          src.colors[i * 4 + 2],
          reason: 'blue',
        );
      }
    });

    test('intensity carries sensor confidence; return 1 of 1, unclassified',
        () {
      final off = bd.getUint32(96, Endian.little);
      expect(bd.getUint16(off + 12, Endian.little), (0.5 * 65535).round());
      final ret = bd.getUint8(off + 14);
      expect(ret & 0x0F, 1, reason: 'return number in the low nibble');
      expect(ret >> 4, 1, reason: 'number of returns in the high nibble');
      expect(ret, 0x11, reason: '"1 of 1" with the 4+4-bit split');
      expect(bd.getUint8(off + 15), 0, reason: 'flags + scanner channel 0');
      expect(bd.getUint8(off + 16), 1, reason: 'unclassified');
      expect(bd.getUint8(off + 17), 0, reason: 'user data');
      expect(bd.getInt16(off + 18, Endian.little), 0, reason: 'scan angle');
      expect(
        bd.getUint16(off + 20, Endian.little),
        0,
        reason: 'point source id',
      );
      expect(bd.getFloat64(off + 22, Endian.little), 0.0, reason: 'GPS time');
      expect(bd.getUint16(off + 36, Endian.little), 0, reason: 'no NIR sensor');
      expect(
        bytes.sublist(off + 38, off + 67).every((b) => b == 0),
        true,
        reason: 'waveform packet descriptor stays zero',
      );
    });

    test('no point cloud → mesh vertices, missing colours → white', () {
      final mesh = MeshData(
        positions: Float32List.fromList([0, 0, 0, 1, 0, 0]),
        indices: Uint32List(0),
      );
      final bytes = encodeLasPointCloud(_scan(mesh: mesh));
      final bd = ByteData.sublistView(bytes);
      expect(bd.getUint64(247, Endian.little), 2, reason: 'mesh vertex count');
      final off = bd.getUint32(96, Endian.little);
      expect(bytes.length, off + 2 * 67);
      for (var i = 0; i < 2; i++) {
        final o = off + i * 67 + 30;
        expect(bd.getUint16(o, Endian.little), 65535, reason: 'white');
        expect(bd.getUint16(o + 2, Endian.little), 65535, reason: 'white');
        expect(bd.getUint16(o + 4, Endian.little), 65535, reason: 'white');
      }
    });

    test('an empty scan is still a valid zero-point LAS file', () {
      final bytes = encodeLasPointCloud(_scan());
      final bd = ByteData.sublistView(bytes);
      expect(bd.getUint64(247, Endian.little), 0);
      expect(bytes.length, 375);
      expect(bd.getUint8(104), 10);
      expect(bd.getUint16(105, Endian.little), 67);
    });

    test('the system identifier states the saved cloud origin when known',
        () {
      // Zero-padded to the 32-byte field; strip the padding for comparison.
      String systemId(Scan s) => ascii
          .decode(encodeLasPointCloud(s).sublist(26, 58))
          .replaceAll('\x00', '')
          .trim();

      expect(
        systemId(_scan()..pointCloudOrigin = PointCloudOrigin.processedMesh),
        'Structura cloud=processed-mesh',
        reason: 'the honest provenance, in the spec free-text slot',
      );
      expect(
        systemId(_scan()..pointCloudOrigin = PointCloudOrigin.fusedDepth),
        'Structura cloud=fused-depth',
      );
      expect(
        systemId(_scan()..pointCloudOrigin = PointCloudOrigin.lastFrameDepth),
        'Structura cloud=last-frame-depth',
        reason: 'fits the 32-byte ASCII field exactly',
      );
      // Old scans with no origin keep the legacy identifier — byte-identical
      // export.
      expect(systemId(_scan()), 'Structura');
    });

    test('no per-point confidence → intensity 0 (LAS has no absent value)',
        () {
      // The usual saved cloud: processed mesh vertices, no confidence
      // buffer. Intensity must be the documented 0 ("none"), never a faked
      // plausible value.
      final cloud = PointCloud(
        positions: Float32List.fromList([0, 0, 0, 1, 1, 1]),
        colors: Uint8List.fromList([1, 2, 3, 255, 4, 5, 6, 255]),
      );
      final bytes = encodeLasPointCloud(_scan(cloud: cloud));
      final bd = ByteData.sublistView(bytes);
      final off = bd.getUint32(96, Endian.little);
      for (var i = 0; i < 2; i++) {
        expect(
          bd.getUint16(off + i * 67 + 12, Endian.little),
          0,
          reason: 'intensity stays 0 when the scan has no confidence',
        );
      }
    });
  });

  group('LAS 1.4 VLRs', () {
    test('geotagged scan carries the OGC WKT CRS VLR (EPSG:4979)', () {
      final bytes = encodeLasPointCloud(_scan(cloud: _cloud(), geo: _geo()));
      final bd = ByteData.sublistView(bytes);
      expect(
        bd.getUint32(100, Endian.little),
        1,
        reason: 'exactly the CRS VLR',
      );
      expect(
        bd.getUint16(6, Endian.little) & 0x10,
        0x10,
        reason: 'global encoding bit 4: CRS is WKT',
      );
      expect(ascii.decode(bytes.sublist(377, 392)), 'LASF_Projection');
      expect(bd.getUint16(393, Endian.little), 2112);
      final len = bd.getUint16(395, Endian.little);
      final payload = ascii.decode(bytes.sublist(429, 429 + len));
      expect(payload, startsWith('GEOGCS['));
      expect(payload, contains('"EPSG","4979"'));
      // The spec (LAS 1.4 R15 §3.2.2) requires the WKT VLR data to be a
      // null-terminated string — the terminator is part of the payload.
      expect(payload.codeUnitAt(payload.length - 1), 0x00);
      expect(payload.substring(0, payload.length - 1), endsWith(']]'));
      final off = bd.getUint32(96, Endian.little);
      expect(off, 375 + 54 + len, reason: 'offset to point data skips the VLR');
      expect(bytes.length, off + 3 * 67);
    });

    test('untagged scan has no CRS VLR and stays in the local frame', () {
      final bytes = encodeLasPointCloud(_scan(cloud: _cloud()));
      final bd = ByteData.sublistView(bytes);
      expect(bd.getUint32(100, Endian.little), 0, reason: 'no VLRs');
      expect(
        bd.getUint16(6, Endian.little) & 0x10,
        0,
        reason: 'WKT flag unset without a CRS VLR',
      );
      final off = bd.getUint32(96, Endian.little);
      expect(off, 375, reason: 'point data starts right after the header');
      // first record's X: (10.125 − 10.125) / 0.001 = 0
      expect(bd.getInt32(off, Endian.little), 0);
    });
  });

  test('encoding is deterministic (no Random, no wall clock)', () {
    expect(
      encodeLasPointCloud(_scan(cloud: _cloud(), geo: _geo())),
      encodeLasPointCloud(_scan(cloud: _cloud(), geo: _geo())),
    );
  });
}
