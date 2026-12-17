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
/// today, an unknown or non-string value, and an absent key behave exactly
/// as today — with one N8 addition: beside the 0x4/0x8 arrays every
/// not-honoured key leaves its note in the diagnostics. Both `finish` and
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

  /// Today's cloud shape: positions + colour + confidence, NO sample-count /
  /// class arrays (today's plugins never send flags 0x4/0x8).
  Uint8List arrayLessCloudBlob() => MeshCodec.encodeCloud(
        PointCloud(
          positions: Float32List.fromList([0, 0, 0, 1, 0, 0, 0, 1, 0]),
          colors: Uint8List.fromList([1, 2, 3, 255, 4, 5, 6, 255, 7, 8, 9, 255]),
          confidence: Float32List.fromList([0.5, 0.75, 1.0]),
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

  test('the three wire names of today behave as today (inference) — beside '
      'the arrays they now leave the N8 note', () async {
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
      final diagnostics = scan.diagnosticsJson;
      expect(diagnostics, isNotNull, reason: "wire name '${entry.key}'");
      expect(
        diagnostics,
        contains('pointCloudOriginNotFusedVoxels'),
        reason: "wire name '${entry.key}' beside the 0x4/0x8 arrays",
      );
      expect(diagnostics, contains(entry.key));
    }
  });

  test('the three wire names of today WITHOUT the arrays: as today, no note',
      () async {
    for (final entry in {
      'last-frame-depth': CaptureQuality.lidar,
      'fused-depth': CaptureQuality.depthFromMotion,
      'processed-mesh': CaptureQuality.lidar,
      'something-unknown': CaptureQuality.depthFromMotion,
    }.entries) {
      reply('finish', {
        'id': 'arrayless-${entry.key}',
        'quality': entry.value.name,
        'mesh': meshBlob(),
        'pointCloud': arrayLessCloudBlob(),
        'pointCloudOrigin': entry.key,
      });
      final scan = await CaptureChannel.instance.finish().then((r) => r.scan);
      expect(
        scan.diagnosticsJson,
        isNull,
        reason: "wire name '${entry.key}' without arrays must not add a note",
      );
    }
  });

  test('a NON-STRING pointCloudOrigin beside the arrays leaves the N8 note',
      () async {
    reply('finish', {
      'id': 'nonstring-1',
      'quality': 'lidar',
      'mesh': meshBlob(),
      'pointCloud': cloudBlob(),
      'pointCloudOrigin': 42,
    });
    final scan = await CaptureChannel.instance.finish().then((r) => r.scan);
    expect(scan.pointCloudOrigin, PointCloudOrigin.lastFrameDepth);
    final diagnostics = scan.diagnosticsJson!;
    expect(diagnostics, contains('pointCloudOriginNotFusedVoxels'));
    expect(diagnostics, contains('42'));
  });

  test('no key at all behaves as today (inference, diagnostics untouched)',
      () async {
    reply('finish', {
      'id': 'absent-1',
      'quality': 'lidar',
      'mesh': meshBlob(),
      // Today's cloud shape (no 0x4/0x8 arrays): the diagnostics of today
      // stay untouched. An array blob without the key is N5, tested below.
      'pointCloud': arrayLessCloudBlob(),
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

  test('N3: a refusal over a NON-JSON diagnostics keeps the raw text beside '
      'the note', () async {
    reply('finish', {
      'id': 'fv-n3',
      'quality': 'lidar',
      'mesh': meshBlob(),
      'pointCloudOrigin': 'fused-voxels', // no cloud at all → refused
      'diagnostics': 'not json at all',
    });
    final scan = await CaptureChannel.instance.finish().then((r) => r.scan);
    final d = scan.diagnosticsJson!;
    expect(d, contains('pointCloudOriginRefused'));
    expect(
      d,
      contains('pointCloudOriginRefusedRawDiagnostics'),
    );
    expect(
      d,
      contains('not json at all'),
      reason: 'the plugin payload is kept, never dropped',
    );
  });

  test('N4: the refusal note lands in ReplayOutcome.report as well as in '
      'scan.diagnosticsJson', () async {
    reply('replayRecording', {
      'id': 'rp-n4',
      'quality': 'depthFromMotion',
      'mesh': meshBlob(),
      'pointCloudOrigin': 'fused-voxels', // no cloud at all → refused
      'replay': '{"meshSha256":"abc","appliedRecipe":{}}',
    });
    final outcome =
        await CaptureChannel.instance.replayRecording('/tmp/none.str1');
    expect(outcome.error, isNull);
    expect(outcome.report, isNotNull);
    expect(outcome.report!['meshSha256'], 'abc');
    expect(outcome.report!['pointCloudOriginRefused'], contains('refused'));
    expect(
      outcome.scan!.diagnosticsJson,
      contains('pointCloudOriginRefused'),
    );
  });

  test('N5: arrays without the origin key: today\'s handling plus a '
      'pointCloudArraysWithoutOrigin note', () async {
    reply('finish', {
      'id': 'fv-n5',
      'quality': 'lidar',
      'mesh': meshBlob(),
      'pointCloud': cloudBlob(), // flags 0x4 + 0x8, NO origin key
      'diagnostics': '{"frames":3}',
    });
    final scan = await CaptureChannel.instance.finish().then((r) => r.scan);
    // Today's handling: the origin is inferred, nothing throws.
    expect(scan.pointCloudOrigin, PointCloudOrigin.lastFrameDepth);
    final d = scan.diagnosticsJson!;
    expect(d, contains('"frames":3'), reason: 'prior keys survive');
    expect(d, contains('pointCloudArraysWithoutOrigin'));

    // An arrays-LESS cloud without the key: no note — today's wire is
    // untouched.
    reply('finish', {
      'id': 'fv-n5b',
      'quality': 'lidar',
      'mesh': meshBlob(),
      'pointCloud': arrayLessCloudBlob(),
    });
    final plain = await CaptureChannel.instance.finish().then((r) => r.scan);
    expect(plain.pointCloudOrigin, PointCloudOrigin.lastFrameDepth);
    expect(plain.diagnosticsJson, isNull);
  });
}
