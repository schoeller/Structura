import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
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

  Scan makeScan({ScanPreset? preset}) {
    final mesh = MeshData(
      positions: Float32List.fromList([0, 0, 0, 1, 0, 0, 0, 1, 0]),
      indices: Uint32List.fromList([0, 1, 2]),
    );
    final cloud = PointCloud(
      positions: Float32List.fromList([0.5, 0.5, 0.5, 1.5, 0.5, 0.5]),
      colors: Uint8List.fromList([255, 0, 0, 255, 0, 255, 0, 255]),
    );
    return Scan(
      id: 'test-1',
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
