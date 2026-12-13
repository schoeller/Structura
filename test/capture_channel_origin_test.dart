import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/capture/capture_channel.dart';
import 'package:structura/model/scan.dart';

/// The scan handed over at finish states where its (still native) point
/// cloud comes from: the LAST camera frame's sceneDepth on iOS (quality
/// 'lidar' is iOS-only) and the whole fused TSDF surface on Android. The
/// value is a statement about the native blob — processing later replaces
/// the cloud and the statement with it (see scan_processor_test.dart).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('structura/capture');

  tearDown(() {
    CaptureChannel.instance.simulate = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  Future<Scan> finishFrom(Map<Object?, Object?> reply) async {
    TestWidgetsFlutterBinding.ensureInitialized();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'finish') return reply;
      return null;
    });
    final result = await CaptureChannel.instance.finish();
    return result.scan;
  }

  Uint8List meshBlob() => MeshCodec.encodeMesh(
        MeshData(positions: Float32List(0), indices: Uint32List(0)),
      );

  Uint8List cloudBlob() => MeshCodec.encodeCloud(
        PointCloud(positions: Float32List.fromList([0, 0, 0, 1, 0, 0])),
      );

  test("iOS finish ('lidar') → last-frame-depth", () async {
    final scan = await finishFrom({
      'id': 'ios-1',
      'quality': 'lidar',
      'mesh': meshBlob(),
      'pointCloud': cloudBlob(),
    });
    expect(scan.pointCloudOrigin, PointCloudOrigin.lastFrameDepth);
  });

  test("Android finish ('depthFromMotion') → fused-depth", () async {
    final scan = await finishFrom({
      'id': 'android-1',
      'quality': 'depthFromMotion',
      'mesh': meshBlob(),
      'pointCloud': cloudBlob(),
    });
    expect(scan.pointCloudOrigin, PointCloudOrigin.fusedDepth);
  });

  test('unknown quality degrades to the fused-depth statement (no throw)',
      () async {
    final scan = await finishFrom({
      'id': 'future-1',
      'quality': 'something-new',
      'mesh': meshBlob(),
      'pointCloud': cloudBlob(),
    });
    expect(scan.quality, CaptureQuality.unknown);
    expect(scan.pointCloudOrigin, PointCloudOrigin.fusedDepth);
  });
}
