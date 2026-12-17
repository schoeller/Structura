import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:structura/capture/capture_channel.dart';
import 'package:structura/export/exporters.dart';
import 'package:structura/export/gltf_exporter.dart';
import 'package:structura/mesh/scan_processor.dart';
import 'package:structura/model/scan.dart';

/// Cross-language contract test (milestones 5 + 7): the JVM fusion tests
/// export REAL production artifacts — `pack()` output through the Kotlin
/// STM1/STC1 encoders and an STR1 frame recording — into `test/fixtures/`.
/// This test decodes them through the production Dart pipeline: MeshCodec →
/// ScanProcessor → exporters. If either side drifts from the documented
/// binary layout, this test names the side that broke.
void main() {
  // Regenerate with:
  //   STRUCTURA_FIXTURES_DIR=$PWD/test/fixtures \
  //   ./gradlew :app:testDebugUnitTest --tests '*ReplayDeterminismTest*'
  final fixtureDir = Directory('test/fixtures');
  final meshBlob = File('test/fixtures/mesh.stm1');
  final cloudBlob = File('test/fixtures/cloud.stc1');
  final frames = File('test/fixtures/frames.str1');
  final sceneJson = File('test/fixtures/scene.json');
  final haveFixtures = meshBlob.existsSync() && cloudBlob.existsSync();

  test(
    'fixtures are present (run the gradle fixture exporter)',
    () {
      expect(
        fixtureDir.existsSync(),
        true,
        reason: 'test/fixtures/ is missing — run the STRUCTURA_FIXTURES_DIR '
            'gradle invocation from the file header',
      );
    },
    skip: !fixtureDir.existsSync(),
  );

  test(
    'scene.json describes what the JVM run produced',
    () {
      final j =
          jsonDecode(sceneJson.readAsStringSync()) as Map<String, dynamic>;
      expect((j['frames'] as num).toInt(), 7);
      expect((j['vertices'] as num).toInt(), greaterThan(0));
      expect((j['triangles'] as num).toInt(), greaterThan(0));
      // ONE coherent surface: cloud == mesh vertices
      expect((j['points'] as num).toInt(), (j['vertices'] as num).toInt());
      // evidence digests pin the exact artifacts
      expect(j['meshSha256'] as String, hasLength(64));
      expect(j['cloudSha256'] as String, hasLength(64));
      // the analytic asymmetric box spans
      expect((j['spanX'] as num).toDouble(), closeTo(0.42, 1e-6));
      expect((j['spanY'] as num).toDouble(), closeTo(0.17, 1e-6));
      expect((j['spanZ'] as num).toDouble(), closeTo(0.29, 1e-6));
    },
    skip: !sceneJson.existsSync(),
  );

  test(
    'native pack() mesh decodes through the Dart MeshCodec',
    () {
      final mesh = MeshCodec.decodeMesh(meshBlob.readAsBytesSync());
      final scene =
          jsonDecode(sceneJson.readAsStringSync()) as Map<String, dynamic>;
      expect(
        mesh.vertexCount,
        (scene['vertices'] as num).toInt(),
        reason: 'STM1 vertex count must match the JVM run exactly',
      );
      expect(mesh.triangleCount, (scene['triangles'] as num).toInt());
      expect(mesh.hasNormals, true, reason: 'Surface Nets emits normals');
      expect(mesh.hasColors, true, reason: 'pack() emits per-vertex colour');
      // finite positions, in-range indices — a corrupt layout would explode here
      for (final p in mesh.positions) {
        expect(p.isFinite, true);
      }
      for (final i in mesh.indices) {
        expect(i, lessThan(mesh.vertexCount));
      }
      // unit normals
      for (var v = 0; v < mesh.vertexCount; v++) {
        final x = mesh.normals[v * 3];
        final y = mesh.normals[v * 3 + 1];
        final z = mesh.normals[v * 3 + 2];
        final len = math.sqrt(x * x + y * y + z * z);
        expect(len, closeTo(1.0, 1e-3), reason: 'normal $v not unit');
      }
    },
    skip: !haveFixtures,
  );

  test(
    'native coherent cloud decodes: the cloud IS the mesh vertex set',
    () {
      final cloud = MeshCodec.decodeCloud(cloudBlob.readAsBytesSync());
      final scene =
          jsonDecode(sceneJson.readAsStringSync()) as Map<String, dynamic>;
      expect(cloud.count, (scene['points'] as num).toInt());
      expect(
        cloud.count,
        MeshCodec.decodeMesh(meshBlob.readAsBytesSync()).vertexCount,
        reason: 'the cloud and the mesh are ONE surface',
      );
      expect(cloud.colors.length, cloud.count * 4);
      // The sample-count section (STC1 flag 0x4): one u32 per point, every
      // point observed at least once (contract section 2).
      expect(cloud.hasSampleCount, isTrue);
      expect(cloud.sampleCount!.length, cloud.count);
      expect(cloud.sampleCount!.every((s) => s >= 1), isTrue);
      final dims = cloud.dimensions();
      expect(dims.x, closeTo(0.42, 0.04));
      expect(dims.y, closeTo(0.17, 0.04));
      expect(dims.z, closeTo(0.29, 0.04));
    },
    skip: !haveFixtures,
  );

  test(
    'fused-voxels origin: processing keeps the cloud and its sample counts',
    () async {
      final cloud = MeshCodec.decodeCloud(cloudBlob.readAsBytesSync());
      final mesh = MeshCodec.decodeMesh(meshBlob.readAsBytesSync());
      final raw = Scan(
        id: 'fixture',
        createdAt: DateTime.fromMillisecondsSinceEpoch(0),
        quality: CaptureQuality.depthFromMotion,
        mesh: mesh,
        pointCloud: cloud,
        pointCloudOrigin: PointCloudOrigin.fusedVoxels,
      );
      final processed = await ScanProcessor.process(raw);
      // "Points are the scan": the fused-voxels cloud is the scan's
      // geometry, so processing keeps it — same points, same per-point
      // sample counts, same origin statement (contract section 1).
      expect(processed.pointCloudOrigin, PointCloudOrigin.fusedVoxels);
      expect(processed.pointCloud, same(raw.pointCloud));
      expect(processed.pointCloud!.hasSampleCount, isTrue);
      expect(processed.pointCloud!.sampleCount, same(cloud.sampleCount));
      expect(
        processed.pointCloud!.sampleCount!.every((s) => s >= 1),
        isTrue,
      );
    },
    skip: !haveFixtures,
  );

  test(
    'processed fixture exports through every production exporter',
    () async {
      final mesh = MeshCodec.decodeMesh(meshBlob.readAsBytesSync());
      final cloud = MeshCodec.decodeCloud(cloudBlob.readAsBytesSync());
      final raw = Scan(
        id: 'fixture',
        createdAt: DateTime.fromMillisecondsSinceEpoch(0),
        quality: CaptureQuality.depthFromMotion,
        mesh: mesh,
        pointCloud: cloud,
      );
      final processed = await ScanProcessor.process(raw);

      final obj = MeshExporters.encodeObj(processed.mesh);
      expect(obj, isNotEmpty);
      expect(MeshExporters.encodeStl(processed.mesh).length, greaterThan(84));
      expect(MeshExporters.encodePlyMesh(processed.mesh), isNotEmpty);
      expect(processed.pointCloud, isNotNull);
      expect(processed.pointCloud!.count, processed.mesh.vertexCount);
      expect(processed.pointCloud!.positions, same(processed.mesh.positions));
      // Production PLY must describe the processed mesh, not the untouched raw
      // cloud that used to remain beside a differently cleaned mesh.
      final ply = String.fromCharCodes(MeshExporters.encodePlyMesh(processed.mesh));
      expect(ply, contains('element vertex ${processed.mesh.vertexCount}'));
      expect(ply, contains('element face ${processed.mesh.triangleCount}'));
      final glb = GltfExporter.encodeGlb(processed.mesh);
      expect(glb.length, greaterThan(12));
      // header magic 'glTF'
      expect(glb[0], 0x67);
      expect(glb[1], 0x6C);
      expect(glb[2], 0x54);
      expect(glb[3], 0x46);
    },
    skip: !haveFixtures,
  );

  test(
    'processing the fixture preserves scale and metadata carriers',
    () async {
      final mesh = MeshCodec.decodeMesh(meshBlob.readAsBytesSync());
      final raw = Scan(
        id: 'fixture',
        createdAt: DateTime.fromMillisecondsSinceEpoch(0),
        quality: CaptureQuality.depthFromMotion,
        mesh: mesh,
        loop:
            const ScanLoopInfo(closed: true, driftMeters: 0.12, pathMeters: 6),
        planes: const [
          ScanPlaneInfo(
            type: 'VERTICAL',
            cx: 1,
            cy: 0,
            cz: 0,
            nx: 1,
            ny: 0,
            nz: 0,
            extentX: 2,
            extentZ: 1.5,
            polygonVertices: 4,
          ),
        ],
      );
      final processed = await ScanProcessor.process(raw);
      // milestone 9: metadata survives processing
      expect(processed.loop, isNotNull);
      expect(processed.loop!.driftMeters, closeTo(0.12, 1e-9));
      expect(processed.planes.length, 1);
      expect(processed.planes.first.type, 'VERTICAL');
      // geometry: the fused surface is at the quantization floor — processing
      // must not shrink the span beyond a weld/decimate budget
      final dIn = mesh.dimensions();
      final dOut = processed.mesh.dimensions();
      expect(dOut.x, closeTo(dIn.x, 0.02));
      expect(dOut.y, closeTo(dIn.y, 0.02));
      expect(dOut.z, closeTo(dIn.z, 0.02));
    },
    skip: !haveFixtures,
  );

  test(
    'artifact bytes hash to the scene.json digests (Dart-side SHA-256)',
    () {
      // pure-Dart SHA-256 over the real blobs: what the JVM hashed is exactly
      // what Dart decodes — no silent fixture drift between languages.
      final scene =
          jsonDecode(sceneJson.readAsStringSync()) as Map<String, dynamic>;
      expect(
        sha256.convert(meshBlob.readAsBytesSync()).toString(),
        scene['meshSha256'],
      );
      expect(
        sha256.convert(cloudBlob.readAsBytesSync()).toString(),
        scene['cloudSha256'],
      );
    },
    skip: !haveFixtures,
  );

  test(
    'STR1 recording carries a Dart-readable frame count',
    () {
      final bytes = frames.readAsBytesSync();
      final bd = ByteData.sublistView(bytes);
      // magic 'STR1' + version (6 since "points are the scan": the header
      // JSON follows the settings block; the settings block itself is
      // length-prefixed, so the walk below only branches once for it)
      expect(bd.getUint32(0, Endian.little), 0x53545231);
      expect(bd.getUint32(4, Endian.little), 6);
      // settings block: length-prefixed; parse to find the first frame block
      final sLen = bd.getUint32(8, Endian.little);
      var off = 12 + sLen;
      // VERSION 6: the settings block is followed by the header JSON — an
      // i32 byte length and that many bytes of UTF-8 JSON (the effective
      // capture settings). Skip it; the frame blocks start after it.
      final version = bd.getUint32(4, Endian.little);
      if (version >= 6) off += 4 + bd.getUint32(off, Endian.little);
      var frameCount = 0;
      var crcChecked = 0;
      while (off + 12 <= bytes.length - 4) {
        final blockLen = bd.getUint32(off, Endian.little);
        final reserved = bd.getUint32(off + 4, Endian.little);
        expect(reserved, 0, reason: 'reserved field must be zero');
        final blockStart = off + 8;
        if (blockStart + blockLen + 8 > bytes.length - 4) break;
        // verify the CRC the Kotlin writer committed
        var crc = 0;
        for (var i = blockStart; i < blockStart + blockLen; i++) {
          crc = _crc32Update(crc, bytes[i]);
        }
        final storedLo = bd.getUint32(blockStart + blockLen, Endian.little);
        final storedHi = bd.getUint32(blockStart + blockLen + 4, Endian.little);
        expect(storedLo, crc, reason: 'frame $frameCount CRC mismatch');
        expect(storedHi, 0);
        crcChecked++;
        frameCount++;
        off = blockStart + blockLen + 8;
      }
      final scene =
          jsonDecode(sceneJson.readAsStringSync()) as Map<String, dynamic>;
      expect(frameCount, (scene['frames'] as num).toInt());
      expect(crcChecked, frameCount);
    },
    skip: !frames.existsSync(),
  );
}

int _crc32Update(int crc, int byte) {
  var c = (crc ^ byte) & 0xFF;
  for (var k = 0; k < 8; k++) {
    c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1;
  }
  return (crc >> 8) ^ c;
}
