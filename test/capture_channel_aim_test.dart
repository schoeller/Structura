import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:structura/capture/capture_channel.dart';

/// The aim-to-fit wire contract of [CaptureEvent]: the four optional keys
/// (`cameraPosition`, `cameraForward`, `liveFeatureCount`,
/// `liveFeaturePoints` — float32 LE XYZ triples) parse tolerantly and are
/// ALL nullable: an iOS / older-native event without them decodes exactly as
/// before, and a malformed value never throws on the event thread.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Uint8List float32Bytes(List<double> values) {
    final bd = ByteData(values.length * 4);
    for (var i = 0; i < values.length; i++) {
      bd.setFloat32(i * 4, values[i], Endian.little);
    }
    return bd.buffer.asUint8List();
  }

  group('aim keys decode', () {
    test('pose lists, feature count and the float32 feature view', () {
      final e = CaptureEvent.fromMap(<Object?, Object?>{
        'coverage': 0.5,
        'cameraPosition': <Object?>[0.5, -1, 2],
        'cameraForward': <Object?>[0.0, 0.0, -1.0],
        'liveFeatureCount': 3,
        'liveFeaturePoints': float32Bytes(const [1, 2, 3, 4, 5, 6, 7, 8, 9]),
      });
      expect(e.cameraPosition, [0.5, -1.0, 2.0]);
      expect(e.cameraForward, [0.0, 0.0, -1.0]);
      expect(e.liveFeatureCount, 3);
      final pts = e.liveFeaturePoints;
      expect(pts, hasLength(9));
      expect(pts![0], closeTo(1, 1e-6));
      expect(pts[8], closeTo(9, 1e-6));
    });

    test('integer entries in the pose lists read as doubles (List<num>)', () {
      final e = CaptureEvent.fromMap(<Object?, Object?>{
        'cameraPosition': <Object?>[0, 1, 2],
      });
      expect(e.cameraPosition, [0.0, 1.0, 2.0]);
    });

    test('absent keys (iOS / older native builds) → all null', () {
      final e = CaptureEvent.fromMap(<Object?, Object?>{
        'coverage': 0.25,
        'vertexCount': 900,
      });
      expect(e.cameraPosition, isNull);
      expect(e.cameraForward, isNull);
      expect(e.liveFeatureCount, isNull);
      expect(e.liveFeaturePoints, isNull);
      expect(e.coverage, 0.25);
    });

    test('malformed values never throw: wrong types, short lists, garbage '
        'bytes', () {
      expect(
        CaptureEvent.fromMap({
          'cameraPosition': 'not-a-list',
        }).cameraPosition,
        isNull,
      );
      expect(
        CaptureEvent.fromMap({
          'cameraPosition': <Object?>[1.0, 2.0],
        }).cameraPosition,
        isNull,
        reason: 'fewer than three entries is no pose',
      );
      expect(
        CaptureEvent.fromMap({
          'cameraForward': <Object?>[1.0, 'garbage', 3.0],
        }).cameraForward,
        [1.0, 0.0, 3.0],
        reason: 'a non-num entry reads as 0 — tolerant by contract',
      );
      expect(
        CaptureEvent.fromMap({
          'liveFeatureCount': 'many',
        }).liveFeatureCount,
        isNull,
      );
      expect(
        CaptureEvent.fromMap({
          'liveFeaturePoints': Uint8List.fromList(const [1, 2, 3]),
        }).liveFeaturePoints,
        isNull,
        reason: 'not a whole float32 triple is dropped',
      );
      expect(
        CaptureEvent.fromMap({
          'liveFeaturePoints': 'not-bytes',
        }).liveFeaturePoints,
        isNull,
      );
    });
  });
}
