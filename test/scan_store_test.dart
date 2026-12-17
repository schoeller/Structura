import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:structura/capture/capture_channel.dart';
import 'package:structura/model/scan.dart';
import 'package:structura/storage/scan_store.dart';
import 'package:structura/vectorize/persistence.dart' show primitivesFileName;
import 'package:structura/vectorize/plane_objects.dart';
import 'package:vector_math/vector_math_64.dart';

/// ScanStore round-trip: save → list → load preserves geometry, colours,
/// metadata, and the geotag; rename/delete behave. Runs against a temp
/// directory via the store's root override (no platform channels).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('structura-store-test');
    ScanStore.setOverrideRoot(tmp);
  });

  tearDown(() async {
    ScanStore.setOverrideRoot(null);
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  Scan makeScan({ScanPreset? preset, String id = 'test-1'}) {
    final mesh = MeshData(
      positions: Float32List.fromList([0, 0, 0, 1, 0, 0, 0, 1, 0]),
      indices: Uint32List.fromList([0, 1, 2]),
    );
    final cloud = PointCloud(
      positions: Float32List.fromList([0.5, 0.5, 0.5, 1.5, 0.5, 0.5]),
      colors: Uint8List.fromList([255, 0, 0, 255, 0, 255, 0, 255]),
    );
    return Scan(
      id: id,
      createdAt: DateTime(2026, 1, 1, 12, 30),
      quality: CaptureQuality.depthFromMotion,
      mesh: mesh,
      pointCloud: cloud,
      name: 'Test scan',
      gravityAligned: true,
      preset: preset,
      geo: ScanGeo(
        latitude: 48.2082,
        longitude: 16.3738,
        altitude: 171.3,
        horizontalAccuracy: 4.2,
        verticalAccuracy: 6.1,
        headingDegrees: 273.5,
        worldYawOffsetDegrees: 273.5,
        capturedAt: DateTime(2026, 1, 1, 12, 30, 5),
      ),
    );
  }

  test('save → list → load round-trips geometry, colours, metadata, geo',
      () async {
    await ScanStore.save(makeScan());

    final list = await ScanStore.list();
    expect(list, hasLength(1));
    expect(list.first.id, 'test-1');
    expect(list.first.name, 'Test scan');
    expect(list.first.pointCount, 2);
    expect(list.first.triangleCount, 1);
    expect(list.first.hasGeo, isTrue);

    final loaded = await ScanStore.load('test-1');
    expect(loaded.name, 'Test scan');
    expect(loaded.quality, CaptureQuality.depthFromMotion);
    expect(loaded.gravityAligned, isTrue);
    // exact float round-trip through the same little-endian layout
    expect(loaded.mesh.positions, makeScan().mesh.positions);
    expect(loaded.mesh.indices, makeScan().mesh.indices);
    expect(loaded.pointCloud!.positions, makeScan().pointCloud!.positions);
    expect(loaded.pointCloud!.colors, makeScan().pointCloud!.colors);
    // geotag survives
    expect(loaded.geo!.latitude, closeTo(48.2082, 1e-9));
    expect(loaded.geo!.longitude, closeTo(16.3738, 1e-9));
    expect(loaded.geo!.worldYawOffsetDegrees, closeTo(273.5, 1e-9));
    expect(loaded.geo!.capturedAt, DateTime(2026, 1, 1, 12, 30, 5));
  });

  test('an unreadable diagnostics text does not fail the save', () async {
    // The exact shape the iPhone wrote in v0.15.4: the object closed before
    // its "recording" member, which the Dart decoder rejects.
    const broken =
        '{"settings":{"mode":"room"},"counters":{"acquired":12,"integrated":10},'
        '"sessionStats":{"durationMs":2000,"trackingMs":2000,'
        '"trackingLostTransitions":0,"depthMs":2000,"freshDepthFrames":10}},'
        '"recording":{"framesWritten":20,"bytesWritten":4000,'
        '"appendFailures":0,"closeFailures":0,"complete":true}}';
    expect(() => json.decode(broken), throwsFormatException);

    final scan = makeScan()..diagnosticsJson = broken;
    final dir = await ScanStore.save(scan);
    final meta = json.decode(
      await File(p.join(dir, 'scan.json')).readAsString(),
    ) as Map<String, dynamic>;
    expect(meta.containsKey('diagnostics'), isFalse);
    // the scan itself is complete and reloads
    final loaded = await ScanStore.load('test-1');
    expect(loaded.mesh.positions, scan.mesh.positions);
    expect(loaded.diagnosticsJson, isNull);

    // valid text is still stored as a parsed value; a second unreadable
    // field is skipped in the same save
    final good = makeScan(id: 'test-2')
      ..diagnosticsJson = '{"settings":{"mode":"room"},"recording":null}'
      ..processMetricsJson = 'not json at all';
    final dir2 = await ScanStore.save(good);
    final meta2 = json.decode(
      await File(p.join(dir2, 'scan.json')).readAsString(),
    ) as Map<String, dynamic>;
    expect((meta2['diagnostics'] as Map)['settings'], {'mode': 'room'});
    expect(meta2.containsKey('processMetrics'), isFalse);
    expect((await ScanStore.load('test-2')).diagnosticsJson, isNotNull);
  });

  test('capture preset round-trips: present, missing, and unknown', () async {
    // Present: the exact value survives save → load.
    await ScanStore.save(makeScan(preset: ScanPreset.object));
    expect((await ScanStore.load('test-1')).preset, ScanPreset.object);

    // Missing (simulated/old-style scan without a preset): null, not a guess.
    await ScanStore.save(makeScan());
    expect((await ScanStore.load('test-1')).preset, isNull);

    // Unknown value (a newer build's mode this build doesn't know): null,
    // never a throw.
    final metaFile = File('${(await ScanStore.root()).path}/test-1/scan.json');
    final j = json.decode(await metaFile.readAsString()) as Map<String, dynamic>;
    j['preset'] = 'palace';
    await metaFile.writeAsString(json.encode(j), flush: true);
    expect((await ScanStore.load('test-1')).preset, isNull);
  });

  test('old scans derive the preset from diagnostics settings.mode', () async {
    // The scan.json shape from BEFORE presets existed: no `preset` key, but
    // the native finish diagnostics have always carried settings.mode.
    final old = makeScan()
      ..diagnosticsJson = json.encode({
        'settings': {'mode': 'outdoor', 'voxelCap': 900000},
        'counters': {'acquired': 10},
      });
    await ScanStore.save(old);
    final loaded = await ScanStore.load('test-1');
    expect(loaded.preset, ScanPreset.outdoor);

    // An explicit preset always wins over the diagnostics' mode.
    final explicit = makeScan(preset: ScanPreset.room)
      ..diagnosticsJson = json.encode({
        'settings': {'mode': 'object'},
      });
    await ScanStore.save(explicit);
    expect((await ScanStore.load('test-1')).preset, ScanPreset.room);

    // Unknown mode names in diagnostics degrade to null, never throw.
    final odd = makeScan()
      ..diagnosticsJson = json.encode({
        'settings': {'mode': 'underwater'},
      });
    await ScanStore.save(odd);
    expect((await ScanStore.load('test-1')).preset, isNull);
  });

  test('point-cloud origin round-trips; old scans without the key load null',
      () async {
    // Present: the kebab-case wire name survives save → load.
    await ScanStore.save(
      makeScan()..pointCloudOrigin = PointCloudOrigin.processedMesh,
    );
    final metaFile = File('${(await ScanStore.root()).path}/test-1/scan.json');
    final j = json.decode(await metaFile.readAsString()) as Map<String, dynamic>;
    expect(j['pointCloudOrigin'], 'processed-mesh');
    expect(
      (await ScanStore.load('test-1')).pointCloudOrigin,
      PointCloudOrigin.processedMesh,
    );

    // The other values round-trip too.
    await ScanStore.save(
      makeScan(id: 'test-2')..pointCloudOrigin = PointCloudOrigin.lastFrameDepth,
    );
    expect(
      (await ScanStore.load('test-2')).pointCloudOrigin,
      PointCloudOrigin.lastFrameDepth,
    );
    await ScanStore.save(
      makeScan(id: 'test-3')..pointCloudOrigin = PointCloudOrigin.fusedDepth,
    );
    expect(
      (await ScanStore.load('test-3')).pointCloudOrigin,
      PointCloudOrigin.fusedDepth,
    );

    // Absent (every scan saved before the field existed): null — an unknown
    // origin must never be invented on load, and loading must never throw.
    await ScanStore.save(makeScan());
    final oldJ =
        json.decode(await metaFile.readAsString()) as Map<String, dynamic>;
    expect(oldJ.containsKey('pointCloudOrigin'), isFalse);
    expect((await ScanStore.load('test-1')).pointCloudOrigin, isNull);

    // A value a newer build wrote and this build doesn't know: null, and
    // saving the loaded scan neither throws nor invents a value.
    final futureJ =
        json.decode(await metaFile.readAsString()) as Map<String, dynamic>;
    futureJ['pointCloudOrigin'] = 'quantum-spline';
    await metaFile.writeAsString(json.encode(futureJ), flush: true);
    final loaded = await ScanStore.load('test-1');
    expect(loaded.pointCloudOrigin, isNull);
    await ScanStore.save(loaded);
    final resaved =
        json.decode(await metaFile.readAsString()) as Map<String, dynamic>;
    expect(resaved.containsKey('pointCloudOrigin'), isFalse);
  });

  test('loop-closure metadata round-trips through scan.json', () async {
    final scan = makeScan()
      ..loop = const ScanLoopInfo(
          closed: true, driftMeters: 0.13, pathMeters: 8.4);
    await ScanStore.save(scan);
    final loaded = await ScanStore.load('test-1');
    expect(loaded.loop, isNotNull);
    expect(loaded.loop!.closed, true);
    expect(loaded.loop!.driftMeters, closeTo(0.13, 1e-6));
    expect(loaded.loop!.pathMeters, closeTo(8.4, 1e-6));
    expect(loaded.loop!.summary, contains('13 cm'));

    // open scans (no closure) keep null and load as null
    await ScanStore.save(makeScan());
    final plain = await ScanStore.load('test-1');
    expect(plain.loop, isNull);
  });

  test('geojson sidecar is written for geotagged scans (lon, lat order)',
      () async {
    await ScanStore.save(makeScan());
    final file = File(
        '${(await ScanStore.root()).path}/test-1/scan.geojson');
    expect(file.existsSync(), isTrue);
    expect(file.readAsStringSync(), contains('16.3738'));
    expect(file.readAsStringSync(), contains('"Feature"'));
  });

  test('rename updates metadata and the geojson title', () async {
    await ScanStore.save(makeScan());
    await ScanStore.rename('test-1', 'Renamed');
    final list = await ScanStore.list();
    expect(list.first.name, 'Renamed');
    final loaded = await ScanStore.load('test-1');
    expect(loaded.name, 'Renamed');
    final geo = File(
        '${(await ScanStore.root()).path}/test-1/scan.geojson');
    expect(geo.readAsStringSync(), contains('Renamed'));
  });

  test('delete removes the scan directory', () async {
    await ScanStore.save(makeScan());
    await ScanStore.delete('test-1');
    expect(await ScanStore.list(), isEmpty);
  });

  test('list is newest-first and tolerates a corrupt scan.json', () async {
    await ScanStore.save(makeScan());
    final newer = makeScan()
        .copyWithSafe(id: 'test-2', createdAt: DateTime(2026, 6, 1));
    await ScanStore.save(newer);
    // corrupt the first scan's metadata
    File('${(await ScanStore.root()).path}/test-1/scan.json')
        .writeAsStringSync('{ not json');
    final list = await ScanStore.list();
    expect(list, hasLength(1));
    expect(list.first.id, 'test-2');
  });

  test('MeshCodec cloud encode/decode round-trips (colours flag set)', () {
    final cloud = makeScan().pointCloud!;
    final decoded = MeshCodec.decodeCloud(MeshCodec.encodeCloud(cloud));
    expect(decoded.positions, cloud.positions);
    expect(decoded.colors, cloud.colors);
  });

  test('a truncated mesh blob, a bad geo date and malformed plane entries '
      'load without throwing', () async {
    await ScanStore.save(makeScan());
    final dir = Directory('${(await ScanStore.root()).path}/test-1');

    // Corrupt the geometry: cut the STM1 blob off mid-payload.
    final meshFile = File('${dir.path}/mesh.stm1');
    final blob = await meshFile.readAsBytes();
    await meshFile.writeAsBytes(blob.sublist(0, blob.length ~/ 2), flush: true);

    // Corrupt the metadata: an unreadable geo date and two malformed plane
    // entries (one with wrong-typed values, one not even an object) beside
    // an intact scan.json envelope.
    final metaFile = File('${dir.path}/scan.json');
    final j = json.decode(await metaFile.readAsString()) as Map<String, dynamic>;
    (j['geo'] as Map<String, dynamic>)['capturedAt'] = 'not-a-date';
    j['planes'] = [
      {'type': 42, 'cx': 'high'},
      'garbage',
    ];
    await metaFile.writeAsString(json.encode(j), flush: true);

    final loaded = await ScanStore.load('test-1'); // must not throw
    expect(loaded.id, 'test-1');
    expect(loaded.name, 'Test scan');
    expect(
      loaded.mesh.vertexCount,
      0,
      reason: 'the truncated surface degrades to an empty mesh',
    );
    expect(
      loaded.pointCloud,
      isNotNull,
      reason: 'the intact cloud still loads',
    );
    expect(
      loaded.geo,
      isNotNull,
      reason: 'a bad capturedAt falls back to the epoch, geo survives',
    );
    expect(loaded.geo!.capturedAt, DateTime.fromMillisecondsSinceEpoch(0));
    expect(loaded.planes, isEmpty, reason: 'malformed plane entries dropped');
  });

  test('a stale primitives.json sidecar is deleted when the re-saved scan '
      'no longer carries objects', () async {
    final sidecar = File(
      '${(await ScanStore.root()).path}/test-1/$primitivesFileName',
    );

    // First save carries a fitted object → the sidecar is written.
    await ScanStore.save(makeScan()..primitives = [_fittedObject()]);
    expect(sidecar.existsSync(), isTrue);
    expect((await ScanStore.load('test-1')).primitives, hasLength(1));

    // The user deletes the objects and the scan is re-saved: the sidecar
    // must go too, or the next load resurrects the deleted objects.
    await ScanStore.save(makeScan());
    expect(
      sidecar.existsSync(),
      isFalse,
      reason: 'a stale sidecar would resurrect deleted objects',
    );
    expect((await ScanStore.load('test-1')).primitives, isNull);
  });

  test('a load during an in-flight re-save never sees a torn sidecar '
      '(the vectorize_phase1_test.dart:832 CI flake)', () async {
    // Save #1 carries a fitted object → the sidecar exists and is complete.
    await ScanStore.save(makeScan()..primitives = [_fittedObject()]);

    // Save #2 (the "tag" re-save) runs WITHOUT awaiting — exactly the
    // viewer's fire-and-forget save that the failing road-tag test polls
    // against with ScanStore.load while it is still in flight.
    final saving = ScanStore.save(makeScan()..primitives = [_fittedObject()]);

    // Hammer load() while the save is running: every observation must
    // carry the sidecar's objects — never null. A missing or truncated
    // sidecar behind a present scan.json was the torn read that crashed
    // the poll's `reloaded.primitives!` on CI (write order + atomic
    // rename guarantee: the previous sidecar survives untouched until the
    // new one is renamed into place, and scan.json — the completeness
    // marker — lands after every other file of the save).
    var reads = 0;
    while (reads < 200) {
      final reloaded = await ScanStore.load('test-1');
      expect(
        reloaded.primitives,
        isNotNull,
        reason: 'torn read on poll $reads during the in-flight save',
      );
      reads++;
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    await saving;
    expect((await ScanStore.load('test-1')).primitives, hasLength(1));
  });

  group('scan.json is written atomically', () {
    Future<File> metaFile() async =>
        File('${(await ScanStore.root()).path}/test-1/scan.json');

    /// Any temp leftover of scan.json under [writeAtomically]'s per-call
    /// unique name (`scan.json.<pid>.<serial>.tmp`) — files a finished save
    /// must never leave behind.
    List<String> tmpLeftovers(Directory root) => Directory(
          p.join(root.path, 'test-1'),
        )
            .listSync()
            .map((e) => e.path.split(Platform.pathSeparator).last)
            .where((n) => RegExp(r'^scan\.json\.\d+\.\d+\.tmp$').hasMatch(n))
            .toList();

    test('save lands the metadata via a temp file + rename: no .tmp is left '
        'behind and nothing else in the directory changed', () async {
      await ScanStore.save(makeScan());
      expect(tmpLeftovers(tmp), isEmpty);
      final names = Directory(p.join(tmp.path, 'test-1'))
          .listSync()
          .map((e) => e.path.split(Platform.pathSeparator).last)
          .toSet();
      // Only the files a save is documented to write — no temp leftovers.
      const written = {
        'mesh.stm1',
        'cloud.stc1',
        'thumb.png',
        'scan.json',
        'scan.geojson',
      };
      expect(names.difference(written), isEmpty);
      expect((await ScanStore.load('test-1')).name, 'Test scan');
    });

    test('rename also leaves no temp file behind', () async {
      await ScanStore.save(makeScan());
      await ScanStore.rename('test-1', 'Renamed');
      expect(tmpLeftovers(tmp), isEmpty);
      expect((await ScanStore.load('test-1')).name, 'Renamed');
    });

    test('when the temp file cannot be written, the direct write takes over '
        '(the metadata still lands, no partial temp file survives)', () async {
      await ScanStore.save(makeScan());
      await IOOverrides.runZoned(
        () => ScanStore.rename('test-1', 'Fallback name'),
        createFile: (path) => _FlakyFile(
          path,
          failWrites: (p) =>
              RegExp(r'scan\.json\.\d+\.\d+\.tmp$').hasMatch(p),
        ),
      );
      final j = json.decode(await (await metaFile()).readAsString());
      expect(j['name'], 'Fallback name');
      expect(tmpLeftovers(tmp), isEmpty);
    });

    test('a write that fails entirely leaves the previous scan.json intact '
        'and surfaces the I/O error to the caller', () async {
      await ScanStore.save(makeScan());
      final before = await (await metaFile()).readAsString();

      // Both the temp write and the fallback write fail — as on a full disk.
      await expectLater(
        IOOverrides.runZoned(
          () => ScanStore.save(makeScan()..name = 'Never written'),
          createFile: (path) => _FlakyFile(
            path,
            failWrites: (p) =>
                p.endsWith('scan.json') ||
                RegExp(r'scan\.json\.\d+\.\d+\.tmp$').hasMatch(p),
          ),
        ),
        throwsA(isA<FileSystemException>()),
      );

      final after = await (await metaFile()).readAsString();
      expect(after, before, reason: 'the previous metadata is untouched');
      expect(tmpLeftovers(tmp), isEmpty);
      final list = await ScanStore.list();
      expect(list.single.name, 'Test scan');
    });
  });

  group('overlapping saves of one scan (unique temp names)', () {
    /// A scan whose geometry differs from [makeScan]'s, so a torn or
    /// half-rotated state is detectable byte-for-byte.
    Scan makeBigScan({String id = 'race-1'}) {
      const n = 400;
      final mesh = MeshData(
        positions:
            Float32List.fromList(List.generate(n * 3, (i) => (i % 17) * 0.25)),
        indices:
            Uint32List.fromList(List.generate((n - 2) * 3, (i) => (i * 7) % n)),
      );
      return makeScan(id: id)
        ..mesh = mesh
        ..pointCloud = PointCloud(
          positions:
              Float32List.fromList(List.generate(n * 3, (i) => 1 + i * 0.5)),
          colors: Uint8List.fromList(List.generate(n * 4, (i) => i % 256)),
        );
    }

    bool sameBytes(List<int> a, List<int> b) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (a[i] != b[i]) return false;
      }
      return true;
    }

    bool sameMeshBytes(MeshData a, MeshData b) =>
        sameBytes(MeshCodec.encodeMesh(a), MeshCodec.encodeMesh(b));

    test('several unawaited saves while load() hammers: no throw, every '
        'field complete or absent, the disk ends on the last save', () async {
      const id = 'race-1';
      final first = makeScan(id: id);
      await ScanStore.save(first); // a complete state before the race
      final last = makeBigScan(id: id);
      final lastMeshBytes = MeshCodec.encodeMesh(last.mesh);

      // Three saves of the SAME final state, started without awaiting —
      // each holds a temp file + rename in flight at once.
      final saves = <Future<String>>[
        ScanStore.save(last),
        ScanStore.save(last),
        ScanStore.save(last),
      ];

      // 200 loads DURING the saves: none may throw, and every field comes
      // back complete — one of the two complete states (the pre-race one or
      // the final one) — or absent (empty/null). Never a half-written
      // mixture: for the atomically written scan.json that means the name
      // is always the real one (a torn scan.json would degrade to the
      // identity stub name 'Scan').
      var completeLoads = 0;
      for (var i = 0; i < 200; i++) {
        final loaded = await ScanStore.load(id);
        expect(loaded.name, 'Test scan',
            reason: 'scan.json is only ever renamed complete — load $i saw '
                'metadata that is neither the old nor the new state',);
        final m = loaded.mesh;
        if (m.positions.isEmpty) {
          expect(m.indices, isEmpty,
              reason: 'an absent mesh is empty everywhere — never partial',);
        } else {
          expect(
            sameMeshBytes(m, last.mesh) || sameMeshBytes(m, first.mesh),
            isTrue,
            reason: 'a present mesh must be ONE COMPLETE state — the '
                'pre-race one or the final one (load $i)',
          );
          completeLoads++;
        }
        final c = loaded.pointCloud;
        if (c != null && !c.isEmpty) {
          final cloudComplete = sameBytes(
                MeshCodec.encodeCloud(c),
                MeshCodec.encodeCloud(last.pointCloud!),
              ) ||
              sameBytes(
                MeshCodec.encodeCloud(c),
                MeshCodec.encodeCloud(first.pointCloud!),
              );
          expect(
            cloudComplete,
            isTrue,
            reason: 'a present cloud must be ONE COMPLETE state — the '
                'pre-race one or the final one (load $i)',
          );
        }
      }
      expect(completeLoads, greaterThan(0),
          reason: 'the pre-race complete state must be readable throughout',);

      // The racing saves all succeed, and afterwards the disk holds the
      // last save — byte-exact, with no temp leftover beside it.
      for (final f in saves) {
        await f;
      }
      final finalScan = await ScanStore.load(id);
      expect(
        sameBytes(MeshCodec.encodeMesh(finalScan.mesh), lastMeshBytes),
        isTrue,
        reason: 'after the saves the disk holds the last save',
      );
      expect(
        sameBytes(
          MeshCodec.encodeCloud(finalScan.pointCloud!),
          MeshCodec.encodeCloud(last.pointCloud!),
        ),
        isTrue,
      );
      expect(finalScan.name, 'Test scan');
      final leftovers = Directory(p.join(tmp.path, id))
          .listSync()
          .map((e) => e.path.split(Platform.pathSeparator).last)
          .where((n) => n.endsWith('.tmp'))
          .toList();
      expect(leftovers, isEmpty, reason: 'no temp file survives the saves');
    });
  });

  group('never-throw contract', () {
    test('renaming a scan whose scan.json is corrupt does not throw and '
        'leaves the file as it was', () async {
      await ScanStore.save(makeScan());
      final meta = File('${(await ScanStore.root()).path}/test-1/scan.json');
      const corrupt = '{ not json';
      await meta.writeAsString(corrupt, flush: true);

      await ScanStore.rename('test-1', 'Renamed'); // must not throw

      expect(
        await meta.readAsString(),
        corrupt,
        reason: 'a corrupt file is never rewritten into a half-true scan',
      );
      expect(
        Directory(p.join((await ScanStore.root()).path, 'test-1'))
            .listSync()
            .map((e) => e.path.split(Platform.pathSeparator).last)
            .where((n) => n.endsWith('.tmp')),
        isEmpty,
        reason: 'the atomic rename of a corrupt scan.json leaves no temp '
            'file behind either',
      );
    });

    test('renaming a scan.json that is valid JSON but not an object does not '
        'throw either', () async {
      await ScanStore.save(makeScan());
      final meta = File('${(await ScanStore.root()).path}/test-1/scan.json');
      await meta.writeAsString('[1, 2, 3]', flush: true);
      await ScanStore.rename('test-1', 'Renamed');
      expect(await meta.readAsString(), '[1, 2, 3]');
    });
    test('a corrupt scan.geojson does not undo the rename', () async {
      await ScanStore.save(makeScan());
      final geo = File('${(await ScanStore.root()).path}/test-1/scan.geojson');
      await geo.writeAsString('not json', flush: true);
      await ScanStore.rename('test-1', 'Renamed');
      expect((await ScanStore.load('test-1')).name, 'Renamed');
      expect(await geo.readAsString(), 'not json');
    });

    test('a blob header declaring 0xFFFFFFFF points fails typed, before any '
        'allocation (mesh and cloud)', () {
      // 16 bytes: a whole STM1 header and nothing else.
      final meshHeader = ByteData(16)
        ..setUint32(0, MeshCodec.meshMagic, Endian.little)
        ..setUint32(4, 0xFFFFFFFF, Endian.little) // vCount
        ..setUint32(8, 0xFFFFFFFF, Endian.little) // iCount
        ..setUint32(12, 0, Endian.little); // flags
      expect(
        () => MeshCodec.decodeMesh(meshHeader.buffer.asUint8List()),
        throwsA(
          isA<FormatException>()
              .having(
                (e) => e.message,
                'message',
                contains('truncated mesh blob'),
              )
              .having((e) => e.message, 'count', contains('4294967295')),
        ),
      );

      final cloudHeader = ByteData(12)
        ..setUint32(0, MeshCodec.cloudMagic, Endian.little)
        ..setUint32(4, 0xFFFFFFFF, Endian.little) // pCount
        ..setUint32(8, 3, Endian.little); // colours + confidence
      expect(
        () => MeshCodec.decodeCloud(cloudHeader.buffer.asUint8List()),
        throwsA(
          isA<FormatException>()
              .having(
                (e) => e.message,
                'message',
                contains('truncated cloud blob'),
              )
              .having((e) => e.message, 'count', contains('4294967295')),
        ),
      );
    });

    test('the flag bits widen the expected length: a blob that only fits the '
        'positions is still rejected when normals/colours are declared', () {
      // 1 vertex, 0 indices, flags = normals + colours → 16 + 12 + 12 + 4
      // bytes needed; the blob carries only the header + 12 positions bytes.
      final short = ByteData(28)
        ..setUint32(0, MeshCodec.meshMagic, Endian.little)
        ..setUint32(4, 1, Endian.little)
        ..setUint32(8, 0, Endian.little)
        ..setUint32(12, 3, Endian.little);
      expect(
        () => MeshCodec.decodeMesh(short.buffer.asUint8List()),
        throwsA(isA<FormatException>()),
      );
      // Same counts, no flags → exactly the blob's length: decodes.
      short.setUint32(12, 0, Endian.little);
      expect(MeshCodec.decodeMesh(short.buffer.asUint8List()).vertexCount, 1);
    });

    test('such a header on disk degrades to an empty mesh / null cloud on '
        'load, exactly like a truncated blob', () async {
      await ScanStore.save(makeScan());
      final dir = Directory('${(await ScanStore.root()).path}/test-1');
      final hostile = ByteData(16)
        ..setUint32(0, MeshCodec.meshMagic, Endian.little)
        ..setUint32(4, 0xFFFFFFFF, Endian.little)
        ..setUint32(8, 0, Endian.little)
        ..setUint32(12, 0, Endian.little);
      await File('${dir.path}/mesh.stm1')
          .writeAsBytes(hostile.buffer.asUint8List(), flush: true);
      await File('${dir.path}/cloud.stc1').writeAsBytes(
        hostile.buffer.asUint8List().sublist(0, 12),
        flush: true,
      );

      final loaded = await ScanStore.load('test-1'); // must not throw
      expect(loaded.mesh.vertexCount, 0);
      expect(loaded.pointCloud, isNull);
      expect(loaded.name, 'Test scan');
    });
  });
}

