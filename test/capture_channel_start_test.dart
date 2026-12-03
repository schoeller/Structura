import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/capture/capture_channel.dart';

/// The `start` wire contract of [CaptureChannel]: the mode name travels
/// VERBATIM to the native side ('room' / 'object' / 'outdoor' — the strings
/// the plugin maps to its per-mode settings), and Dart sends NO
/// voxel/depth overrides for any preset. The per-mode numbers are the native
/// side's decision, so they live in exactly one place (the plugin's
/// mode→settings mapping) and the UI can never drift from what is applied —
/// the HUD always shows the native-echoed `startInfo` instead.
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

  test('outdoor start sends mode outdoor with no voxel/depth overrides',
      () async {
    await CaptureChannel.instance.start(mode: CaptureMode.outdoor);

    final call = calls.single;
    expect(call.method, 'start');
    final args = call.arguments! as Map<Object?, Object?>;
    expect(args['mode'], 'outdoor');
    expect(args['record'], isFalse);
    // No overrides: the native outdoor preset (50 mm voxels, 0.5–12 m) must
    // be applied, not a Dart-side duplicate of it.
    expect(args.containsKey('voxelSize'), isFalse);
    expect(args.containsKey('minDepth'), isFalse);
    expect(args.containsKey('maxDepth'), isFalse);
  });

  test('room start still sends mode room', () async {
    await CaptureChannel.instance.start(mode: CaptureMode.room);

    final args = calls.single.arguments! as Map<Object?, Object?>;
    expect(args['mode'], 'room');
    expect(args.containsKey('voxelSize'), isFalse);
    expect(args.containsKey('minDepth'), isFalse);
    expect(args.containsKey('maxDepth'), isFalse);
  });

  test('object start still sends mode object', () async {
    await CaptureChannel.instance.start(mode: CaptureMode.object);

    final args = calls.single.arguments! as Map<Object?, Object?>;
    expect(args['mode'], 'object');
    expect(args.containsKey('voxelSize'), isFalse);
    expect(args.containsKey('minDepth'), isFalse);
    expect(args.containsKey('maxDepth'), isFalse);
  });

  test('flatWalls travels only when the caller passes it', () async {
    // Default: the key is ABSENT — existing callers keep the exact wire.
    await CaptureChannel.instance.start(mode: CaptureMode.room);
    var args = calls.single.arguments! as Map<Object?, Object?>;
    expect(args.containsKey('flatWalls'), isFalse);

    calls.clear();
    await CaptureChannel.instance.start(mode: CaptureMode.room, flatWalls: true);
    args = calls.single.arguments! as Map<Object?, Object?>;
    expect(args['flatWalls'], isTrue);

    calls.clear();
    await CaptureChannel.instance.start(
      mode: CaptureMode.room,
      flatWalls: false,
    );
    args = calls.single.arguments! as Map<Object?, Object?>;
    // An explicit false still travels (the native side treats it like off).
    expect(args['flatWalls'], isFalse);
  });
}
