import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:structura/export/exporters.dart';
import 'package:structura/export/ifc_exporter.dart';
import 'package:structura/export/report_pdf.dart';
import 'package:structura/mesh/regularize.dart';
import 'package:structura/mesh/scan_processor.dart';
import 'package:structura/mesh/straighten.dart';
import 'package:structura/model/capture_report.dart';
import 'package:structura/model/scan.dart';
import 'package:structura/review/review_bundle.dart';
import 'package:structura/storage/scan_store.dart';
import 'package:structura/ui/review_screen.dart';
import 'package:structura/ui/viewer_screen.dart';
import 'package:structura/vectorize/persistence.dart';
import 'package:structura/vectorize/plane_fit.dart';
import 'package:structura/vectorize/plane_objects.dart';

/// Vectorize Phase 1 — the app integration around the core fitter:
/// the `vectorizePlanes` flag (ON path), the versioned `primitives.json`
/// sidecar, the review bundle, the report rows (Review tab + PDF), the DXF
/// and IFC exports, straightening off the fitted planes (owner decision D4),
/// and the D2 road tag. Flag-OFF byte-identity lives in
/// test/vectorize_flagoff_golden_test.dart.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // ── synthetic room: floor y=0 + wall x≈1 + wall z=1, ±5 mm fixed noise ────

  double hash01(int i, int c) {
    final s = math.sin(i * 12.9898 + c * 78.233) * 43758.5453;
    return s - s.floorToDouble();
  }

  double noise(int i, int c) => 0.005 * (2 * hash01(i, c) - 1);

  /// 9×9-vertex grids (0.25 m steps). [wallXOffset] moves the x-wall off its
  /// recorded position — the seam between "fitted planes win" and "detected
  /// planes win" tests.
  MeshData roomMesh({double wallXOffset = 0.0}) {
    const steps = 8;
    const step = 0.25;
    final base = <double>[];
    final idx = <int>[];

    void grid(
      double Function(int i, int j) x,
      double Function(int i, int j) y,
      double Function(int i, int j) z,
    ) {
      final start = base.length ~/ 3;
      for (var i = 0; i <= steps; i++) {
        for (var j = 0; j <= steps; j++) {
          base..add(x(i, j))..add(y(i, j))..add(z(i, j));
        }
      }
      for (var i = 0; i < steps; i++) {
        for (var j = 0; j < steps; j++) {
          final a = start + i * (steps + 1) + j;
          final b = start + (i + 1) * (steps + 1) + j;
          final c = start + i * (steps + 1) + j + 1;
          final d = start + (i + 1) * (steps + 1) + j + 1;
          idx..add(a)..add(b)..add(c)..add(b)..add(d)..add(c);
        }
      }
    }

    grid((i, j) => -1 + i * step, (_, __) => 0, (_, j) => -1 + j * step);
    grid(
      (_, __) => 1 + wallXOffset,
      (_, j) => j * step,
      (i, _) => -1 + i * step,
    );
    grid((i, _) => -1 + i * step, (_, j) => j * step, (_, __) => 1);

    final noisy = Float32List(base.length);
    for (var v = 0; v < base.length ~/ 3; v++) {
      noisy[v * 3] = base[v * 3] + noise(v, 1);
      noisy[v * 3 + 1] = base[v * 3 + 1] + noise(v, 2);
      noisy[v * 3 + 2] = base[v * 3 + 2] + noise(v, 3);
    }
    final colors = Uint8List((base.length ~/ 3) * 4);
    for (var i = 0; i < colors.length; i++) {
      colors[i] = 200;
    }
    return MeshData(
      positions: noisy,
      indices: Uint32List.fromList(idx),
      colors: colors,
    );
  }

  /// The scan's detected structural planes. The FLOOR normal is (0,-1,0):
  /// the grid winding makes every derived/recomputed vertex normal point
  /// -y. The fitter's normal gate compares axes (|dot|), so either sign
  /// fits — the recorded sign simply mirrors the mesh's own winding, as a
  /// real scan's recorded planes would. The x-wall's recorded normal is
  /// YAWED 2° (a realistic ARCore wobble): the fitter refines it back to
  /// the data, so the straighten group can tell the fitted path (plane
  /// refined from the mesh, exactly square) from the recorded path (plane
  /// keeps the recorded heading).
  List<ScanPlaneInfo> detectedPlanes() {
    const yaw = 2 * math.pi / 180.0;
    return [
      const ScanPlaneInfo(
        type: 'HORIZONTAL_UPWARD',
        cx: 0,
        cy: 0,
        cz: 0,
        nx: 0,
        ny: -1,
        nz: 0,
        extentX: 2,
        extentZ: 2,
        polygonVertices: 0,
      ),
      ScanPlaneInfo(
        type: 'VERTICAL',
        cx: 1,
        cy: 1,
        cz: 0,
        nx: -math.cos(yaw),
        ny: 0,
        nz: math.sin(yaw),
        extentX: 2,
        extentZ: 2,
        polygonVertices: 0,
      ),
      const ScanPlaneInfo(
        type: 'VERTICAL',
        cx: 0,
        cy: 1,
        cz: 1,
        nx: 0,
        ny: 0,
        nz: 1,
        extentX: 2,
        extentZ: 2,
        polygonVertices: 0,
      ),
    ];
  }

  Scan roomScan({
    double wallXOffset = 0.0,
    String id = 'vector-1',
    String? processMetricsJson,
    List<PrimitiveObject>? primitives,
    bool withDiagnostics = true,
  }) =>
      Scan(
        id: id,
        createdAt: DateTime.utc(2026, 1, 1, 12, 30),
        quality: CaptureQuality.lidar,
        name: 'Vector probe',
        preset: ScanPreset.room,
        gravityAligned: true,
        mesh: roomMesh(wallXOffset: wallXOffset),
        planes: detectedPlanes(),
        processMetricsJson: processMetricsJson,
        primitives: primitives,
        diagnosticsJson: withDiagnostics
            ? '{"settings": {"mode": "room", "voxelSize": 0.03}}'
            : null,
      );

  /// Direct fit (pure, no isolate) — the shared fixture for report/export
  /// tests: floor + two walls.
  PlaneFitResult fitRoom({double wallXOffset = 0.0, String id = 'vector-1'}) =>
      fitPlanes(
        roomMesh(wallXOffset: wallXOffset),
        detectedPlanes(),
        scanId: id,
      );

  /// A five-class object set for the export tests: the fit's own geometry,
  /// re-classed through the public road-tag helpers.
  List<PrimitiveObject> fiveClassObjects() {
    final objects = fitRoom(id: 'export-1').objects;
    assert(objects.length >= 3);
    return [
      objects[0], // ground
      objects[1], // wall
      withVectorClass(objects[2], VectorClass.sheetPile),
      withVectorClass(objects[0], VectorClass.road),
      withVectorClass(objects[1], VectorClass.unclassifiedPlane),
    ];
  }

  /// [fiveClassObjects] with firm support facts (R13: ≥1000 inliers,
  /// confidence ≥0.25). The room fit's own objects are all doubtful (a few
  /// dozen points each), and since R20 the CAD/BIM exports write firm planes
  /// by default — so the class-layer / entity-mapping tests export THESE.
  List<PrimitiveObject> fiveClassFirmObjects() => [
        for (final o in fiveClassObjects())
          PrimitiveObject.fromJson(
            o.toJson()
              ..['inlierCount'] = 5000
              ..['confidence'] = 0.5,
          ),
      ];

  group('flag ON: process → primitives → sidecar round trip', () {
    late Directory tmp;
    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('structura-vectorize');
      ScanStore.setOverrideRoot(tmp);
    });
    tearDown(() async {
      ScanStore.setOverrideRoot(null);
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    test('processing with the flag fits the room: ground + 2 walls, no road',
        () async {
      final processed =
          await ScanProcessor.process(roomScan(), vectorizePlanes: true);
      final objects = processed.primitives;
      expect(objects, isNotNull);
      expect(objects, hasLength(3));
      expect(
        objects!.map((o) => o.cls).toSet(),
        {VectorClass.ground, VectorClass.wall},
        reason: 'geometry classes only — road is never auto-assigned (D2)',
      );
      expect(objects.any((o) => o.cls == VectorClass.road), isFalse);
      expect(objects.every((o) => o.provisional), isFalse);
      expect(
        objects.every((o) => o.fittedMesh == FittedMesh.processed),
        isTrue,
      );
      expect(objects.every((o) => o.outline.length >= 3), isTrue);
      expect(objects.every((o) => o.rmsMm.isFinite), isTrue);
    });

    test('the sidecar is written beside the scan and reloads', () async {
      final scan = roomScan();
      final processed = await ScanProcessor.process(scan, vectorizePlanes: true);
      await ScanStore.save(processed);

      final file = File(
        '${(await ScanStore.root()).path}/${scan.id}/$primitivesFileName',
      );
      expect(file.existsSync(), isTrue, reason: 'primitives.json beside scan');
      final decoded = jsonDecode(file.readAsStringSync()) as Map;
      expect(decoded['formatVersion'], 1);
      expect(decoded['fittedMesh'], 'processed');
      expect((decoded['voxelSizeMeters'] as num).toDouble(), 0.03);
      expect(decoded['pointCount'], processed.mesh.vertexCount);
      expect(
        decoded['unclaimedPointCount'],
        lessThanOrEqualTo(processed.mesh.vertexCount),
      );
      expect(decoded['objects'], hasLength(3));

      final reloaded = await ScanStore.load(scan.id);
      expect(reloaded.primitives, isNotNull);
      expect(reloaded.primitives, hasLength(3));
      for (var i = 0; i < 3; i++) {
        expect(reloaded.primitives![i].id, processed.primitives![i].id);
        expect(reloaded.primitives![i].cls, processed.primitives![i].cls);
        expect(
          reloaded.primitives![i].inlierCount,
          processed.primitives![i].inlierCount,
        );
        expect(
          reloaded.primitives![i].rmsMm,
          processed.primitives![i].rmsMm,
        );
        expect(
          reloaded.primitives![i].outline.length,
          processed.primitives![i].outline.length,
        );
      }
    });

    test('flag OFF (default) never writes the sidecar', () async {
      final scan = roomScan();
      final processed = await ScanProcessor.process(scan);
      expect(processed.primitives, isNull);
      await ScanStore.save(processed);
      final file = File(
        '${(await ScanStore.root()).path}/${scan.id}/$primitivesFileName',
      );
      expect(file.existsSync(), isFalse);
      final reloaded = await ScanStore.load(scan.id);
      expect(reloaded.primitives, isNull);
    });

    test('a straightened re-save updates fittedMesh, keeps the objects',
        () async {
      final scan = roomScan(id: 'vector-straight');
      final processed =
          await ScanProcessor.process(scan, vectorizePlanes: true);
      final straightened = straightenRoom(processed, RegularizeOptions());
      await ScanStore.save(straightened);

      final sidecar = File(
        '${(await ScanStore.root()).path}/${scan.id}/$primitivesFileName',
      );
      expect(sidecar.existsSync(), isTrue);
      final decoded = jsonDecode(sidecar.readAsStringSync()) as Map;
      expect(decoded['fittedMesh'], 'straightened');
      expect(decoded['objects'], hasLength(3));

      final reloaded = await ScanStore.load(scan.id);
      expect(reloaded.primitives, hasLength(3));
    });

    test('unknown/newer sidecar formatVersion loads as null, never throws',
        () async {
      final scan = roomScan();
      final processed = await ScanProcessor.process(scan, vectorizePlanes: true);
      await ScanStore.save(processed);
      final sidecar = File(
        '${(await ScanStore.root()).path}/${scan.id}/$primitivesFileName',
      );
      final j = jsonDecode(sidecar.readAsStringSync()) as Map;
      j['formatVersion'] = 2; // a NEWER schema this build cannot know
      sidecar.writeAsStringSync(jsonEncode(j));

      final reloaded = await ScanStore.load(scan.id);
      expect(reloaded.primitives, isNull);
      expect(reloaded.mesh.vertexCount, processed.mesh.vertexCount);
    });
  });

  group('persistence decoding tolerance', () {
    test('encode → decode round-trips the envelope and the objects', () {
      final objects = fiveClassObjects();
      final json = encodePrimitivesJson(
        objects: objects,
        fittedMesh: FittedMesh.straightened,
        voxelSizeMeters: 0.03,
        pointCount: 243,
        unclaimedPointCount: 13,
      );
      final decoded = decodePrimitivesJson(json);
      expect(decoded, isNotNull);
      expect(decoded!.formatVersion, 1);
      expect(decoded.fittedMesh, FittedMesh.straightened);
      expect(decoded.voxelSizeMeters, 0.03);
      expect(decoded.pointCount, 243);
      expect(decoded.unclaimedPointCount, 13);
      expect(decoded.objects, hasLength(objects.length));
      for (var i = 0; i < objects.length; i++) {
        expect(decoded.objects[i].id, objects[i].id);
        expect(decoded.objects[i].cls, objects[i].cls);
      }
    });

    test('unknown or missing formatVersion → null', () {
      final json = encodePrimitivesJson(
        objects: fiveClassObjects(),
        fittedMesh: FittedMesh.processed,
        voxelSizeMeters: 0.03,
        pointCount: 1,
        unclaimedPointCount: 0,
      );
      final newer = (jsonDecode(json) as Map)..['formatVersion'] = 99;
      expect(decodePrimitivesJson(jsonEncode(newer)), isNull);
      final missing = (jsonDecode(json) as Map)..remove('formatVersion');
      expect(decodePrimitivesJson(jsonEncode(missing)), isNull);
      expect(decodePrimitivesJson('{broken'), isNull);
    });

    test('unknown enum names degrade to the neutral member (core contract)',
        () {
      final json = encodePrimitivesJson(
        objects: fiveClassObjects(),
        fittedMesh: FittedMesh.processed,
        voxelSizeMeters: 0.03,
        pointCount: 1,
        unclaimedPointCount: 0,
      );
      final j = jsonDecode(json) as Map;
      (j['objects'] as List)[0]['class'] = 'column'; // a FUTURE class
      (j['objects'] as List)[0]['sourcePass'] = 'drift';
      (j['objects'] as List)[0]['fittedMesh'] = 'warped';
      final decoded = decodePrimitivesJson(jsonEncode(j));
      expect(decoded, isNotNull);
      expect(decoded!.objects.first.cls, VectorClass.unclassifiedPlane);
      expect(decoded.objects.first.sourcePass, FitSource.finalPass);
      expect(decoded.objects.first.fittedMesh, FittedMesh.processed);
    });
  });

  group('review bundle', () {
    Future<Map<String, List<int>>> zipFiles(Scan scan) async {
      final bytes = await buildReviewBundle(
        ReviewBundleRequest(scan: scan, notes: 'ok'),
        clock: () => DateTime.utc(2026, 1, 2),
      );
      final archive = ZipDecoder().decodeBytes(bytes);
      return {
        for (final f in archive) f.name: f.content as List<int>,
      };
    }

    String textOf(Map<String, List<int>> files, String name) =>
        utf8.decode(files[name]!);

    test('primitives.json is in the zip, manifest and README when present',
        () async {
      final objects = fiveClassObjects();
      final files = await zipFiles(
        roomScan(primitives: objects, processMetricsJson: null),
      );
      expect(files.containsKey('primitives.json'), isTrue);
      final sidecar = jsonDecode(textOf(files, 'primitives.json')) as Map;
      expect(sidecar['formatVersion'], 1);
      expect(sidecar['objects'], hasLength(objects.length));

      final manifest = jsonDecode(textOf(files, 'manifest.json')) as Map;
      final paths = [
        for (final f in manifest['files'] as List) f['path'],
      ];
      expect(paths, contains('primitives.json'));

      expect(textOf(files, 'README.txt'), contains('primitives.json'));
    });

    test('absent fit: the bundle lists the omission honestly', () async {
      final files = await zipFiles(roomScan());
      expect(files.containsKey('primitives.json'), isFalse);
      final manifest = jsonDecode(textOf(files, 'manifest.json')) as Map;
      final omitted = [
        for (final o in manifest['omitted'] as List) o as String,
      ];
      expect(
        omitted.any((o) => o.startsWith('primitives.json')),
        isTrue,
      );
      expect(textOf(files, 'README.txt'), contains('primitives.json'));
    });
  });

  group('report rows (Review tab + PDF)', () {
    test('one row per object with honest fit-residual wording', () {
      final objects = fiveClassObjects();
      final report = CaptureReport.fromScan(
        roomScan(primitives: objects),
      );
      expect(report.vectorRows, hasLength(objects.length));
      expect(
        report.vectorRows.map((r) => r.label).toSet(),
        containsAll(<String>[
          'Vector plane: Ground',
          'Vector plane: Wall',
          'Vector plane: Sheet pile (candidate)',
          'Vector plane: Road',
          'Vector plane: Unclassified plane',
        ]),
      );
      for (final row in report.vectorRows) {
        expect(row.value, contains('fit residual'));
        expect(row.value, contains('as scanned'));
        expect(row.value, isNot(contains('accuracy')));
        expect(row.value, isNot(contains('after straightening')));
      }
      // The summary line, in the brief's shape. The synthetic room's objects
      // each carry only ~81 inlier points — thin support — so every class
      // honestly splits as doubtful (standing, DECISIONS R13).
      expect(
        report.vectorSummary,
        '5 vector objects (planes): 1 ground (1 doubtful), '
        '1 road (1 doubtful), 1 walls (1 doubtful), '
        '1 sheet-pile candidates (1 doubtful), '
        '1 unclassified (1 doubtful)',
      );
    });

    test('a straightened scan re-measures the residual on that mesh', () async {
      // Straighten FOR REAL: process with the flag, snap the mesh onto the
      // fitted planes, then report. Snapping puts the vertices ON those
      // planes, so the re-measured residual shrinks.
      final scan = roomScan(id: 'vector-report-straight');
      final processed = await ScanProcessor.process(scan, vectorizePlanes: true);
      final straightened = straightenRoom(processed, RegularizeOptions());
      final report = CaptureReport.fromScan(straightened);
      expect(report.vectorRows, hasLength(3));
      for (final row in report.vectorRows) {
        expect(row.rmsMmAfterStraightening, isNotNull);
        expect(row.value, contains('after straightening'));
        expect(
          row.rmsMmAfterStraightening!,
          lessThanOrEqualTo(row.rmsMmAsScanned + 0.5),
        );
      }
      // An un-straightened scan of the same room has no such column.
      final plain = CaptureReport.fromScan(processed);
      for (final row in plain.vectorRows) {
        expect(row.rmsMmAfterStraightening, isNull);
        expect(row.value, isNot(contains('after straightening')));
      }
    });

    test('flag OFF: no rows, no summary — nothing else changes', () {
      final report = CaptureReport.fromScan(roomScan());
      expect(report.vectorRows, isEmpty);
      expect(report.vectorSummary, isNull);
    });

    testWidgets('the Report tab shows the rows and the summary',
        (tester) async {
      final report = CaptureReport.fromScan(
        roomScan(primitives: fiveClassObjects()),
      );
      expect(report.vectorRows, isNotEmpty);
      await tester.pumpWidget(
        MaterialApp(
          home: ReviewScreen(
            scan: roomScan(primitives: fiveClassObjects()),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Report'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Vector plane: Ground'), findsOneWidget);
      expect(find.textContaining('Vector plane: Wall'), findsOneWidget);
      expect(find.textContaining('fit residual'), findsWidgets);
      expect(
        find.textContaining('vector objects (planes):'),
        findsOneWidget,
      );
    });

    test('the PDF prints the same rows and summary', () async {
      final bytes = await buildCaptureReportPdf(
        CaptureReport.fromScan(roomScan(primitives: fiveClassObjects())),
        scanName: 'Vector probe',
        createdAt: DateTime.utc(2026, 1, 1, 12, 30),
        compress: false,
      );
      final words = pdfWords(bytes);
      for (final w in [
        'Vector',
        'plane:',
        'Ground',
        'Wall',
        'fit',
        'residual',
        'as',
        'scanned',
        'vector',
        'objects',
        '(planes):',
      ]) {
        expect(words, contains(w), reason: 'missing PDF word "$w"');
      }
      // Flag OFF: no vector rows at all.
      final plain = pdfWords(
        await buildCaptureReportPdf(
          CaptureReport.fromScan(roomScan()),
          compress: false,
        ),
      );
      expect(plain, isNot(contains('residual')));
    });
  });

  group('DXF outlines', () {
    test('one closed POLYLINE per object on STRUCTURAVECTOR_<CLASS> layers',
        () {
      // Firm facts (R13): since R20 only firm objects are exported by
      // default, so only they ever reach the class layers.
      final objects = fiveClassFirmObjects();
      final dxf = MeshExporters.encodeDxfVectorObjects(objects);
      // 5 objects → 5 POLYLINE entities; each a closed R12 3D polyline
      // (flag 70 = 9) whose vertices carry the 3D vertex flag 32.
      expect('POLYLINE'.allMatches(dxf).length, objects.length);
      expect('70\n9'.allMatches(dxf).length, objects.length);
      expect('70\n32'.allMatches(dxf).length, greaterThan(objects.length));
      expect('STRUCTURAVECTOR_GROUND'.allMatches(dxf).length, greaterThan(0));
      expect('STRUCTURAVECTOR_WALL'.allMatches(dxf).length, greaterThan(0));
      expect('STRUCTURAVECTOR_SHEETPILE'.allMatches(dxf).length, greaterThan(0));
      expect('STRUCTURAVECTOR_ROAD'.allMatches(dxf).length, greaterThan(0));
      expect(
        'STRUCTURAVECTOR_UNCLASSIFIED'.allMatches(dxf).length,
        greaterThan(0),
      );
    });

    test('scan dispatch: objects win when present, planes otherwise', () {
      final scan = roomScan(primitives: fiveClassFirmObjects());
      expect(
        MeshExporters.encodeDxfForScan(scan),
        MeshExporters.encodeDxfVectorObjects(scan.primitives!),
      );
      final plain = roomScan();
      expect(
        MeshExporters.encodeDxfForScan(plain),
        MeshExporters.encodeDxfPlanes(plain.planes),
      );
    });
  });

  group('IFC entities', () {
    String text(Scan scan) => ascii.decode(encodeIfcPlanes(scan));

    test('each vector object maps to its IFC 4x3 entity', () {
      // Firm facts (R13): since R20 only firm objects are exported by default.
      final scan = roomScan(primitives: fiveClassFirmObjects());
      final t = text(scan);
      // With vector objects present the detected planes are NOT exported as
      // proxies (they would duplicate every surface): only the 1 unclassified
      // vector object is a proxy.
      expect('IFCBUILDINGELEMENTPROXY('.allMatches(t).length, 1);
      expect('IFCSLAB('.allMatches(t).length, 1); // ground
      expect('IFCWALL('.allMatches(t).length, 1); // wall
      expect('IFCPILE('.allMatches(t).length, 1); // sheet pile
      expect('IFCROAD('.allMatches(t).length, 1); // road
      // The documented ObjectTypes carry the meaning the enums cannot.
      expect(t, contains("'Sheet pile'"));
      expect(t, contains("'Structura unclassified plane'"));
      expect(t, contains("'Road'"));
      // Every vector object got its own brep of 0.02 m thickness.
      expect('IFCFACETEDBREP('.allMatches(t).length, 5); // 5 objects, no duplicate plane slabs
    });

    test('flag OFF: no vector entities at all', () {
      final t = text(roomScan());
      expect('IFCSLAB('.allMatches(t).length, 0);
      expect('IFCWALL('.allMatches(t).length, 0);
      expect('IFCPILE('.allMatches(t).length, 0);
      expect('IFCROAD('.allMatches(t).length, 0);
      expect('IFCBUILDINGELEMENTPROXY('.allMatches(t).length, 3);
      expect('IFCFACETEDBREP('.allMatches(t).length, 3);
    });
  });

  group('straighten plane source (owner decision D4)', () {
    // The mesh wall is an exact x=1 plane; the RECORDED plane is yawed 2°.
    // The fit refines its plane from the wall's own points (heading ≈ −90°
    // exactly), so straightening off the FITTED objects lands the wall
    // planar and square, while the recorded plane drags it onto the yawed
    // heading (x drifting with z, exactly today's behaviour). That is the
    // observable "fitted planes win".
    //
    // Wall-x vertices: y above the floor band, z away from the z-wall.
    (double, double) wallXStats(MeshData mesh) {
      final xs = <double>[];
      for (var v = 0; v < mesh.vertexCount; v++) {
        final x = mesh.positions[v * 3];
        final y = mesh.positions[v * 3 + 1];
        final z = mesh.positions[v * 3 + 2];
        if (y > 0.05 && (z - 1).abs() > 0.05) xs.add(x);
      }
      final mean = xs.reduce((a, b) => a + b) / xs.length;
      final variance =
          xs.map((x) => (x - mean) * (x - mean)).reduce((a, b) => a + b) /
              xs.length;
      return (mean, math.sqrt(variance));
    }

    test('fitted planes win when the scan carries them', () {
      final objects = fitRoom().objects;
      final scan = roomScan(
        primitives: objects,
        id: 'vector-straighten-fitted',
      );
      final result = straightenRoom(scan, RegularizeOptions());

      final metrics = straightenMetricsOf(result);
      expect(metrics, isNotNull);
      expect(metrics!.planeSource, planeSourceFitted);

      // The wall snapped onto the FITTED (refined, square) plane: x is
      // constant across the wall, noise gone.
      final (meanX, stdX) = wallXStats(result.mesh);
      expect(meanX, closeTo(1.0, 0.01));
      expect(stdX, lessThan(0.002));

      // The recorded planes stay untouched on the fitted path.
      for (var i = 0; i < scan.planes.length; i++) {
        expect(identical(result.planes[i], scan.planes[i]), isTrue);
      }
      // The objects ride through unchanged.
      expect(identical(result.primitives, scan.primitives), isTrue);
    });

    test('detected planes drive the pass when no fit exists', () {
      final scan = roomScan(id: 'vector-straighten-detected');
      final result = straightenRoom(scan, RegularizeOptions());
      final metrics = straightenMetricsOf(result);
      expect(metrics, isNotNull);
      expect(metrics!.planeSource, planeSourceDetected);

      // The recorded (yawed) plane wins: the wall lands on the 2°-yawed
      // heading, so x drifts with z — exactly today's behaviour.
      final (meanX, stdX) = wallXStats(result.mesh);
      expect(meanX, closeTo(1.0, 0.01));
      expect(stdX, greaterThan(0.01));
    });

    test('the plane-source metric survives the round trip through JSON', () {
      final objects = fitRoom().objects;
      final result = straightenRoom(
        roomScan(primitives: objects, id: 'vector-source-json'),
        RegularizeOptions(),
      );
      final decoded =
          jsonDecode(result.processMetricsJson!) as Map;
      expect(decoded['straightenedPlaneSource'], planeSourceFitted);
      final metrics = straightenMetricsOf(result);
      expect(metrics!.planeSource, planeSourceFitted);
    });
  });

  group('road tag (decision D2)', () {
    late Directory tmp;
    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('structura-roadtag');
      ScanStore.setOverrideRoot(tmp);
    });
    tearDown(() async {
      ScanStore.setOverrideRoot(null);
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    test('tag → persist → reload → remove round trip', () async {
        final scan = roomScan(id: 'road-tag-1');
        final processed =
            await ScanProcessor.process(scan, vectorizePlanes: true);
        final ground = processed.primitives!
            .firstWhere((o) => o.cls == VectorClass.ground);

        // Ground and unclassified planes can be tagged; walls cannot.
        expect(canTagAsRoad(ground), isTrue);
        expect(
          canTagAsRoad(
            processed.primitives!.firstWhere(
              (o) => o.cls == VectorClass.wall,
            ),
          ),
          isFalse,
        );

        final tagged = processed.primitives!
            .map(
              (o) => o == ground
                  ? withVectorClass(o, VectorClass.road)
                  : o,
            )
            .toList();
        final tagScan = Scan(
          id: processed.id,
          createdAt: processed.createdAt,
          quality: processed.quality,
          name: processed.name,
          gravityAligned: processed.gravityAligned,
          pointCloud: processed.pointCloud,
          planes: processed.planes,
          mesh: processed.mesh,
          diagnosticsJson: processed.diagnosticsJson,
          primitives: tagged,
        );
        await ScanStore.save(tagScan);
        final reloaded = await ScanStore.load(scan.id);
        expect(
          reloaded.primitives!.any((o) => o.cls == VectorClass.road),
          isTrue,
        );
        final roadObject =
            reloaded.primitives!.firstWhere((o) => o.cls == VectorClass.road);
        expect(roadObject.id, ground.id);

        // Removing the tag restores the class the geometry supports: a
        // near-horizontal plane returns to ground.
        final untagged = withoutRoadTag(roadObject);
        expect(untagged.cls, VectorClass.ground);
        final vertical = reloaded.primitives!
            .firstWhere((o) => o.cls == VectorClass.wall);
        expect(withoutRoadTag(vertical).cls, VectorClass.unclassifiedPlane);
    });

    testWidgets('the viewer object list tags and untags', (tester) async {
        // A tall surface: the expanded tile's rows must be on screen for the
        // taps to land (the viewer's fixed bottom column shares the build
        // contract of the structural-planes tile above it).
        tester.view.physicalSize = const Size(800, 1600);
        tester.view.devicePixelRatio = 1;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });
        // Pure fit — ScanProcessor.process uses compute(), whose isolate
        // reply never arrives inside a widget test's fake-async zone.
        final scan = roomScan(id: 'road-tag-ui');
        final uiScan = Scan(
          id: scan.id,
          createdAt: scan.createdAt,
          quality: scan.quality,
          name: scan.name,
          gravityAligned: scan.gravityAligned,
          planes: scan.planes,
          mesh: scan.mesh,
          diagnosticsJson: scan.diagnosticsJson,
          primitives: fitRoom(id: scan.id).objects,
        );
        await tester.runAsync(() => ScanStore.save(uiScan));
        await tester.pumpWidget(MaterialApp(home: ViewerScreen(scan: uiScan)));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Vector objects (3)'));
        await tester.pumpAndSettle();
        expect(find.text('Tag as road'), findsWidgets);
        expect(find.text('Remove road tag'), findsNothing);

        await tester.runAsync(() async {
          await tester.tap(find.text('Tag as road').first);
          var waited = 0;
          // Generous bound: a slow CI runner can need several seconds for
          // the sidecar save; this test failed once with a 1 s limit.
          while (find.text('Remove road tag').evaluate().isEmpty &&
              waited < 600) {
            await tester.pump(const Duration(milliseconds: 25));
            await Future<void>.delayed(const Duration(milliseconds: 10));
            waited++;
          }
          // The save runs after the setState — poll the store until the tag
          // has actually reached the sidecar.
          for (var i = 0; i < 400; i++) {
            final reloaded = await ScanStore.load(scan.id);
            if (reloaded.primitives!.any((o) => o.cls == VectorClass.road)) {
              return;
            }
            await Future<void>.delayed(const Duration(milliseconds: 50));
          }
          fail('the road tag never persisted to the sidecar');
        });
        await tester.pumpAndSettle();
        expect(find.text('Remove road tag'), findsOneWidget);
    });
  });
}

/// PDF text extraction (same technique as test/report_pdf_test.dart): the
/// uncompressed document's literal strings.
List<String> pdfWords(Uint8List bytes) {
  final text = latin1.decode(bytes);
  final literal = RegExp(r'\(((?:\\.|[^()\\])*)\)');
  return [
    for (final m in literal.allMatches(text)) _unescapePdfString(m.group(1)!),
  ];
}

String _unescapePdfString(String raw) => raw.replaceAllMapped(
      RegExp(r'\\([nrtbf()\\]|\d{1,3})'),
      (m) {
        final e = m.group(1)!;
        if (e.length == 1) {
          return const {
            'n': '\n',
            'r': '\r',
            't': '\t',
            'b': '\b',
            'f': '\f',
          }[e] ?? e;
        }
        return String.fromCharCode(int.parse(e, radix: 8));
      },
    );
