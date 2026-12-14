import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/ar/ar_service.dart';
import 'package:structura/export/export_service.dart';
import 'package:structura/export/exporters.dart';
import 'package:structura/model/scan.dart';
import 'package:structura/ui/viewer_screen.dart';

/// The full "Export to…" matrix plus the "View in AR" availability gate.
///
/// Every format the sheet offers (GLB, OBJ, PLY, STL, DXF, LAS, IFC) is tapped
/// with a small in-memory scan on a temp store root; the share handler is
/// mocked, and the produced file is re-read and checked for the format's real
/// magic bytes/headers AND the triangle/point/plane counts of the scan.
///
/// Formats deliberately NOT in the sheet (documented, per honest-export):
///   • USDZ — needs the native `structura/export` converter (Apple Model I/O /
///     the bundled Android converter). A host without it must get a TYPED
///     `ExportException` (which the viewer toasts), never silently-wrong bytes
///     — asserted in `usdz fails typed on hosts without the native converter`.
///   • GeoJSON — not a sheet option: it is written automatically as the
///     `scan.geojson` sidecar for geotagged scans (covered by
///     test/scan_store_test.dart).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  final sharedCalls = <Map<String, dynamic>>[];

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('structura-viewer-export-test');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      ..setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        (call) async =>
            call.method == 'getTemporaryDirectory' ? tmp.path : null,
      )
      ..setMockMethodCallHandler(
        const MethodChannel('dev.fluttercommunity.plus/share'),
        (call) async {
          sharedCalls.add((call.arguments! as Map).cast<String, dynamic>());
          return 'dev.fluttercommunity.plus/share/unavailable';
        },
      );
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      ..setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        null,
      )
      ..setMockMethodCallHandler(
        const MethodChannel('dev.fluttercommunity.plus/share'),
        null,
      );
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  // ── fixtures ──────────────────────────────────────────────────────────────
  // 4 vertices / 2 triangles, a 3-point cloud, 2 planes (one with a polygon
  // outline, one legacy) — counts small enough to assert per byte range.

  const wall = ScanPlaneInfo(
    type: 'VERTICAL',
    cx: 1,
    cy: 1.2,
    cz: 0,
    nx: 0,
    ny: 0,
    nz: 1,
    extentX: 2.0,
    extentZ: 0.1,
    polygonVertices: 4,
    polygon: [0, 0.2, 0, 2, 0.2, 0, 2, 2.2, 0, 0, 2.2, 0],
  );
  const floor = ScanPlaneInfo(
    type: 'HORIZONTAL_UPWARD',
    cx: 0,
    cy: 0,
    cz: 0,
    nx: 0,
    ny: 1,
    nz: 0,
    extentX: 1.0,
    extentZ: 1.0,
    polygonVertices: 4,
  );

  final geo = ScanGeo(
    latitude: 48.8584,
    longitude: 2.2945,
    altitude: 33.0,
    horizontalAccuracy: 4.0,
    headingDegrees: 90,
    worldYawOffsetDegrees: 90,
    capturedAt: DateTime(2026, 1, 1),
  );

  Scan scan({
    bool mesh = true,
    bool cloud = true,
    bool planes = true,
    ScanGeo? geo,
  }) =>
      Scan(
        id: 'viewer-export-test',
        createdAt: DateTime(2026, 1, 1),
        quality: CaptureQuality.depthFromMotion,
        name: 'Viewer Export Probe',
        geo: geo,
        mesh: mesh
            ? MeshData(
                positions: Float32List.fromList(
                  [0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1],
                ),
                indices: Uint32List.fromList([0, 1, 2, 0, 1, 3]),
              )
            : MeshData(positions: Float32List(0), indices: Uint32List(0)),
        pointCloud: cloud
            ? PointCloud(
                positions: Float32List.fromList([0, 0, 0, 1, 0, 0, 0, 1, 0]),
              )
            : null,
        planes: planes ? const [wall, floor] : const [],
      );

  /// Pump the viewer (full screen), open the export sheet, tap [option], wait
  /// for the mocked share sheet to record the produced file, return the call.
  Future<Map<String, dynamic>> exportViaSheet(
    WidgetTester tester, {
    required Scan scan,
    required String option,
    ArService? ar,
    /// Runs after the option row was tapped — before the wait for the share
    /// call — so a test can answer an intermediate dialog.
    Future<void> Function()? afterTap,
  }) async {
    sharedCalls.clear();
    await tester.pumpWidget(
      MaterialApp(
        home: ViewerScreen(
          scan: scan,
          ar: ar ?? _StubAr(ArAvailability.supported),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Export'));
    await tester.tap(find.text('Export'));
    await tester.pumpAndSettle();
    expect(find.text('Export to…'), findsOneWidget);
    await tester.ensureVisible(find.text(option));
    await tester.pumpAndSettle();
    await tester.tap(find.text(option));
    await tester.pumpAndSettle();
    await afterTap?.call();
    // The export chain interleaves fake-time platform-channel round-trips
    // (path_provider, the share mock) with REAL file I/O — neither completes
    // alone, so alternate fake pumps and real-time windows until the mocked
    // share sheet records the produced file (same pattern as home_screen_test).
    await tester.runAsync(() async {
      var waited = 0;
      while (sharedCalls.isEmpty && waited < 400) {
        await tester.pump(const Duration(milliseconds: 50));
        await Future<void>.delayed(const Duration(milliseconds: 25));
        waited++;
      }
    });
    await tester.pumpAndSettle();
    expect(
      sharedCalls,
      isNotEmpty,
      reason: 'tapping "$option" must produce and share a file',
    );
    return sharedCalls.first;
  }

  Future<Uint8List> readShared(WidgetTester tester, String path) async {
    late Uint8List bytes;
    await tester.runAsync(() async {
      bytes = await File(path).readAsBytes();
    });
    return bytes;
  }

  Future<String> readSharedText(WidgetTester tester, String path) async {
    late String text;
    await tester.runAsync(() async {
      text = await File(path).readAsString();
    });
    return text;
  }

  int countLines(String text, String prefix) =>
      text.split('\n').where((l) => l.startsWith(prefix)).length;

  ListTile tileOf(WidgetTester tester, String label) => tester.widget<ListTile>(
        find.ancestor(of: find.text(label), matching: find.byType(ListTile)),
      );

  group('export sheet option matrix', () {
    testWidgets('meshed scan with cloud + planes: every option enabled',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: ViewerScreen(
            scan: scan(),
            ar: _StubAr(ArAvailability.supported),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Export'));
      await tester.tap(find.text('Export'));
      await tester.pumpAndSettle();

      for (final label in ExportService.offered.map((f) => f.label)) {
        final tile = tileOf(tester, label);
        expect(tile.enabled, isTrue, reason: '$label should be enabled');
      }
      // USDZ is AR-only, never a sheet row; GeoJSON is an automatic sidecar.
      expect(find.text('USDZ (Apple / AR)'), findsNothing);
      await tester.pumpAndSettle();
    });

    testWidgets(
        'cloud-only scan (Android before meshing): mesh formats greyed with '
        'reasons, cloud/plane formats offered per content', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: ViewerScreen(
            scan: scan(mesh: false, planes: false),
            ar: _StubAr(ArAvailability.noMesh),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Export'));
      await tester.tap(find.text('Export'));
      await tester.pumpAndSettle();

      expect(tileOf(tester, 'GLB (web, single file)').enabled, isFalse);
      expect(tileOf(tester, 'STL (3D printing)').enabled, isFalse);
      expect(tileOf(tester, 'OBJ (Blender / CAD)').enabled, isTrue);
      expect(tileOf(tester, 'PLY (point cloud / MeshLab)').enabled, isTrue);
      expect(tileOf(tester, 'LAS point cloud (.las)').enabled, isTrue);

      final glb = tileOf(tester, 'GLB (web, single file)');
      expect((glb.subtitle! as Text).data, 'needs mesh');
      final dxf = tileOf(tester, 'DXF (CAD planes)');
      expect(dxf.enabled, isFalse);
      expect((dxf.subtitle! as Text).data, 'No planes in this scan');
      final ifc = tileOf(tester, 'IFC 4x3 planes (.ifc)');
      expect(ifc.enabled, isFalse);
      expect((ifc.subtitle! as Text).data, 'No planes in this scan');
    });

    testWidgets('meshed scan without cloud/planes: LAS greyed — no points',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: ViewerScreen(
            scan: scan(cloud: false, planes: false),
            ar: _StubAr(ArAvailability.supported),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Export'));
      await tester.tap(find.text('Export'));
      await tester.pumpAndSettle();

      final las = tileOf(tester, 'LAS point cloud (.las)');
      expect(las.enabled, isFalse);
      expect((las.subtitle! as Text).data, 'No points in this scan');
      final ifc = tileOf(tester, 'IFC 4x3 planes (.ifc)');
      expect(ifc.enabled, isFalse);
      // PLY still exports (the meshed scan's triangles).
      expect(tileOf(tester, 'PLY (point cloud / MeshLab)').enabled, isTrue);
    });
  });

  group('Gaussian splat seed (untrained)', () {
    const seedRow = 'Gaussian splat seed (untrained)';

    testWidgets('the sheet offers the seed with its honest sub-text',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: ViewerScreen(
            scan: scan(),
            ar: _StubAr(ArAvailability.supported),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Export'));
      await tester.tap(find.text('Export'));
      await tester.pumpAndSettle();

      final tile = tileOf(tester, seedRow);
      expect(tile.enabled, isTrue);
      final sub = tile.subtitle! as Text;
      expect(sub.data, contains('captured point set in the splat file format'));
      expect(sub.data, contains('not a trained splat'));
      expect(sub.data, contains('needs training on a computer'));
      // Never a photorealism claim.
      final lower = sub.data!.toLowerCase();
      expect(lower, isNot(contains('photorealistic')));
      expect(lower, isNot(contains('realistic')));
      expect(lower, isNot(contains('3d photo')));
      await tester.pumpAndSettle();
    });

    testWidgets('no captured points → the row is disabled with the reason',
        (tester) async {
      // A meshed scan without a stored cloud: the seed is the CAPTURED
      // point set, so an empty cloud disables the row (same gate as LAS),
      // even though mesh vertices exist.
      await tester.pumpWidget(
        MaterialApp(
          home: ViewerScreen(
            scan: scan(cloud: false),
            ar: _StubAr(ArAvailability.supported),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Export'));
      await tester.tap(find.text('Export'));
      await tester.pumpAndSettle();

      final tile = tileOf(tester, seedRow);
      expect(tile.enabled, isFalse);
      expect((tile.subtitle! as Text).data, 'No points in this scan');
      await tester.pumpAndSettle();
    });

    testWidgets('the other rows are unchanged: still exactly the 9 offered '
        'formats, plus the seed row', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: ViewerScreen(
            scan: scan(),
            ar: _StubAr(ArAvailability.supported),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Export'));
      await tester.tap(find.text('Export'));
      await tester.pumpAndSettle();

      expect(ExportService.offered.length, 9);
      for (final label in ExportService.offered.map((f) => f.label)) {
        expect(find.text(label), findsOneWidget, reason: '$label still offered');
        expect(tileOf(tester, label).enabled, isTrue);
      }
      expect(find.text(seedRow), findsOneWidget);
      await tester.pumpAndSettle();
    });

    testWidgets('tapping it shares <scan>-splat-seed.ply — the untrained '
        'seed PLY, not a mesh PLY', (tester) async {
      final call = await exportViaSheet(tester, scan: scan(), option: seedRow);
      final path = (call['paths']! as List).first as String;
      expect(path, endsWith('-splat-seed.ply'));
      expect((call['mimeTypes']! as List).first, 'application/octet-stream');

      final bytes = await readShared(tester, path);
      final text = String.fromCharCodes(bytes);
      expect(text, startsWith('ply\n'));
      expect(text, contains('format binary_little_endian 1.0'));
      expect(text, contains('untrained'), reason: 'the header keeps its label');
      expect(text, contains('element vertex 3'), reason: 'the 3 cloud points');
      expect(text, contains('property float f_dc_0'));
      expect(text, contains('property float opacity'));
      expect(text, isNot(contains('element face')));
    });

    testWidgets('a geotagged scan is not asked about location (the seed '
        'carries no GPS)', (tester) async {
      await exportViaSheet(
        tester,
        scan: scan(geo: geo),
        option: seedRow,
        afterTap: () async => expect(
          find.text('Include GPS location'),
          findsNothing,
        ),
      );
    });

    testWidgets('bypassing the sheet gate with no points fails typed, never '
        'an empty seed file', (tester) async {
      Object? caught;
      await tester.runAsync(() async {
        try {
          await ExportService().writeSeedToFile(scan(mesh: false, cloud: false));
        } on Object catch (e) {
          caught = e;
        }
      });
      expect(caught, isA<ExportException>());
      expect((caught! as ExportException).message, contains('No points'));
    });
  });

  group('GLB', () {
    testWidgets('produces a glTF-binary file with the scan\'s 2 triangles',
        (tester) async {
      final call = await exportViaSheet(
        tester,
        scan: scan(),
        option: 'GLB (web, single file)',
      );
      final path = (call['paths']! as List).first as String;
      expect(path, endsWith('.glb'));
      expect((call['mimeTypes']! as List).first, 'model/gltf-binary');

      final bytes = await readShared(tester, path);
      // magic 'glTF', version 2, total length in the header
      expect(String.fromCharCodes(bytes.sublist(0, 4)), 'glTF');
      final bd = ByteData.sublistView(bytes);
      expect(bd.getUint32(4, Endian.little), 2);
      expect(bd.getUint32(8, Endian.little), bytes.length);
      // JSON chunk: 12-byte header, then the chunk's own 8-byte header
      // (length u32 + 'JSON' type) — content follows at offset 20.
      expect(String.fromCharCodes(bytes.sublist(16, 20)), 'JSON');
      final json = String.fromCharCodes(bytes.sublist(20));
      expect(json, contains('"POSITION"'));
      expect(json, contains('"count":4'));
      expect(json, contains('"mode":4'));
    });
  });

  group('OBJ', () {
    testWidgets(
        'meshed scan exports 4 v + 2 f records with the scan name in the header',
        (tester) async {
      final call = await exportViaSheet(
        tester,
        scan: scan(),
        option: 'OBJ (Blender / CAD)',
      );
      final path = (call['paths']! as List).first as String;
      expect(path, endsWith('.obj'));
      expect((call['mimeTypes']! as List).first, 'model/obj');

      final text = await readSharedText(tester, path);
      // starts with the Structura comment header ("# " magic)
      expect(text, startsWith('# Structura export — Viewer Export Probe'));
      expect(countLines(text, 'v '), 4, reason: 'one v per vertex');
      expect(countLines(text, 'f '), 2, reason: 'one f per triangle');
      // OBJ is 1-indexed
      expect(text, contains('f 1 2 3'));
    });

    testWidgets('cloud-only scan exports vertices only (no invented faces)',
        (tester) async {
      final call = await exportViaSheet(
        tester,
        scan: scan(mesh: false, planes: false),
        option: 'OBJ (Blender / CAD)',
      );
      final path = (call['paths']! as List).first as String;
      final text = await readSharedText(tester, path);
      expect(countLines(text, 'v '), 3, reason: 'one v per cloud point');
      expect(countLines(text, 'f '), 0, reason: 'a cloud has no faces');
    });
  });

  group('PLY', () {
    testWidgets('meshed scan → binary mesh PLY with 4 verts / 2 faces',
        (tester) async {
      final call = await exportViaSheet(
        tester,
        scan: scan(),
        option: 'PLY (point cloud / MeshLab)',
      );
      final path = (call['paths']! as List).first as String;
      expect(path, endsWith('.ply'));

      final bytes = await readShared(tester, path);
      final text = String.fromCharCodes(bytes);
      expect(text, startsWith('ply\n'));
      expect(text, contains('format binary_little_endian 1.0'));
      expect(text, contains('element vertex 4'));
      expect(text, contains('element face 2'));
      expect(text, contains('end_header'));
    });

    testWidgets('cloud-only scan → binary point PLY with the 3 points',
        (tester) async {
      final call = await exportViaSheet(
        tester,
        scan: scan(mesh: false, planes: false),
        option: 'PLY (point cloud / MeshLab)',
      );
      final path = (call['paths']! as List).first as String;
      final bytes = await readShared(tester, path);
      final text = String.fromCharCodes(bytes);
      expect(text, startsWith('ply\n'));
      expect(text, contains('element vertex 3'));
      expect(
        text,
        isNot(contains('element face')),
        reason: 'a cloud-only PLY has no faces',
      );
    });
  });

  group('STL', () {
    testWidgets(
        'binary STL: 80-byte header + triangle count 2 + 50-byte records',
        (tester) async {
      final call = await exportViaSheet(
        tester,
        scan: scan(),
        option: 'STL (3D printing)',
      );
      final path = (call['paths']! as List).first as String;
      expect(path, endsWith('.stl'));
      expect((call['mimeTypes']! as List).first, 'model/stl');

      final bytes = await readShared(tester, path);
      const triCount = 2;
      expect(bytes.length, 84 + triCount * 50);
      final bd = ByteData.sublistView(bytes);
      expect(
        bd.getUint32(80, Endian.little),
        triCount,
        reason: 'triangle count right after the 80-byte header',
      );
      // the scan name is the ASCII header
      expect(
        String.fromCharCodes(bytes.sublist(0, 80)).trim(),
        'Viewer Export Probe',
      );
    });
  });

  group('DXF', () {
    testWidgets('R12 DXF: SECTION…ENTITIES, one 3DFACE per plane + outline',
        (tester) async {
      final call = await exportViaSheet(
        tester,
        scan: scan(),
        option: 'DXF (CAD planes)',
      );
      final path = (call['paths']! as List).first as String;
      expect(path, endsWith('.dxf'));
      expect((call['mimeTypes']! as List).first, 'image/vnd.dxf');

      final text = await readSharedText(tester, path);
      expect(text, startsWith('0\nSECTION'));
      expect(text, contains('2\nENTITIES'));
      expect(
        '3DFACE'.allMatches(text).length,
        2,
        reason: 'one 3DFACE per structural plane',
      );
      expect(
        text,
        contains('POLYLINE'),
        reason: 'the wall plane carries a real outline',
      );
      expect(text, contains('ENDSEC'));
      expect(text, contains('EOF'));
    });
  });

  group('LAS', () {
    testWidgets('LAS 1.4 point cloud: LASF magic + the 3 cloud points',
        (tester) async {
      final call = await exportViaSheet(
        tester,
        scan: scan(),
        option: 'LAS point cloud (.las)',
      );
      final path = (call['paths']! as List).first as String;
      expect(path, endsWith('.las'));

      final bytes = await readShared(tester, path);
      // Public header block: 'LASF' signature, version 1.4.
      expect(String.fromCharCodes(bytes.sublist(0, 4)), 'LASF');
      expect(bytes[24], 1, reason: 'version major');
      expect(bytes[25], 4, reason: 'version minor (1.4)');
      final bd = ByteData.sublistView(bytes);
      final u64Count = bd.getUint64(247, Endian.little);
      final legacyCount = bd.getUint32(107, Endian.little);
      final count = u64Count != 0 ? u64Count : legacyCount;
      expect(count, 3, reason: 'one point record per cloud point');
    });
  });

  group('PTS', () {
    const row = 'PTS point cloud (.pts)';

    testWidgets('the row shows the point count summary; an unknown origin '
        'stays unknown', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: ViewerScreen(
            scan: scan()..pointCloudOrigin = PointCloudOrigin.fusedDepth,
            ar: _StubAr(ArAvailability.supported),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Export'));
      await tester.tap(find.text('Export'));
      await tester.pumpAndSettle();
      final tile = tileOf(tester, row);
      expect(tile.enabled, isTrue);
      expect(
        (tile.subtitle! as Text).data,
        'PTS: 3 points, cloud origin: fused-depth',
      );
      await tester.pumpAndSettle();
    });

    testWidgets('produces an ASCII PTS file: count line, x y z i points, '
        'trailing provenance', (tester) async {
      final call = await exportViaSheet(tester, scan: scan(), option: row);
      final path = (call['paths']! as List).first as String;
      expect(path, endsWith('.pts'));
      expect((call['mimeTypes']! as List).first, 'application/octet-stream');

      final text = await readSharedText(tester, path);
      final lines = text.split('\n');
      expect(lines.first, '3', reason: 'the PTS count line');
      // This fixture cloud has no colours → x y z i, 4 columns.
      expect(lines[1].split(' ').length, 4);
      expect(double.parse(lines[1].split(' ')[0]), 0);
      expect(lines[2].split(' ')[0], '1.000000');
      // The provenance block trails the points (see pts_exporter.dart).
      final comments = lines.skip(4).where((l) => l.isNotEmpty).join('\n');
      expect(comments, contains('// Structura point cloud'));
      expect(comments, contains('// unit: metre'));
      expect(comments, contains('// colour: none'));
      expect(comments, contains('// intensity: none'));
      expect(
        comments,
        isNot(contains('// origin:')),
        reason: 'this fixture scan states no origin',
      );
    });
  });

  group('IFC', () {
    testWidgets('IFC4x3 STEP file: ISO-10303-21 wrapper with both planes',
        (tester) async {
      final call = await exportViaSheet(
        tester,
        scan: scan(),
        option: 'IFC 4x3 planes (.ifc)',
      );
      final path = (call['paths']! as List).first as String;
      expect(path, endsWith('.ifc'));
      expect((call['mimeTypes']! as List).first, 'application/x-step');

      final text = await readSharedText(tester, path);
      // STEP physical file: ISO-10303-21 header … DATA section … END tag.
      expect(text, startsWith('ISO-10303-21;'));
      expect(text, contains('FILE_DESCRIPTION'));
      expect(text, contains("FILE_SCHEMA(('IFC4X3_ADD2'));"));
      expect(text, contains('DATA;'));
      expect(text, contains('END-ISO-10303-21;'));
      expect(
        'IFCBUILDINGELEMENTPROXY'.allMatches(text).length,
        2,
        reason: 'one element per structural plane',
      );
    });
  });

  group('location is opt-in for E57 and IFC (same ask as the PDF report)', () {
    const e57 = 'E57 point cloud (.e57)';
    const ifc = 'IFC 4x3 planes (.ifc)';

    final ask = find.text('Include GPS location');

    /// The ask's OWN switch, scoped to the ask sheet: the viewer now carries
    /// its planar-completion switch in the body, which stays in the tree
    /// behind this modal sheet — an unscoped `find.byType(Switch)` would
    /// ambiguously match both.
    Finder askSwitch() => find.descendant(
          of: find.ancestor(
            of: find.text('Include GPS location'),
            matching: find.byType(SwitchListTile),
          ),
          matching: find.byType(Switch),
        );

    /// Waits for the share call after the ask was answered.
    Future<Map<String, dynamic>> settle(WidgetTester tester) async {
      await tester.runAsync(() async {
        var waited = 0;
        while (sharedCalls.isEmpty && waited < 400) {
          await tester.pump(const Duration(milliseconds: 50));
          await Future<void>.delayed(const Duration(milliseconds: 25));
          waited++;
        }
      });
      await tester.pumpAndSettle();
      expect(sharedCalls, isNotEmpty, reason: 'a file must be shared');
      return sharedCalls.first;
    }

    /// The shared file as text. latin1 on purpose: E57 is a binary container
    /// whose XML section is ASCII, so byte-preserving decoding shows it.
    String textOf(Map<String, dynamic> call) => latin1.decode(
          File((call['paths']! as List).first as String).readAsBytesSync(),
        );

    testWidgets('geotagged scan, E57: the ask appears with the switch OFF and '
        'the default export carries no position', (tester) async {
      var call = <String, dynamic>{};
      await exportViaSheet(
        tester,
        scan: scan(geo: geo),
        option: e57,
        afterTap: () async {
          expect(ask, findsOneWidget);
          expect(find.text('Export $e57'), findsOneWidget);
          expect(
            tester.widget<Switch>(askSwitch()).value,
            isFalse,
            reason: 'default OFF',
          );
          await tester.tap(find.text('Export file'));
          await tester.pumpAndSettle();
          call = await settle(tester);
        },
      );
      final text = textOf(call);
      expect(text, isNot(contains('coordinateMetadata')));
      expect(text, isNot(contains('48.8584')));
      expect(text, isNot(contains('2.2945')));
    });

    testWidgets('geotagged scan, E57, switch ON: coordinateMetadata carries '
        'the GPS origin', (tester) async {
      var call = <String, dynamic>{};
      await exportViaSheet(
        tester,
        scan: scan(geo: geo),
        option: e57,
        afterTap: () async {
          expect(ask, findsOneWidget);
          await tester.tap(askSwitch());
          await tester.pumpAndSettle();
          expect(tester.widget<Switch>(askSwitch()).value, isTrue);
          await tester.tap(find.text('Export file'));
          await tester.pumpAndSettle();
          call = await settle(tester);
        },
      );
      final text = textOf(call);
      expect(text, contains('coordinateMetadata'));
      expect(text, contains('lat=48.8584'));
    });

    testWidgets('geotagged scan, IFC: OFF → no IfcSite, ON → IfcSite',
        (tester) async {
      var call = <String, dynamic>{};
      await exportViaSheet(
        tester,
        scan: scan(geo: geo),
        option: ifc,
        afterTap: () async {
          expect(ask, findsOneWidget);
          expect(find.text('Export $ifc'), findsOneWidget);
          await tester.tap(find.text('Export file'));
          await tester.pumpAndSettle();
          call = await settle(tester);
        },
      );
      expect(textOf(call), isNot(contains('IFCSITE(')));

      sharedCalls.clear();
      await exportViaSheet(
        tester,
        scan: scan(geo: geo),
        option: ifc,
        afterTap: () async {
          expect(ask, findsOneWidget);
          await tester.tap(askSwitch());
          await tester.pumpAndSettle();
          await tester.tap(find.text('Export file'));
          await tester.pumpAndSettle();
          call = await settle(tester);
        },
      );
      expect(textOf(call), contains('IFCSITE('));
    });

    testWidgets('dismissing the ask exports nothing', (tester) async {
      await exportViaSheet(
        tester,
        scan: scan(geo: geo),
        option: e57,
        afterTap: () async {
          expect(ask, findsOneWidget);
          await tester.tap(find.byTooltip('Close'));
          await tester.pumpAndSettle();
          expect(ask, findsNothing);
          // Give a wrongful export the chance to surface.
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 300)),
          );
          await tester.pumpAndSettle();
          expect(
            sharedCalls,
            isEmpty,
            reason: 'a dismissed ask must not share a file',
          );
          // Leave the helper's wait loop immediately.
          sharedCalls.add(const {'dismissed': true});
        },
      );
    });

    testWidgets('a scan without a geotag is never asked (E57, IFC)',
        (tester) async {
      await exportViaSheet(
        tester,
        scan: scan(),
        option: e57,
        afterTap: () async => expect(ask, findsNothing),
      );
      await exportViaSheet(
        tester,
        scan: scan(),
        option: ifc,
        afterTap: () async => expect(ask, findsNothing),
      );
    });

    testWidgets('a geotagged scan is not asked for a format that carries no '
        'position (LAS, PTS, GLB)', (tester) async {
      await exportViaSheet(
        tester,
        scan: scan(geo: geo),
        option: 'LAS point cloud (.las)',
        afterTap: () async => expect(ask, findsNothing),
      );
      await exportViaSheet(
        tester,
        scan: scan(geo: geo),
        option: 'PTS point cloud (.pts)',
        afterTap: () async => expect(ask, findsNothing),
      );
      await exportViaSheet(
        tester,
        scan: scan(geo: geo),
        option: 'GLB (web, single file)',
        afterTap: () async => expect(ask, findsNothing),
      );
    });
  });

  group('formats that must NOT silently degrade', () {
    testWidgets(
        'USDZ fails TYPED on hosts without the native converter (and is '
        'never offered as a sheet row)', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: ViewerScreen(
            scan: scan(),
            ar: _StubAr(ArAvailability.supported),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Export'));
      await tester.tap(find.text('Export'));
      await tester.pumpAndSettle();
      expect(
        find.text('USDZ (Apple / AR)'),
        findsNothing,
        reason: 'USDZ needs the native plugin — not a sheet option',
      );

      Object? caught;
      await tester.runAsync(() async {
        try {
          await ExportService().writeToFile(scan(), ExportFormat.usdz);
        } on Object catch (e) {
          caught = e;
        }
      });
      expect(
        caught,
        isA<ExportException>(),
        reason: 'no silent garbage files — a typed, toastable error',
      );
      expect((caught! as ExportException).message, contains('native'));
    });
  });

  group('View in AR availability gate', () {
    testWidgets('supported → enabled, real-scale label', (tester) async {
      final stub = _StubAr(ArAvailability.supported);
      await tester.pumpWidget(
        MaterialApp(home: ViewerScreen(scan: scan(), ar: stub)),
      );
      await tester.pumpAndSettle();

      final button = tester.widget<OutlinedButton>(
        find.ancestor(
          of: find.text('View in AR — real scale'),
          matching: find.byWidgetPredicate((w) => w is OutlinedButton),
        ),
      );
      expect(button.onPressed, isNotNull);
      expect(find.byTooltip('Open in AR at real scale'), findsOneWidget);

      // And it actually calls through.
      await tester.tap(find.text('View in AR — real scale'));
      await tester.runAsync(() async {
        // the stub's viewInAR completes immediately
      });
      await tester.pumpAndSettle();
      expect(stub.viewCalls, hasLength(1));
    });

    testWidgets('platformUnsupported → disabled, reason in label + tooltip',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: ViewerScreen(
            scan: scan(),
            ar: _StubAr(ArAvailability.platformUnsupported),
          ),
        ),
      );
      await tester.pumpAndSettle();

      const label = 'View in AR — not supported on this platform';
      final button = tester.widget<OutlinedButton>(
        find.ancestor(
          of: find.text(label),
          matching: find.byWidgetPredicate((w) => w is OutlinedButton),
        ),
      );
      expect(button.onPressed, isNull);
      expect(
        find.byTooltip(
          'AR viewing isn’t available on this platform',
        ),
        findsOneWidget,
      );
    });

    testWidgets('ARCore missing (Android) → disabled with the install reason',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: ViewerScreen(
            scan: scan(),
            ar: _StubAr(ArAvailability.arCoreMissing),
          ),
        ),
      );
      await tester.pumpAndSettle();

      const label = 'View in AR — ARCore not installed on this device';
      final button = tester.widget<OutlinedButton>(
        find.ancestor(
          of: find.text(label),
          matching: find.byWidgetPredicate((w) => w is OutlinedButton),
        ),
      );
      expect(button.onPressed, isNull);
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is Tooltip && (w.message ?? '').contains('Google Play Services for AR'),
        ),
        findsOneWidget,
      );
    });

    testWidgets('no mesh → disabled, honest queued-mesh label', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: ViewerScreen(
            scan: scan(mesh: false),
            ar: _StubAr(ArAvailability.noMesh),
          ),
        ),
      );
      await tester.pumpAndSettle();

      const label = 'View in AR — needs mesh (queued)';
      final button = tester.widget<OutlinedButton>(
        find.ancestor(
          of: find.text(label),
          matching: find.byWidgetPredicate((w) => w is OutlinedButton),
        ),
      );
      expect(button.onPressed, isNull);
      expect(
        find.byTooltip(
          'AR preview needs a triangulated mesh — meshing is queued',
        ),
        findsOneWidget,
      );
    });

    testWidgets('unavailable → tapping does nothing (no AR call, no crash)',
        (tester) async {
      final stub = _StubAr(ArAvailability.deviceUnsupported);
      await tester.pumpWidget(
        MaterialApp(home: ViewerScreen(scan: scan(), ar: stub)),
      );
      await tester.pumpAndSettle();

      await tester.tap(
        find.text('View in AR — AR not supported on this device'),
        warnIfMissed: false,
      );
      await tester.pumpAndSettle();
      expect(stub.viewCalls, isEmpty);
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets(
        'the REAL service on a test host reports unsupported, '
        'so the button is disabled by default', (tester) async {
      // No AR plugin on the test host → the honest unsupported outcome
      // (the binding pins TargetPlatform.android; the capture plugin answers
      // MissingPluginException → unsupported), never "supported". The button
      // must not be tappable on a guess. The platform reply is delivered on
      // the real zone, so pump after a real-time window (not inside fake time).
      await tester.pumpWidget(MaterialApp(home: ViewerScreen(scan: scan())));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pumpAndSettle();

      final button = tester.widget<OutlinedButton>(
        find.ancestor(
          of: find.text('View in AR — AR not supported on this device'),
          matching: find.byWidgetPredicate((w) => w is OutlinedButton),
        ),
      );
      expect(button.onPressed, isNull);
    });
  });
}

/// A stub AR service: availability comes from the test, every call is recorded.
class _StubAr extends ArService {
  _StubAr(this.availability);
  final ArAvailability availability;
  final List<Scan> viewCalls = [];

  @override
  Future<ArAvailability> checkAvailability(Scan scan) async => availability;

  @override
  Future<bool> isSupported() async => availability.supported;

  @override
  Future<void> viewInAR(Scan scan) async {
    viewCalls.add(scan);
  }
}
