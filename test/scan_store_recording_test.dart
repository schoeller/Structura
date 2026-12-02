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