/// A [File] whose writes fail on demand (simulates a full disk / a path that
/// cannot be created), used through [IOOverrides]. Everything else is
/// forwarded to the real file; an unexpected member is a test bug and throws.
class _FlakyFile implements File {
  _FlakyFile(this.path, {required this.failWrites});

  @override
  final String path;
  final bool Function(String path) failWrites;

  /// The real file. `File(path)` is intercepted inside the overridden zone
  /// (and a nested `runZoned` would inherit the outer creators), so it is
  /// created under a bare [IOOverrides] whose defaults build the real ones.
  File get _real =>
      IOOverrides.runWithIOOverrides(() => File(path), _RealIoOverrides());

  void _guard(String op) {
    if (failWrites(path)) {
      throw FileSystemException('simulated write failure ($op)', path);
    }
  }

  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) async {
    _guard('writeAsString');
    return _real.writeAsString(
      contents,
      mode: mode,
      encoding: encoding,
      flush: flush,
    );
  }

  @override
  Future<File> writeAsBytes(
    List<int> bytes, {
    FileMode mode = FileMode.write,
    bool flush = false,
  }) async {
    _guard('writeAsBytes');
    return _real.writeAsBytes(bytes, mode: mode, flush: flush);
  }

  @override
  Future<bool> exists() => _real.exists();

  @override
  Future<File> rename(String newPath) async {
    _guard('rename');
    return _real.rename(newPath);
  }

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async {
    _guard('delete');
    return _real.delete(recursive: recursive);
  }

  @override
  Future<String> readAsString({Encoding encoding = utf8}) =>
      _real.readAsString(encoding: encoding);

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('_FlakyFile does not forward ${invocation.memberName}');
}

