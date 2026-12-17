import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/model/capture_report.dart';
import 'package:structura/model/scan.dart';
import 'package:structura/review/review_bundle.dart';

/// The review bundle is what a user hands to an engineer or an AI agent to
/// review and improve the scanning algorithms — so it must be complete,
/// self-describing, digest-verified, and hard-guaranteed to contain NO camera
/// frames / STR1 recordings, and GPS coordinates only on explicit opt-in.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final fixed = DateTime.utc(2026, 12, 2, 10, 30);

  Scan fullScan({String name = 'Kitchen survey'}) {
    final mesh = MeshData(
      positions: Float32List.fromList([
        0, 0, 0, //
        1, 0, 0,
        1, 1, 0,
        0, 1, 0,
      ]),
      indices: Uint32List.fromList([0, 1, 2, 0, 2, 3]),
      normals: Float32List.fromList([
        0, 0, 1, //
        0, 0, 1,
        0, 0, 1,
        0, 0, 1,
      ]),
    );
    return Scan(
      id: 'scan12',
      name: name,
      createdAt: DateTime.utc(2026, 12, 1, 9, 0),
      quality: CaptureQuality.depthFromMotion,
      mesh: mesh,
      gravityAligned: true,
      geo: ScanGeo(
        latitude: 48.137,
        longitude: 11.575,
        altitude: 519.0,
        horizontalAccuracy: 4.0,
        headingDegrees: 270.0,
        worldYawOffsetDegrees: 270.0,
        capturedAt: DateTime.utc(2026, 12, 1, 9, 0),
      ),
      planes: const [
        ScanPlaneInfo(
          type: 'VERTICAL',
          cx: 0.5,
          cy: 0.5,
          cz: 0,
          nx: 0,
          ny: 0,
          nz: 1,
          extentX: 1,
          extentZ: 1,
          polygonVertices: 0,
        ),
      ],
      loop: const ScanLoopInfo(
        closed: true,
        driftMeters: 0.03,
        pathMeters: 12.5,
      ),
      calibration: ScanCalibration(
        referenceMeters: 2.0,
        measuredMeters: 1.98,
        factor: 2.0 / 1.98,
        createdAt: DateTime.utc(2026, 12, 1, 9, 5),
      ),
      diagnosticsJson: json.encode({
        'cameraConfig': {'cameraId': '0', 'cpuWidth': 640, 'cpuHeight': 480},
        'sessionStats': {
          'durationMs': 65000,
          'trackingMs': 60000,
          'trackingLostTransitions': 1,
          'depthMs': 30000,
        },
        'counters': {
          'acquired': 900,
          'integrated': 850,
          'droppedQueueFull': 2,
        },
        'depthStats': {'meanDepthMeters': 2.1},
      }),
      recordingPath: '/data/recordings/abc123/frames.str1',
      processMetricsJson: json.encode({
        'weld': {'before': 10, 'after': 8},
      }),
    );
  }

  Archive unzip(Uint8List zipBytes) => ZipDecoder().decodeBytes(zipBytes);

  ArchiveFile? entryOf(Archive archive, String path) => archive.findFile(path);

  String textOf(Archive archive, String path) =>
      utf8.decode(entryOf(archive, path)!.content as List<int>);

  Map<String, dynamic> manifestOf(Archive archive) =>
      json.decode(textOf(archive, 'manifest.json')) as Map<String, dynamic>;

  test('the saved point cloud states its origin in scan.json and report.json',
      () async {
    final bytes = await buildReviewBundle(
      ReviewBundleRequest(
        scan: fullScan()
          ..pointCloudOrigin = PointCloudOrigin.processedMesh,
      ),
      clock: () => fixed,
    );
    final archive = unzip(bytes);

    // scan.json (the bundle's copy of the store metadata) carries the same
    // key/value ScanStore.save writes.
    final scanMeta =
        json.decode(textOf(archive, 'scan.json')) as Map<String, dynamic>;
    expect(scanMeta['pointCloudOrigin'], 'processed-mesh');

    // report.json carries the wire name for tolerant readers; the manifest
    // format version is untouched.
    final report =
        json.decode(textOf(archive, 'report.json')) as Map<String, dynamic>;
    expect(report['pointCloudOrigin'], 'processed-mesh');
    expect(manifestOf(archive)['formatVersion'], 1);
  });

  test('a scan with no origin statement omits it (old scans)', () async {
    final bytes = await buildReviewBundle(
      ReviewBundleRequest(scan: fullScan()),
      clock: () => fixed,
    );
    final archive = unzip(bytes);
    final scanMeta =
        json.decode(textOf(archive, 'scan.json')) as Map<String, dynamic>;
    expect(scanMeta.containsKey('pointCloudOrigin'), isFalse);
    final report =
        json.decode(textOf(archive, 'report.json')) as Map<String, dynamic>;
    expect(report['pointCloudOrigin'], isNull);
  });

  test('a full scan yields every expected entry, digests verified', () async {
    final bytes = await buildReviewBundle(
      ReviewBundleRequest(
        scan: fullScan(),
        notes: 'West wall looks hollow near the door.',
        appInfo: const {'appVersion': '0.4.0', 'platform': 'Android 17'},
      ),
      clock: () => fixed,
    );
    final archive = unzip(bytes);

    const expected = [
      'README.txt',
      'manifest.json',
      'scan.json',
      'report.json',
      'diagnostics.json',
      'mesh.ply',
      'measurements.json',
      'notes.txt',
    ];
    for (final path in expected) {
      expect(entryOf(archive, path), isNotNull, reason: 'missing $path');
    }

    // location.json is ABSENT by default even though the scan is geotagged.
    expect(entryOf(archive, 'location.json'), isNull);

    final manifest = manifestOf(archive);
    expect(manifest['formatVersion'], 1);
    expect(manifest['createdAt'], fixed.toIso8601String());
    expect(
      (manifest['app'] as Map)['appVersion'],
      '0.4.0',
    );
    final scanMeta = manifest['scan'] as Map;
    expect(scanMeta['id'], 'scan12');
    expect(scanMeta['quality'], 'depthFromMotion');
    expect(manifest['locationIncluded'], false);
    expect(manifest['notesIncluded'], true);

    // The calibration is surfaced as a reference measurement.
    final refs = manifest['referenceMeasurements'] as List;
    expect(refs, hasLength(1));
    expect((refs.first as Map)['referenceMeters'], 2.0);
    expect((refs.first as Map)['measuredMeters'], 1.98);
    expect(
      ((refs.first as Map)['errorMeters'] as num).toDouble(),
      closeTo(-0.02, 1e-9),
    );

    // Manifest digests match the actual entries, independently computed with
    // package:crypto — this also cross-validates the pure SHA-256 in lib/.
    final listed = manifest['files'] as List;
    expect(
      listed,
      hasLength(archive.files.length - 1),
      reason: 'manifest lists every file except itself',
    );
    for (final raw in listed) {
      final e = raw as Map;
      final path = e['path'] as String;
      final content = entryOf(archive, path)!.content as List<int>;
      expect(e['bytes'], content.length, reason: 'byte count for $path');
      expect(
        e['sha256'],
        crypto.sha256.convert(content).toString(),
        reason: 'digest for $path',
      );
    }
  });

  test('no entry contains str1/recording artifacts or the recording path',
      () async {
    final archive = unzip(
      await buildReviewBundle(
        ReviewBundleRequest(scan: fullScan(), notes: 'n'),
        clock: () => fixed,
      ),
    );
    for (final f in archive.files) {
      final name = f.name.toLowerCase();
      expect(name.contains('str1'), false, reason: 'entry name ${f.name}');
      expect(
        name.contains('recording'),
        false,
        reason: 'entry name ${f.name}',
      );
      final content =
          utf8.decode(f.content as List<int>, allowMalformed: true);
      expect(
        content.contains('frames.str1'),
        false,
        reason: '${f.name} leaks the STR1 recording path',
      );
      expect(
        content.contains('/data/recordings'),
        false,
        reason: '${f.name} leaks the recording directory',
      );
    }
    // The omission is still declared honestly in the manifest.
    final omitted = (manifestOf(archive)['omitted'] as List).cast<String>();
    expect(omitted.join(' '), contains('STR1 frame recording'));
  });

  test('the README explains the bundle, privacy, and mentions no camera frames',
      () async {
    final archive = unzip(
      await buildReviewBundle(
        ReviewBundleRequest(scan: fullScan()),
        clock: () => fixed,
      ),
    );
    final readme = textOf(archive, 'README.txt').toLowerCase();
    expect(readme, contains('no camera frames'));
    expect(readme, contains('str1'));
    expect(readme, contains('nothing is uploaded'));
    // Units + axis conventions, quoted from the model docs.
    expect(readme, contains('metres'));
    expect(readme, contains('right-handed, y-up'));
    expect(readme, contains('gravity-aligned'));
    expect(readme, contains('east-north-up'));
  });

  test('includeLocation adds location.json (and geo in scan.json)', () async {
    final archive = unzip(
      await buildReviewBundle(
        ReviewBundleRequest(
          scan: fullScan(),
          includeLocation: true,
          appInfo: const {'appVersion': '0.4.0'},
        ),
        clock: () => fixed,
      ),
    );
    final loc =
        json.decode(textOf(archive, 'location.json')) as Map<String, dynamic>;
    expect(loc['latitude'], 48.137);
    expect(loc['longitude'], 11.575);
    expect(loc['horizontalAccuracy'], 4.0);

    final manifest = manifestOf(archive);
    expect(manifest['locationIncluded'], true);
    // The geotag accuracy figure travels behind the same opt-in.
    expect(
      (manifest['files'] as List).map((e) => (e as Map)['path']),
      contains('location.json'),
    );
    final scanJson = json.decode(textOf(archive, 'scan.json')) as Map;
    expect((scanJson['geo'] as Map)['latitude'], 48.137);
    final report = json.decode(textOf(archive, 'report.json')) as Map;
    expect(report['geoAccuracyMeters'], 4.0);
  });

  test('a bare scan never throws; missing pieces land in omitted', () async {
    final bare = Scan(
      id: 'sim-bare',
      name: 'Bare',
      createdAt: DateTime.utc(2026, 12, 1, 8, 0),
      quality: CaptureQuality.unknown,
      mesh: MeshData(
        positions: Float32List(0),
        indices: Uint32List(0),
      ),
    );
    final archive = unzip(
      await buildReviewBundle(
        ReviewBundleRequest(scan: bare),
        clock: () => fixed,
      ),
    );
    expect(entryOf(archive, 'README.txt'), isNotNull);
    expect(entryOf(archive, 'scan.json'), isNotNull);
    expect(entryOf(archive, 'report.json'), isNotNull);

    expect(entryOf(archive, 'diagnostics.json'), isNull);
    expect(entryOf(archive, 'mesh.ply'), isNull);
    expect(entryOf(archive, 'notes.txt'), isNull);
    expect(entryOf(archive, 'location.json'), isNull);

    final manifest = manifestOf(archive);
    final omitted = (manifest['omitted'] as List).cast<String>();
    expect(omitted.where((s) => s.startsWith('diagnostics.json')), hasLength(1));
    expect(omitted.where((s) => s.startsWith('mesh.ply')), hasLength(1));
    expect(omitted.where((s) => s.startsWith('notes.txt')), hasLength(1));
    expect(omitted.where((s) => s.startsWith('location.json')), hasLength(1));
    expect(manifest['locationIncluded'], false);
    expect(manifest['notesIncluded'], false);

    // measurements.json is always present: empty list + how-to hint.
    final meas =
        json.decode(textOf(archive, 'measurements.json')) as Map<String, dynamic>;
    expect(meas['measurements'], isEmpty);
    expect(meas['hint'] as String, contains('measure tool'));
    expect(manifest['referenceMeasurements'], isEmpty);
  });

  test('corrupt diagnostics never breaks the bundle', () async {
    final scan = fullScan()..diagnosticsJson = '{"counters": {broken';
    final archive = unzip(
      await buildReviewBundle(
        ReviewBundleRequest(scan: scan),
        clock: () => fixed,
      ),
    );
    final manifest = manifestOf(archive);
    final omitted = (manifest['omitted'] as List).cast<String>();
    expect(omitted.join(' '), contains('corrupt'));
    expect(entryOf(archive, 'diagnostics.json'), isNull);
    // The report still renders from the geometry alone — with the honest
    // fallback line (nothing was measured), never a blanket all-clear.
    final report = json.decode(textOf(archive, 'report.json')) as Map;
    expect(
      report['recommendations'],
      contains(CaptureReport.noSessionStatsMessage),
    );
    expect(
      report['recommendations'],
      isNot(contains(CaptureReport.allClearMessage)),
    );
  });

  test('diagnostics.json carries the pipeline counters verbatim', () async {
    final archive = unzip(
      await buildReviewBundle(
        ReviewBundleRequest(scan: fullScan()),
        clock: () => fixed,
      ),
    );
    final diag =
        json.decode(textOf(archive, 'diagnostics.json')) as Map<String, dynamic>;
    expect((diag['counters'] as Map)['acquired'], 900);
    expect((diag['sessionStats'] as Map)['durationMs'], 65000);

    // scan.json keeps the store shape, including loop + processMetrics.
    final scanJson = json.decode(textOf(archive, 'scan.json')) as Map;
    expect(scanJson['gravityAligned'], true);
    expect((scanJson['loop'] as Map)['closed'], true);
    expect(scanJson['processMetrics'], isNotNull);
    expect(
      scanJson['recordingPath'],
      isNull,
      reason: 'the store shape minus the STR1 pointer',
    );
  });

  test('mesh.ply is a binary little-endian PLY of the mesh', () async {
    final archive = unzip(
      await buildReviewBundle(
        ReviewBundleRequest(scan: fullScan()),
        clock: () => fixed,
      ),
    );
    final ply = utf8.decode(
      (entryOf(archive, 'mesh.ply')!.content as List<int>).take(200).toList(),
    );
    expect(ply, startsWith('ply'));
    expect(ply, contains('binary_little_endian'));
    expect(ply, contains('element vertex 4'));
    expect(ply, contains('element face 2'));
  });

  test('pure SHA-256 matches package:crypto and the standard vectors', () {
    expect(
      reviewBundleSha256Hex(const <int>[]),
      'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
    );
    final abc = utf8.encode('abc');
    expect(
      reviewBundleSha256Hex(abc),
      'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
    );
    // Awkward sizes around the 64-byte block boundaries (padding paths).
    for (final n in [1, 3, 31, 32, 55, 56, 57, 63, 64, 65, 119, 120, 1000]) {
      final data = List<int>.generate(n, (i) => (i * 131 + 7) % 256);
      expect(
        reviewBundleSha256Hex(data),
        crypto.sha256.convert(data).toString(),
        reason: 'length $n',
      );
    }
  });

  test('file name is sanitised (no spaces, no slashes)', () {
    final name = reviewBundleFileName(
      fullScan(name: 'My Scan / 2024: final v2?'),
    );
    expect(name, isNot(contains(' ')));
    expect(name, isNot(contains('/')));
    expect(
      name,
      matches(RegExp(r'^structura-review-My_Scan_2024_final_v2-\d{8}-\d{4}\.zip$')),
    );
    // A hostile name falls back to the scan id.
    final fallback = reviewBundleFileName(fullScan(name: '///'));
    expect(fallback, startsWith('structura-review-scan12-'));
    expect(fallback, endsWith('.zip'));
  });

  test('export returns the native folder result', () async {
    MethodCall? call;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ReviewBundleExporter.channel, (m) async {
      call = m;
      return {'folderName': 'Download', 'fileName': 'x.zip'};
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(ReviewBundleExporter.channel, null);
    });
    final r = await ReviewBundleExporter.export(
      bytes: Uint8List.fromList([1, 2, 3]),
      suggestedName: 'x.zip',
    );
    expect(r, {'folderName': 'Download', 'fileName': 'x.zip'});
    expect(call!.method, 'exportReviewBundle');
    expect((call!.arguments as Map)['suggestedName'], 'x.zip');
  });

  test('export returns null when the user cancels the picker', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ReviewBundleExporter.channel, (m) async {
      return null;
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(ReviewBundleExporter.channel, null);
    });
    final r = await ReviewBundleExporter.export(
      bytes: Uint8List.fromList([1]),
      suggestedName: 'x.zip',
    );
    expect(r, isNull);
  });

  test('export throws UnsupportedError without a native implementation',
      () async {
    // No mock handler set: the test env behaves like iOS (no implementation).
    await expectLater(
      ReviewBundleExporter.export(
        bytes: Uint8List.fromList([1]),
        suggestedName: 'x.zip',
      ),
      throwsA(isA<UnsupportedError>()),
    );
  });

  test('appInfo returns the native map, empty when unsupported', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ReviewBundleExporter.channel, (m) async {
      expect(m.method, 'appInfo');
      return {'appVersion': 21, 'device': 'Pixel 7a'};
    });
    final r = await ReviewBundleExporter.appInfo();
    expect(r, {'appVersion': '21', 'device': 'Pixel 7a'});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ReviewBundleExporter.channel, null);
    expect(await ReviewBundleExporter.appInfo(), isEmpty);
  });

  test('a fused-voxels bundle carries points.ply with the cloud, arrays in',
      () async {
    final fused = fullScan()
      ..pointCloudOrigin = PointCloudOrigin.fusedVoxels
      ..pointCloud = PointCloud(
        positions: Float32List.fromList([0, 0, 0, 1, 0, 0, 2, 0, 0]),
        colors: Uint8List.fromList([
          10, 20, 30, 255, //
          40, 50, 60, 255,
          70, 80, 90, 255,
        ]),
        confidence: Float32List.fromList([0.5, 0.75, 1.0]),
        sampleCount: Uint32List.fromList([12, 3, 7]),
        pointClass: Uint8List.fromList([2, 32, 0]),
      );
    final archive = unzip(
      await buildReviewBundle(
        ReviewBundleRequest(scan: fused),
        clock: () => fixed,
      ),
    );

    // The points travel beside mesh.ply, written by the same PLY cloud
    // encoder the point export uses: header names the vertex count and the
    // conditional properties (colour, confidence, sample_count, class), the
    // body carries every point and array.
    final plyBytes =
        entryOf(archive, 'points.ply')!.content as List<int>;
    final ply = utf8.decode(plyBytes, allowMalformed: true);
    expect(ply, contains('element vertex 3'));
    expect(ply, contains('property float x'));
    expect(ply, contains('property uchar red'));
    expect(ply, contains('property float confidence'));
    expect(ply, contains('property uint sample_count'));
    expect(ply, contains('property uchar classification'));
    expect(entryOf(archive, 'points.ply')!.size, greaterThan(3 * 12));

    // Listed where mesh.ply is listed: the README file list and the manifest
    // (path, bytes, digest).
    final readme = textOf(archive, 'README.txt');
    expect(readme, contains('points.ply'));
    final manifest = manifestOf(archive);
    final entry = (manifest['files'] as List)
        .whereType<Map<String, dynamic>>()
        .firstWhere((f) => f['path'] == 'points.ply');
    expect(entry['bytes'], greaterThan(0));
    expect((entry['sha256'] as String), hasLength(64));
    expect(
      (manifest['omitted'] as List).join(' '),
      isNot(contains('points.ply')),
    );
    // And mesh.ply is still there beside it.
    expect(entryOf(archive, 'mesh.ply'), isNotNull);
  });

  test('a fused-voxels cloud WITHOUT the optional arrays: points.ply carries '
      'positions only (no confidence, no sample_count, no classification)',
      () async {
    final fused = fullScan()
      ..pointCloudOrigin = PointCloudOrigin.fusedVoxels
      ..pointCloud = PointCloud(
        positions: Float32List.fromList([0, 0, 0, 1, 0, 0]),
      );
    final archive = unzip(
      await buildReviewBundle(
        ReviewBundleRequest(scan: fused),
        clock: () => fixed,
      ),
    );
    final plyBytes =
        entryOf(archive, 'points.ply')!.content as List<int>;
    final ply = utf8.decode(plyBytes, allowMalformed: true);
    expect(ply, contains('element vertex 2'));
    expect(ply, contains('property float x'));
    expect(ply, isNot(contains('property float confidence')));
    expect(ply, isNot(contains('sample_count')));
    expect(ply, isNot(contains('classification')));
  });

  test('a scan of today\'s origins yields a bundle WITHOUT points.ply',
      () async {
    for (final origin in [
      PointCloudOrigin.lastFrameDepth,
      PointCloudOrigin.fusedDepth,
      PointCloudOrigin.processedMesh,
      null,
    ]) {
      final scan = fullScan()
        ..pointCloudOrigin = origin
        ..pointCloud = PointCloud(
          positions: Float32List.fromList([0, 0, 0, 1, 0, 0]),
        );
      final archive = unzip(
        await buildReviewBundle(
          ReviewBundleRequest(scan: scan),
          clock: () => fixed,
        ),
      );
      expect(
        entryOf(archive, 'points.ply'),
        isNull,
        reason: 'origin ${origin?.wireName ?? 'none'} must not add points.ply',
      );
      // The bundle is exactly what it is today: no trace of the new file in
      // the README or the manifest.
      expect(textOf(archive, 'README.txt'), isNot(contains('points.ply')));
      expect(
        (manifestOf(archive)['files'] as List)
            .whereType<Map<String, dynamic>>()
            .map((f) => f['path']),
        isNot(contains('points.ply')),
      );
    }
  });
}
