import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:structura/model/scan.dart';
import 'package:structura/storage/scan_store.dart';

/// Recording linkage: load restores the evidence fields, and deleting a scan
/// applies the VISIBLE retention policy — the linked full-colour recording is
/// deleted with it, never silently orphaned.
void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('structura-store-test');
    ScanStore.setOverrideRoot(root);
  });

  tearDown(() async {
    ScanStore.setOverrideRoot(null);
    if (await root.exists()) await root.delete(recursive: true);
  });

  Scan scanWithRecording() {
    final scan = Scan(
      id: 'rec-test',
      createdAt: DateTime.fromMillisecondsSinceEpoch(0),
      quality: CaptureQuality.depthFromMotion,
      mesh: MeshData(
        positions: Float32List.fromList([0, 0, 0, 1, 0, 0, 0, 1, 0]),
        indices: Uint32List.fromList([0, 1, 2]),
      ),
    )
      ..diagnosticsJson = '{"voxels":123}'
      ..processMetricsJson = '{"weldMerged":0}'
      ..recordingPath = '${root.path}/recordings/42/frames.str1';
    return scan;
  }

  Future<void> makeRecording() async {
    final recDir = Directory('${root.path}/recordings/42')
      ..createSync(recursive: true);
    File('${recDir.path}/frames.str1').writeAsBytesSync([1, 2, 3]);
    File('${recDir.path}/frames.str1.meta.json')
        .writeAsStringSync('{"complete":true}');
  }

  test('load restores diagnostics, recording path, and process metrics',
      () async {
    await ScanStore.save(scanWithRecording());
    final loaded = await ScanStore.load('rec-test');

    expect(loaded.recordingPath, '${root.path}/recordings/42/frames.str1');
    expect(loaded.diagnosticsJson, '{"voxels":123}');
    expect(loaded.processMetricsJson, '{"weldMerged":0}');
  });

  test('deleting a scan deletes its linked recording (visible policy)',
      () async {
    await makeRecording();
    await ScanStore.save(scanWithRecording());
    final recFile = File('${root.path}/recordings/42/frames.str1');
    expect(recFile.existsSync(), true);

    await ScanStore.delete('rec-test');

    expect(
      recFile.existsSync(),
      false,
      reason: 'the full-colour recording must not be silently orphaned',
    );
    expect(
      Directory('${root.path}/recordings/42').existsSync(),
      false,
      reason: 'the recording directory is cleaned with it',
    );
    expect(Directory('${root.path}/rec-test').existsSync(), false);
  });

  test('deleting a scan without a linked recording is unaffected', () async {
    final scan = scanWithRecording()..recordingPath = null;
    await ScanStore.save(scan);
    await ScanStore.delete('rec-test');
    expect(Directory('${root.path}/rec-test').existsSync(), false);
  });

  test('attachRecording links a saved scan; deleting it removes the recording',
      () async {
    await makeRecording();
    // The checkpoint flow's shape: the scan was saved WITHOUT a recording
    // path (the checkpoint result never carries one) and the closed
    // recording's path only arrives with the finalizing finish.
    final scan = scanWithRecording()
      ..recordingPath = null
      ..diagnosticsJson =
          '{"recording":{"framesWritten":10,"bytesWritten":100}}';
    await ScanStore.save(scan);
    final scanDir = Directory('${root.path}/rec-test');
    expect(await ScanStore.linkedRecordingPath(scanDir), isNull);

    const finalDiagnostics =
        '{"recording":{"framesWritten":20,"bytesWritten":204,'
        '"appendFailures":0,"closeFailures":0,"complete":true}}';
    await ScanStore.attachRecording(
      'rec-test',
      '${root.path}/recordings/42/frames.str1',
      diagnosticsJson: finalDiagnostics,
    );

    // The exact linkage a save with a recording writes: recording.json,
    // recordingPath in scan.json, load() restores it.
    expect(
      await ScanStore.linkedRecordingPath(scanDir),
      '${root.path}/recordings/42/frames.str1',
    );
    final loaded = await ScanStore.load('rec-test');
    expect(loaded.recordingPath, '${root.path}/recordings/42/frames.str1');
    expect(
      loaded.diagnosticsJson,
      finalDiagnostics,
      reason: 'the closing finish replaces the open-checkpoint counters',
    );
    expect(
      File('${root.path}/rec-test/scan.json').readAsStringSync(),
      contains('"recordingPath"'),
    );

    // The visible retention policy applies to an attached recording too.
    await ScanStore.delete('rec-test');
    expect(
      Directory('${root.path}/recordings/42').existsSync(),
      false,
      reason: 'deleting the scan must delete its linked recording',
    );
    expect(scanDir.existsSync(), false);
  });

  test('attachRecording is a calm no-op for an unknown scan id', () async {
    await makeRecording();
    await ScanStore.attachRecording(
      'no-such-scan',
      '${root.path}/recordings/42/frames.str1',
    );
    expect(Directory('${root.path}/no-such-scan').existsSync(), false);
  });

  test('attachRecording with a missing recording file changes nothing',
      () async {
    final scan = scanWithRecording()..recordingPath = null;
    await ScanStore.save(scan);
    final scanJsonBefore =
        File('${root.path}/rec-test/scan.json').readAsStringSync();

    await ScanStore.attachRecording(
      'rec-test',
      '${root.path}/recordings/does-not-exist/frames.str1',
    );

    expect(
      File('${root.path}/rec-test/scan.json').readAsStringSync(),
      scanJsonBefore,
      reason: 'a missing recording must not damage the saved metadata',
    );
    expect(File('${root.path}/rec-test/recording.json').existsSync(), false);
  });

  test('deleteOrphanRecording removes a session recording no scan links',
      () async {
    final recDir = Directory('${root.path}/recordings/42')
      ..createSync(recursive: true);
    File('${recDir.path}/frames.str1').writeAsBytesSync([1, 2, 3]);

    await ScanStore.deleteOrphanRecording(
      '${recDir.path}/frames.str1',
    );

    expect(
      recDir.existsSync(),
      false,
      reason: 'a cancelled session must not leave the recording orphaned',
    );
  });

  test('deleteOrphanRecording keeps a recording a saved scan links to',
      () async {
    final recDir = Directory('${root.path}/recordings/42')
      ..createSync(recursive: true);
    File('${recDir.path}/frames.str1').writeAsBytesSync([1, 2, 3]);
    await ScanStore.save(scanWithRecording()); // links recordings/42

    await ScanStore.deleteOrphanRecording(
      '${recDir.path}/frames.str1',
    );

    expect(
      recDir.existsSync(),
      true,
      reason: 'a saved scan still needs its linked recording',
    );
  });

  test('deleteOrphanRecording is a no-op for null or missing paths', () async {
    await ScanStore.deleteOrphanRecording(null);
    await ScanStore.deleteOrphanRecording(
      '${root.path}/recordings/does-not-exist/frames.str1',
    );
  });
}
