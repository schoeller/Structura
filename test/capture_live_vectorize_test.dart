import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math_64.dart';

import 'package:structura/capture/capture_channel.dart';
import 'package:structura/vectorize/live_fit.dart';

/// The Phase 2 live-vectorize wire contract of [CaptureChannel]:
///   • `start` sends `liveVectorize` ONLY when the caller passes it, so
///     flag-off captures keep the exact wire format (iOS / older native
///     builds never see the key);
///   • the `distanceWeight` start key follows the same rule (sent ONLY when
///     non-null — it overrides the native weight default for one scan);
///   • progress events decode the `live*` keys (`liveSeq`, `livePointCount`,
///     `livePoints` as a float32 view, `livePlaneCount`, `livePlanes`) and
///     tolerate their absence (iOS / flag OFF → all null, never throw);
///   • the stale-snapshot gate drops any event whose `liveSeq` is not
///     greater than the last accepted one.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('structura/capture');
  final calls = <MethodCall>[];

  setUp(() {
    calls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  group('start wire contract', () {
    test('default start sends NO liveVectorize key', () async {
      await CaptureChannel.instance.start(mode: CaptureMode.room);
      final args = calls.single.arguments! as Map<Object?, Object?>;
      expect(args.containsKey('liveVectorize'), isFalse);
    });

    test('liveVectorize: true travels as true', () async {
      await CaptureChannel.instance.start(
        mode: CaptureMode.room,
        liveVectorize: true,
      );
      final args = calls.single.arguments! as Map<Object?, Object?>;
      expect(args['liveVectorize'], isTrue);
    });

    test('an explicit false still travels (the native side treats it off)',
        () async {
      await CaptureChannel.instance.start(
        mode: CaptureMode.room,
        liveVectorize: false,
      );
      final args = calls.single.arguments! as Map<Object?, Object?>;
      expect(args['liveVectorize'], isFalse);
    });
  });

  group('distanceWeight wire contract', () {
    test('default start sends NO distanceWeight key', () async {
      await CaptureChannel.instance.start(mode: CaptureMode.room);
      final args = calls.single.arguments! as Map<Object?, Object?>;
      expect(args.containsKey('distanceWeight'), isFalse);
    });

    test('distanceWeight: false travels as false', () async {
      await CaptureChannel.instance.start(
        mode: CaptureMode.room,
        distanceWeight: false,
      );
      final args = calls.single.arguments! as Map<Object?, Object?>;
      expect(args['distanceWeight'], isFalse);
    });

    test('distanceWeight: true travels as true', () async {
      await CaptureChannel.instance.start(
        mode: CaptureMode.room,
        distanceWeight: true,
      );
      final args = calls.single.arguments! as Map<Object?, Object?>;
      expect(args['distanceWeight'], isTrue);
    });
  });

  group('event parsing', () {
    test('live keys decode: seq, counts, float32 point view, plane seeds',
        () {
      final bd = ByteData(9 * 4);
      for (var i = 0; i < 9; i++) {
        bd.setFloat32(i * 4, i + 0.5, Endian.little);
      }
      final e = CaptureEvent.fromMap(<Object?, Object?>{
        'coverage': 0.5,
        'frameCount': 12,
        'liveSeq': 7,
        'livePointCount': 3,
        'livePoints': bd.buffer.asUint8List(),
        'livePlaneCount': 2,
        'livePlanes': <Object?>[
          <Object?, Object?>{
            'nx': 0.0, 'ny': 1.0, 'nz': 0.0,
            'cx': 1.0, 'cy': -1.5, 'cz': 2.0,
          },
          <Object?, Object?>{
            'nx': 1.0, 'ny': 0.0, 'nz': 0.0,
            'cx': 2.0, 'cy': 0.0, 'cz': 0.0,
          },
          'garbage-entry',
        ],
      });

      expect(e.liveSeq, 7);
      expect(e.livePointCount, 3);
      final points = e.livePoints;
      expect(points, isNotNull);
      expect(points, hasLength(9)); // 3 XYZ triples as float32
      expect(points![0], closeTo(0.5, 1e-6));
      expect(points[8], closeTo(8.5, 1e-6));

      expect(e.livePlaneCount, 2);
      final planes = e.livePlanes!;
      expect(planes, hasLength(2)); // the garbage entry is skipped
      expect(planes[0].normal, Vector3(0, 1, 0));
      expect(planes[0].centre, Vector3(1, -1.5, 2));
      expect(planes[1].normal, Vector3(1, 0, 0));
    });

    test('absent live keys (iOS / flag OFF) → all null, event unchanged',
        () {
      final e = CaptureEvent.fromMap(<Object?, Object?>{
        'coverage': 0.25,
        'vertexCount': 900,
      });
      expect(e.liveSeq, isNull);
      expect(e.livePointCount, isNull);
      expect(e.livePoints, isNull);
      expect(e.livePlaneCount, isNull);
      expect(e.livePlanes, isNull);
      expect(e.coverage, 0.25);
    });

    test('malformed livePoints (not whole 4-byte floats, or too short) → '
        'null, never throws', () {
      expect(
        CaptureEvent.fromMap({
          'livePoints': Uint8List.fromList(const [1, 2, 3, 4, 5]),
        }).livePoints,
        isNull,
      );
      expect(
        CaptureEvent.fromMap({
          'livePoints': Uint8List.fromList(const [1, 2, 3]),
        }).livePoints,
        isNull,
      );
      expect(
        CaptureEvent.fromMap({
          'livePoints': 'not-bytes',
        }).livePoints,
        isNull,
      );
    });

    test('the decoded points feed the live fit input directly (a view of '
        'the wire bytes, little-endian float32 XYZ triples)', () {
      final bd = ByteData(6 * 4);
      final values = <double>[1, 2, 3, 4, 5, 6];
      for (var i = 0; i < values.length; i++) {
        bd.setFloat32(i * 4, values[i], Endian.little);
      }
      final e = CaptureEvent.fromMap({
        'liveSeq': 1,
        'livePoints': bd.buffer.asUint8List(),
      });
      final input = LiveFitInput(
        seq: e.liveSeq!,
        positions: e.livePoints!,
        planes: e.livePlanes ?? const [],
      );
      expect(input.positions.length, 6);
      expect(input.seq, 1);
    });
  });

  group('LiveSeqGate', () {
    CaptureEvent withSeq(int? seq) => CaptureEvent.fromMap({
          if (seq != null) 'liveSeq': seq,
        });

    test('accepts a greater seq, drops equal-or-lower ones', () {
      final gate = LiveSeqGate();
      expect(gate.accepts(withSeq(5)), isTrue);
      expect(gate.accepts(withSeq(5)), isFalse, reason: 'repeat is stale');
      expect(gate.accepts(withSeq(4)), isFalse, reason: 'older is stale');
      expect(gate.accepts(withSeq(6)), isTrue);
    });

    test('events without a liveSeq always pass (not live snapshots)', () {
      final gate = LiveSeqGate();
      expect(gate.accepts(withSeq(null)), isTrue);
      expect(gate.accepts(withSeq(1)), isTrue);
      expect(gate.accepts(withSeq(null)), isTrue);
    });

    test('reset forgets the last seq (session restart / checkpoint '
        'continue)', () {
      final gate = LiveSeqGate();
      expect(gate.accepts(withSeq(10)), isTrue);
      gate.reset();
      expect(gate.accepts(withSeq(1)), isTrue);
    });
  });
}
