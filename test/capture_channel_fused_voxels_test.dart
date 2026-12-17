import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/capture/capture_channel.dart';
import 'package:structura/model/scan.dart';

/// The NEW optional result-map key `pointCloudOrigin` (CONTRACT v2 section
/// 1, item D-1b): `fused-voxels` for a NON-EMPTY cloud names the cloud as
/// the scan's geometry and is honoured — the cloud keeps its own arrays.
/// `fused-voxels` for an empty cloud is refused (fall back to the inference
/// of today, a note goes into the diagnostics); the three wire names of
/// today and an absent key behave exactly as today. Both `finish` and
/// `checkpoint` take the same `_finalize` path; `replayRecording` resolves
/// the same key. No plugin on this branch sends the key: the maps are
/// hand-built.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('structura/capture');

  tearDown(() {
    CaptureChannel.instance.simulate = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  void reply(String method, Map<Object?, Object?> body) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      return call.method == method ? body : null;
    });
  }

  Uint8List meshBlob() => MeshCodec.encodeMesh(
        MeshData(positions: Float32List(0), indices: Uint32List(0)),
      );

  Uint8List cloudBlob() => MeshCodec.encodeCloud(
        PointCloud(
          positions: Float32List.fromList([0, 0, 0, 1, 0, 0, 0, 1, 0]),
          colors: Uint8List.fromList([1, 2, 3, 255, 4, 5, 6, 255, 7, 8, 9, 255]),
          confidence: Float32List.fromList([0.5, 0.75, 1.0]),
          sampleCount: Uint32List.fromList([12, 3, 7]),
          pointClass: Uint8List.fromList([2, 32, 0]),
        ),
      );

  test("finish + 'fused-voxels' (non-empty cloud) → fusedVoxels, arrays kept",
      () async {
    reply('finish', {
      'id': 'fv-1',
      'quality': 'lidar',
      'mesh': meshBlob(),
      'pointCloud': cloudBlob(),
      'pointCloudOrigin': 'fused-voxels',
    });
    final scan = await CaptureChannel.instance.finish().then((r) => r.scan);
    expect(scan.pointCloudOrigin, PointCloudOrigin.fusedVoxels);
    expect(scan.pointCloud?.count, 3);
    expect(scan.pointCloud?.confidence, [0.5, 0.75, 1.0]);
    expect(scan.pointCloud?.sampleCount, [12, 3, 7]);
    expect(scan.pointCloud?.pointClass, [2, 32, 0]);
  });

  test("checkpoint takes the same path: 'fused-voxels' → fusedVoxels",
      () async {
    reply('checkpoint', {
      'id': 'fv-2',
      'quality': 'depthFromMotion',
      'mesh': meshBlob(),
      'pointCloud': cloudBlob(),
      'pointCloudOrigin': 'fused-voxels',
    });
    final scan = await CaptureChannel.instance.checkpoint().then((r) => r.scan);
    expect(scan.pointCloudOrigin, PointCloudOrigin.fusedVoxels);
  });

  test("'fused-voxels' with an EMPTY cloud is refused: inference + note",
      () async {
    reply('finish', {
      'id': 'fv-3',
      'quality': 'lidar',
      'mesh': meshBlob(),
      'pointCloud': MeshCodec.encodeCloud(
        PointCloud(positions: Float32List(0)),
      ),
      'pointCloudOrigin': 'fused-voxels',
    });
    final scan = await CaptureChannel.instance.finish().then((r) => r.scan);
    expect(scan.pointCloudOrigin, PointCloudOrigin.lastFrameDepth);
    final diagnostics = scan.diagnosticsJson;
    expect(diagnostics, isNotNull);
    expect(diagnostics, contains('pointCloudOriginRefused'));
    expect(diagnostics, contains('fused-voxels'));
  });

  test("'fused-voxels' with NO cloud key is refused: inference + note",
      () async {
    reply('finish', {
      'id': 'fv-4',
      'quality': 'depthFromMotion',
      'mesh': meshBlob(),
      'pointCloudOrigin': 'fused-voxels',
    });
    final scan = await CaptureChannel.instance.finish().then((r) => r.scan);
    expect(scan.pointCloudOrigin, PointCloudOrigin.fusedDepth);
    expect(scan.diagnosticsJson, contains('pointCloudOriginRefused'));
  });

  test('a diagnostics object survives the note beside its own keys', () async {
    reply('finish', {
      'id': 'fv-5',
      'quality': 'lidar',
      'mesh': meshBlob(),
      'pointCloudOrigin': 'fused-voxels', // no cloud at all
      'diagnostics': '{"settings":{"mode":"room"},"frames":10}',
    });
    final scan = await CaptureChannel.instance.finish().then((r) => r.scan);
    final d = scan.diagnosticsJson!;
    expect(d, contains('"settings"'));
    expect(d, contains('"frames":10'));
    expect(d, contains('pointCloudOriginRefused'));
  });

  test('the three wire names of today behave as today (inference, no note)',
      () async {
    for (final entry in {
      'last-frame-depth': (CaptureQuality.lidar, PointCloudOrigin.lastFrameDepth),
      'fused-depth': (
        CaptureQuality.depthFromMotion,
        PointCloudOrigin.fusedDepth
      ),
      'processed-mesh': (CaptureQuality.lidar, PointCloudOrigin.lastFrameDepth),
      'something-unknown': (
        CaptureQuality.depthFromMotion,
        PointCloudOrigin.fusedDepth
      ),
    }.entries) {
      reply('finish', {
        'id': 'names-${entry.key}',
        'quality': entry.value.$1.name,
        'mesh': meshBlob(),
        'pointCloud': cloudBlob(),
        'pointCloudOrigin': entry.key,
      });
      final scan = await CaptureChannel.instance.finish().then((r) => r.scan);
      expect(
        scan.pointCloudOrigin,
        entry.value.$2,
        reason: "wire name '${entry.key}'",
      );
      expect(
        scan.diagnosticsJson,
        isNull,
        reason: "wire name '${entry.key}' must not add a note",
      );
    }
  });

  test('no key at all behaves as today (inference, diagnostics untouched)',
      () async {
    reply('finish', {
      'id': 'absent-1',
      'quality': 'lidar',
      'mesh': meshBlob(),
      'pointCloud': cloudBlob(),
      'diagnostics': '{"frames":3}',
    });
    final scan = await CaptureChannel.instance.finish().then((r) => r.scan);
    expect(scan.pointCloudOrigin, PointCloudOrigin.lastFrameDepth);
    expect(scan.diagnosticsJson, '{"frames":3}');
  });

  test("replayRecording: 'fused-voxels' honoured, absent key → fused-depth",
      () async {
    reply('replayRecording', {
      'id': 'rp-1',
      'quality': 'depthFromMotion',
      'mesh': meshBlob(),
      'pointCloud': cloudBlob(),
      'pointCloudOrigin': 'fused-voxels',
    });
    final scan1 = await CaptureChannel.instance
        .replayRecording('/tmp/none.str1')
        .then((r) => r.scan!);
    expect(scan1.pointCloudOrigin, PointCloudOrigin.fusedVoxels);

    reply('replayRecording', {
      'id': 'rp-2',
      'quality': 'depthFromMotion',
      'mesh': meshBlob(),
      'pointCloud': cloudBlob(),
    });
    final scan2 = await CaptureChannel.instance
        .replayRecording('/tmp/none.str1')
        .then((r) => r.scan!);
    expect(scan2.pointCloudOrigin, PointCloudOrigin.fusedDepth);
  });
}
