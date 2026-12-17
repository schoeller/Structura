import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:structura/capture/capture_channel.dart';
import 'package:structura/model/scan.dart';
import 'package:vector_math/vector_math_64.dart';

/// The STC1 cloud blob's two new sections — sample count (flag `0x4`, u32
/// per point) and classification (flag `0x8`, u8 per point) — plus the
/// `fused-voxels` origin (CONTRACT v2 sections 2 and 1, item D-1a).
///
/// Every combination of the four flag bits must round trip, a blob cut
/// short must fail, an unknown flag bit must be refused BY NAME, and a
/// blob of today's flags (0x0–0x3) must decode exactly as before (both new
/// arrays null). Nothing here needs a plugin: the blobs are hand-built.
void main() {
  // A three-point cloud with the arrays a given flag combination declares.
  // positions 3 × (x, y, z); colours RGBA; confidence f32; sampleCount u32;
  // pointClass u8.
  PointCloud cloudFor(int flags) => PointCloud(
        positions: Float32List.fromList([
          0.5, 1.0, 1.5, //
          2.0, 2.5, 3.0, //
          -1.0, -2.0, -3.0,
        ]),
        colors: (flags & 0x1) != 0
            ? Uint8List.fromList([255, 128, 0, 255, 1, 2, 3, 4, 9, 8, 7, 6])
            : null,
        confidence: (flags & 0x2) != 0
            ? Float32List.fromList([0.25, 0.5, 1.0])
            : null,
        sampleCount: (flags & 0x4) != 0
            ? Uint32List.fromList([17, 1, 4294967295])
            : null,
        pointClass: (flags & 0x8) != 0
            ? Uint8List.fromList([0, 2, 37])
            : null,
      );

  void expectSameCloud(PointCloud a, PointCloud b, int flags) {
    expect(b.count, a.count);
    expect(b.positions, a.positions);
    expect(b.colors, a.colors, reason: 'flags 0x${flags.toRadixString(16)}');
    expect(b.confidence, a.confidence, reason: 'flags 0x${flags.toRadixString(16)}');
    expect(
      b.sampleCount,
      a.sampleCount,
      reason: 'flags 0x${flags.toRadixString(16)}',
    );
    expect(
      b.pointClass,
      a.pointClass,
      reason: 'flags 0x${flags.toRadixString(16)}',
    );
  }

  test('each of the fifteen flag combinations round trips a 3-point cloud',
      () {
    for (var flags = 1; flags <= 0xF; flags++) {
      final cloud = cloudFor(flags);
      final decoded = MeshCodec.decodeCloud(MeshCodec.encodeCloud(cloud));
      expectSameCloud(cloud, decoded, flags);
    }
  });

  test('flags 0x0 decodes with both new arrays null', () {
    final decoded =
        MeshCodec.decodeCloud(MeshCodec.encodeCloud(cloudFor(0x0)));
    expect(decoded.sampleCount, isNull);
    expect(decoded.pointClass, isNull);
  });

  test('a blob of today\'s flags 0x3 decodes with both new arrays null', () {
    final decoded =
        MeshCodec.decodeCloud(MeshCodec.encodeCloud(cloudFor(0x3)));
    expect(decoded.colors.length, 12);
    expect(decoded.confidence.length, 3);
    expect(decoded.sampleCount, isNull);
    expect(decoded.pointClass, isNull);
  });

  test('a blob cut short by one byte throws for every flag combination', () {
    for (var flags = 0; flags <= 0xF; flags++) {
      final full = MeshCodec.encodeCloud(cloudFor(flags));
      final truncated = Uint8List.sublistView(full, 0, full.length - 1);
      expect(
        () => MeshCodec.decodeCloud(truncated),
        throwsFormatException,
        reason: 'flags 0x${flags.toRadixString(16)}',
      );
    }
  });

  test('flag 0x10 throws and names the flags', () {
    // Hand-built header: magic, 1 point, flags with an unknown bit, one
    // position triple so the section data is present.
    final b = ByteData(12 + 12);
    b.setUint32(0, MeshCodec.cloudMagic, Endian.little);
    b.setUint32(4, 1, Endian.little);
    b.setUint32(8, 0x10, Endian.little);
    b.setFloat32(12, 0, Endian.little);
    b.setFloat32(16, 0, Endian.little);
    b.setFloat32(20, 0, Endian.little);
    expect(
      () => MeshCodec.decodeCloud(b.buffer.asUint8List()),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('0x10'),
        ),
      ),
    );
  });

  test('no plugin on this branch: flags 0x4 | 0x8 stay inside the readable '
      'mask the decoder of MAIN will meet first', () {
    // The merge order is Dart first: this build's own encoder must never
    // set a bit its own decoder refuses (it stays mergeable with plugin
    // branches that add 0x4 later).
    final encoded = MeshCodec.encodeCloud(cloudFor(0xC));
    final flags =
        ByteData.sublistView(encoded).getUint32(8, Endian.little);
    expect(flags & ~0xF, 0);
    expect(flags & 0x4, 0x4);
    expect(flags & 0x8, 0x8);
  });

  test('a length-mismatched array is null, a matching one is kept', () {
    final base = Float32List.fromList([0, 0, 0, 1, 1, 1]);
    expect(
      PointCloud(positions: base, sampleCount: Uint32List.fromList([1]))
          .sampleCount,
      isNull,
    );
    expect(
      PointCloud(positions: base, pointClass: Uint8List.fromList([2]))
          .pointClass,
      isNull,
    );
    final kept = PointCloud(
      positions: base,
      sampleCount: Uint32List.fromList([3, 4]),
      pointClass: Uint8List.fromList([0, 33]),
    );
    expect(kept.sampleCount, isNotNull);
    expect(kept.pointClass, isNotNull);
  });

  test('copyWith and transformedBy carry the arrays unchanged', () {
    final cloud = cloudFor(0xF);
    final t = Matrix4.identity()..translateByDouble(1.0, 2.0, 3.0, 1.0);
    final moved = cloud.transformedBy(t);
    expect(moved.positions[0], cloud.positions[0] + 1.0);
    expect(moved.positions[1], cloud.positions[1] + 2.0);
    expect(moved.sampleCount, cloud.sampleCount);
    expect(moved.pointClass, cloud.pointClass);
    expect(moved.confidence, cloud.confidence);
    expect(moved.colors, cloud.colors);

    final copied = cloud.copyWith();
    expect(copied.sampleCount, same(cloud.sampleCount));
    expect(copied.pointClass, same(cloud.pointClass));
  });

  test('fused-voxels: wire name exact, tolerant parse unchanged', () {
    expect(PointCloudOrigin.fusedVoxels.wireName, 'fused-voxels');
    expect(
      PointCloudOrigin.tryFromName('fused-voxels'),
      PointCloudOrigin.fusedVoxels,
    );
    // The three wire names of today are unchanged.
    expect(PointCloudOrigin.lastFrameDepth.wireName, 'last-frame-depth');
    expect(PointCloudOrigin.fusedDepth.wireName, 'fused-depth');
    expect(PointCloudOrigin.processedMesh.wireName, 'processed-mesh');
    // Tolerant parse behaves as today for unknown / absent names.
    expect(PointCloudOrigin.tryFromName(null), isNull);
    expect(PointCloudOrigin.tryFromName(''), isNull);
    expect(PointCloudOrigin.tryFromName('fused-voxels-2'), isNull);
    expect(PointCloudOrigin.tryFromName('something-future'), isNull);
  });

  test('the fusedVoxels sentence is platform-neutral ("points", not "means")',
      () {
    final s = PointCloudOrigin.fusedVoxels.sentence(
      count: 42,
      confidence: true,
    );
    expect(s, contains('42'));
    expect(s, contains('fused voxel points of the whole scan'));
    expect(s, isNot(contains('means')), reason: 'no iOS-only claim');
    expect(s, contains('confidence'));
  });
}