/// A minimal fitted object, shaped like the fitter's output (only the fields
/// the sidecar encoder/decoder actually touch are meaningful here).
PrimitiveObject _fittedObject() {
  final n = Vector3(0, 1, 0);
  return PrimitiveObject(
    id: 'test-1-p0',
    cls: VectorClass.ground,
    kind: PrimitiveKind.plane,
    normal: n,
    d: 1,
    frame: PrimitiveFrame.fromNormal(n, Vector3(0, 1, 0)),
    outline: [
      Vector3(-1, 1, -1),
      Vector3(1, 1, -1),
      Vector3(1, 1, 1),
    ],
    inlierCount: 10,
    inlierRatio: 0.9,
    extentCovered: 0.8,
    rmsMm: 2,
    confidence: 0.8,
    provisional: false,
    sourcePass: FitSource.finalPass,
    fittedMesh: FittedMesh.processed,
    bboxExtent: Vector3(2, 2, 0.01),
  );
}

extension on Scan {
  /// Test-only variant helper (Scan has no copyWith in the model).
  Scan copyWithSafe({required String id, required DateTime createdAt}) =>
      Scan(
        id: id,
        createdAt: createdAt,
        quality: quality,
        mesh: mesh,
        pointCloud: pointCloud,
        name: name,
        gravityAligned: gravityAligned,
        geo: geo,
      );
}

/// An [IOOverrides] with every default: `File(path)` under it is the real
/// file, whatever the surrounding zone intercepts.
class _RealIoOverrides extends IOOverrides {}
