import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:structura/capture/capture_channel.dart' show MeshCodec;
import 'package:structura/mesh/regularize.dart';
import 'package:structura/mesh/straighten.dart';
import 'package:structura/model/scan.dart';
import 'package:structura/storage/scan_store.dart';
import 'package:structura/ui/viewer_screen.dart';

/// "Straighten walls" — the explicit, reversible room-straightening action.
///
/// Unit level: [straightenRoom] qualifies Room (or unlabelled) scans with ≥3
/// structural planes and a mesh, straightens the mesh against its planes,
/// keeps indices/colours and every raw provenance field, and records the
/// moved-vertex metrics in processMetricsJson — while non-qualifying scans
/// pass through as the SAME instance. Store level: the pre-straightening
/// state round-trips through the scan directory (`mesh.raw.stm1` +
/// `straighten.json`) byte-exactly. Widget level: the viewer's action is
/// enabled only for qualifying scans (honest disabled reasons otherwise),
/// reports "Straightened N points, max shift X cm", and Undo restores the
/// original mesh bytes.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // ── fixtures ──────────────────────────────────────────────────────────────

  const deg = math.pi / 180.0;

  double hash01(int i, int c) {
    final s = math.sin(i * 12.9898 + c * 78.233) * 43758.5453;
    return s - s.floorToDouble();
  }

  double noise(int i, int c) => 0.01 * (2 * hash01(i, c) - 1);

  /// Floor y=0, wall x=+1, wall z=+1 as 9×9-vertex grids (0.25 m steps over
  /// [-1, 1] / [0, 2]), each vertex ±1 cm of deterministic noise — enough
  /// vertices for every plane to clear the 50-inlier eligibility bar.
  MeshData roomMesh() {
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
    grid((_, __) => 1, (_, j) => j * step, (i, _) => -1 + i * step);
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

  ScanPlaneInfo plane(String type, List<double> c, List<double> n) =>
      ScanPlaneInfo(
        type: type,
        cx: c[0],
        cy: c[1],
        cz: c[2],
        nx: n[0],
        ny: n[1],
        nz: n[2],
        extentX: 2,
        extentZ: 2,
        polygonVertices: 0,
      );

  /// Floor tilted 2°, wall x=+1 recorded 2° out of vertical, wall z=+1 exact.
  List<ScanPlaneInfo> roomPlanes() {
    final s2 = math.sin(2 * deg), c2 = math.cos(2 * deg);
    return [
      plane('HORIZONTAL_UPWARD', [0, 0, 0], [s2, c2, 0]),
      plane('VERTICAL', [1, 1, 0], [-c2, s2, 0]),
      plane('VERTICAL', [0, 1, 1], [0, 0, 1]),
    ];
  }

  Scan qualifyingScan({
    ScanPreset? preset = ScanPreset.room,
    String id = 'straighten-1',
  }) =>
      Scan(
        id: id,
        createdAt: DateTime(2026, 1, 1),
        quality: CaptureQuality.lidar,
        name: 'Straighten probe',
        preset: preset,
        gravityAligned: true,
        mesh: roomMesh(),
        planes: roomPlanes(),
        loop: const ScanLoopInfo(closed: true, driftMeters: 0.05, pathMeters: 9),
        diagnosticsJson: '{"sessionStats": {"durationMs": 1000}}',
        recordingPath: '/data/recordings/x/frames.str1',
        processMetricsJson: '{"verticesBefore": 243, "verticesAfter": 243}',
      );

  group('straightenRoom (pure scan-level policy)', () {
    test('non-qualifying scans pass through as the SAME instance', () {
      // Object/outdoor presets never straighten.
      for (final preset in [ScanPreset.object, ScanPreset.outdoor]) {
        final scan = qualifyingScan(preset: preset);
        expect(straightenRoom(scan, RegularizeOptions()), same(scan));
      }
      // No preset: qualifies only with ≥3 planes.
      final unlabelled = qualifyingScan(preset: null);
      expect(
        straightenRoom(unlabelled, RegularizeOptions()),
        isNot(same(unlabelled)),
      );
      final fewPlanes = qualifyingScan(preset: null)
        ..planes = unlabelled.planes.sublist(0, 2);
      expect(straightenRoom(fewPlanes, RegularizeOptions()), same(fewPlanes));
      // Room preset but no planes / no mesh: nothing to straighten against.
      final noPlanes = qualifyingScan()..planes = const [];
      expect(straightenRoom(noPlanes, RegularizeOptions()), same(noPlanes));
      final noMesh = qualifyingScan()
        ..mesh = MeshData(positions: Float32List(0), indices: Uint32List(0));
      expect(straightenRoom(noMesh, RegularizeOptions()), same(noMesh));
    });

    test('a qualifying room scan is straightened against its planes', () {
      final scan = qualifyingScan();
      final result = straightenRoom(scan, RegularizeOptions());

      // The wall recorded 2° out of vertical becomes exactly vertical; the
      // wall heights and index/colour buffers are preserved.
      final wallFit = fitPlaneToPolygon(result.planes[1]);
      expect(wallFit.ny.abs(), lessThan(1e-12));
      expect(result.planes, hasLength(scan.planes.length));
      expect(result.mesh.indices.length, scan.mesh.indices.length);
      for (var i = 0; i < result.mesh.indices.length; i++) {
        expect(result.mesh.indices[i], scan.mesh.indices[i]);
      }
      expect(result.mesh.hasColors, isTrue);
      for (var i = 0; i < result.mesh.colors.length; i++) {
        expect(result.mesh.colors[i], scan.mesh.colors[i]);
      }
      var moved = 0;
      for (var v = 0; v < result.mesh.vertexCount; v++) {
        if (result.mesh.positions[v * 3] != scan.mesh.positions[v * 3] ||
            result.mesh.positions[v * 3 + 1] !=
                scan.mesh.positions[v * 3 + 1] ||
            result.mesh.positions[v * 3 + 2] !=
                scan.mesh.positions[v * 3 + 2]) {
          moved++;
        }
      }
      expect(moved, greaterThan(100), reason: 'walls snap onto the planes');

      // Raw provenance travels through untouched.
      expect(result.id, scan.id);
      expect(result.createdAt, scan.createdAt);
      expect(result.loop, same(scan.loop));
      expect(result.calibration, same(scan.calibration));
      expect(result.diagnosticsJson, scan.diagnosticsJson);
      expect(result.recordingPath, scan.recordingPath);
      expect(result.gravityAligned, scan.gravityAligned);
      expect(result.pointCloud, isNotNull);
      expect(result.pointCloud!.count, result.mesh.vertexCount);
    });

    test('the straightened scan records moved vertices and max shift', () {
      final scan = qualifyingScan();
      final result = straightenRoom(scan, RegularizeOptions());
      final metrics = straightenMetricsOf(result);
      expect(metrics, isNotNull);
      expect(metrics!.movedVertices, greaterThan(100));
      expect(metrics.maxDisplacementMeters, greaterThan(0));
      expect(metrics.maxDisplacementMeters, lessThanOrEqualTo(0.09));

      // The prior processing counts survive next to the straighten record.
      final decoded = jsonOf(result.processMetricsJson!);
      expect(decoded['verticesBefore'], 243);
      expect(decoded['straightened'], true);
      expect(decoded['straightenedVertices'], metrics.movedVertices);
      expect(
        decoded['straightenedMaxDisplacementMeters'],
        metrics.maxDisplacementMeters,
      );

      // Non-qualifying scans keep their metrics untouched.
      final object = qualifyingScan(preset: ScanPreset.object);
      expect(
        straightenMetricsOf(straightenRoom(object, RegularizeOptions())),
        isNull,
      );
    });

    test('the points-unchanged key: present for fused-voxels, absent else', () {
      // A `fused-voxels` scan keeps its plugin points verbatim (the snap is
      // non-rigid and mesh-only) — the metrics SAY so, and the metrics
      // reader surfaces the flag.
      final fused = qualifyingScan()
        ..pointCloudOrigin = PointCloudOrigin.fusedVoxels;
      final fusedResult = straightenRoom(fused, RegularizeOptions());
      expect(fusedResult.pointCloudOrigin, PointCloudOrigin.fusedVoxels);
      final decodedFused = jsonOf(fusedResult.processMetricsJson!);
      expect(decodedFused['straightenedPointsUnchanged'], true);
      expect(
        straightenMetricsOf(fusedResult)!.pointsUnchanged,
        isTrue,
      );

      // Every other scan re-derives its cloud from the straightened mesh:
      // no such key — today's metrics shape is unchanged (M1).
      final plain = qualifyingScan()
        ..pointCloudOrigin = PointCloudOrigin.processedMesh;
      final plainResult = straightenRoom(plain, RegularizeOptions());
      final decodedPlain = jsonOf(plainResult.processMetricsJson!);
      expect(decodedPlain.containsKey('straightenedPointsUnchanged'), isFalse);
      expect(straightenMetricsOf(plainResult)!.pointsUnchanged, isFalse);
    });

    test('a corrupt prior metrics JSON never throws', () {
      final scan = qualifyingScan()..processMetricsJson = '{broken';
      final result = straightenRoom(scan, RegularizeOptions());
      final decoded = jsonOf(result.processMetricsJson!);
      expect(decoded['straightened'], true);
      expect(decoded.containsKey('verticesBefore'), isFalse);
    });

    test('without gravity alignment nothing is forced vertical', () {
      final scan = qualifyingScan()..gravityAligned = false;
      final result = straightenRoom(scan, RegularizeOptions());
      // Squareness is relative and still applies, but the 2° wall lean is
      // kept — there is no gravity to define "vertical".
      final wallFit = fitPlaneToPolygon(result.planes[1]);
      expect(wallFit.ny, closeTo(math.sin(2 * deg), 1e-9));
    });

    test('the input scan is never mutated (non-destructive)', () {
      final scan = qualifyingScan();
      final before = Float32List.fromList(scan.mesh.positions);
      final planesBefore =
          scan.planes.map((p) => p.toJson().toString()).toList();
      straightenRoom(scan, RegularizeOptions());
      for (var i = 0; i < before.length; i++) {
        expect(scan.mesh.positions[i], before[i]);
      }
      expect(
        scan.planes.map((p) => p.toJson().toString()).toList(),
        planesBefore,
      );
    });
  });

  group('straighten backup round-trip (ScanStore)', () {
    late Directory tmp;
    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('structura-straighten');
      ScanStore.setOverrideRoot(tmp);
    });
    tearDown(() async {
      ScanStore.setOverrideRoot(null);
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    test('save → has → load → delete restores the pre-straightening state',
        () async {
      final scan = qualifyingScan();
      await ScanStore.save(scan);
      expect(await ScanStore.hasStraightenBackup(scan.id), isFalse);
      expect(await ScanStore.loadStraightenBackup(scan.id), isNull);

      final preMesh = scan.mesh;
      final prePlanes = List.of(scan.planes);
      await ScanStore.saveStraightenBackup(
        scan,
        planes: prePlanes,
        processMetricsJson: scan.processMetricsJson,
      );
      expect(await ScanStore.hasStraightenBackup(scan.id), isTrue);

      final backup = await ScanStore.loadStraightenBackup(scan.id);
      expect(backup, isNotNull);
      // The restored mesh encodes to the EXACT original STM1 bytes.
      expect(
        MeshCodec.encodeMesh(backup!.mesh),
        MeshCodec.encodeMesh(preMesh),
      );
      expect(backup.planes, hasLength(prePlanes.length));
      for (var i = 0; i < backup.planes.length; i++) {
        expect(
          backup.planes[i].toJson().toString(),
          prePlanes[i].toJson().toString(),
        );
      }
      // The metrics JSON round-trips through decode/encode (whitespace is
      // normalized) — the VALUES survive.
      expect(
        jsonOf(backup.processMetricsJson!),
        jsonOf(scan.processMetricsJson!),
      );

      await ScanStore.deleteStraightenBackup(scan.id);
      expect(await ScanStore.hasStraightenBackup(scan.id), isFalse);
      expect(await ScanStore.loadStraightenBackup(scan.id), isNull);
    });

    test('an unsaved (simulated) scan has no directory to back up into',
        () async {
      final scan = qualifyingScan(id: 'sim-123');
      // No ScanStore.save: the in-memory backup is the whole story.
      await ScanStore.saveStraightenBackup(
        scan,
        planes: scan.planes,
        processMetricsJson: scan.processMetricsJson,
      );
      expect(await ScanStore.hasStraightenBackup(scan.id), isFalse);
    });
  });

  group('viewer "Straighten walls" action', () {
    late Directory tmp;
    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('structura-straighten-ui');
      ScanStore.setOverrideRoot(tmp);
    });
    tearDown(() async {
      ScanStore.setOverrideRoot(null);
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    Future<Scan> pumpSavedScan(
      WidgetTester tester,
      Scan scan,
    ) async {
      await tester.runAsync(() => ScanStore.save(scan));
      await tester.pumpWidget(MaterialApp(home: ViewerScreen(scan: scan)));
      await tester.pumpAndSettle();
      return scan;
    }

    OutlinedButton straightenButton(WidgetTester tester) =>
        tester.widget<OutlinedButton>(
          find.ancestor(
            of: find.text('Straighten walls'),
            matching: find.byWidgetPredicate((w) => w is OutlinedButton),
          ),
        );

    testWidgets('qualifying scan: enabled, straightens, reports the shift',
        (tester) async {
      final scan = await pumpSavedScan(tester, qualifyingScan());
      final originalBytes = MeshCodec.encodeMesh(scan.mesh);

      expect(straightenButton(tester).onPressed, isNotNull);

      await tester.runAsync(() async {
        await tester.ensureVisible(find.text('Straighten walls'));
        await tester.tap(find.text('Straighten walls'));
        var waited = 0;
        while (find.textContaining('Straightened').evaluate().isEmpty &&
            waited < 200) {
          await tester.pump(const Duration(milliseconds: 50));
          await Future<void>.delayed(const Duration(milliseconds: 25));
          waited++;
        }
      });
      await tester.pumpAndSettle();

      // One-line measured result.
      expect(
        find.textContaining(
          RegExp('Straightened \\d+ points, max shift \\d+\\.\\d cm'),
        ),
        findsOneWidget,
      );
      // The mesh actually changed, and the saved scan was replaced.
      expect(
        MeshCodec.encodeMesh(scan.mesh),
        isNot(originalBytes),
      );
      await tester.runAsync(() async {
        final reloaded = await ScanStore.load(scan.id);
        expect(
          MeshCodec.encodeMesh(reloaded.mesh),
          MeshCodec.encodeMesh(scan.mesh),
        );
        // A backup exists → the action offers Undo.
        expect(await ScanStore.hasStraightenBackup(scan.id), isTrue);
      });
      expect(find.text('Undo straighten'), findsOneWidget);
    });

    testWidgets('fused-voxels scan: the result says the points were left as '
        'captured', (tester) async {
      // The scan qualifies (mesh + gravity + ≥3 planes) but its points are
      // the scan itself: the snap straightens only the by-product mesh.
      final fused = await pumpSavedScan(
        tester,
        qualifyingScan(id: 'straighten-fv')
          ..pointCloudOrigin = PointCloudOrigin.fusedVoxels,
      );
      await tester.runAsync(() async {
        await tester.ensureVisible(find.text('Straighten walls'));
        await tester.tap(find.text('Straighten walls'));
        var waited = 0;
        while (find.textContaining('Straightened').evaluate().isEmpty &&
            waited < 200) {
          await tester.pump(const Duration(milliseconds: 50));
          await Future<void>.delayed(const Duration(milliseconds: 25));
          waited++;
        }
      });
      await tester.pumpAndSettle();

      expect(
        find.textContaining(straightenPointsUnchangedSentence),
        findsOneWidget,
        reason: 'a fused-voxels scan states that its points were kept',
      );
      // The points themselves travelled through untouched.
      expect(fused.pointCloudOrigin, PointCloudOrigin.fusedVoxels);
    });

    testWidgets('processed-mesh scan: the result carries no points sentence',
        (tester) async {
      // A processed-mesh scan re-derives its cloud from the straightened
      // mesh — the result reports the shift and nothing about points.
      final plain = await pumpSavedScan(
        tester,
        qualifyingScan(id: 'straighten-pm')
          ..pointCloudOrigin = PointCloudOrigin.processedMesh,
      );
      await tester.runAsync(() async {
        await tester.ensureVisible(find.text('Straighten walls'));
        await tester.tap(find.text('Straighten walls'));
        var waited = 0;
        while (find.textContaining('Straightened').evaluate().isEmpty &&
            waited < 200) {
          await tester.pump(const Duration(milliseconds: 50));
          await Future<void>.delayed(const Duration(milliseconds: 25));
          waited++;
        }
      });
      await tester.pumpAndSettle();

      expect(
        find.textContaining(RegExp('Straightened \\d+ points')),
        findsOneWidget,
      );
      expect(
        find.textContaining(straightenPointsUnchangedSentence),
        findsNothing,
        reason: 'only a fused-voxels scan carries the points sentence',
      );
      expect(plain.pointCloudOrigin, PointCloudOrigin.processedMesh);
    });

    testWidgets('undo restores the original mesh bytes and clears the backup',
        (tester) async {
      final scan = await pumpSavedScan(tester, qualifyingScan());
      final originalBytes = MeshCodec.encodeMesh(scan.mesh);

      await tester.runAsync(() async {
        await tester.ensureVisible(find.text('Straighten walls'));
        await tester.tap(find.text('Straighten walls'));
        var waited = 0;
        while (find.textContaining('Straightened').evaluate().isEmpty &&
            waited < 200) {
          await tester.pump(const Duration(milliseconds: 50));
          await Future<void>.delayed(const Duration(milliseconds: 25));
          waited++;
        }
      });
      await tester.pumpAndSettle();

      await tester.runAsync(() async {
        await tester.ensureVisible(find.text('Undo straighten'));
        await tester.tap(find.text('Undo straighten'));
        var waited = 0;
        while (find.textContaining('Straighten undone').evaluate().isEmpty &&
            waited < 200) {
          await tester.pump(const Duration(milliseconds: 50));
          await Future<void>.delayed(const Duration(milliseconds: 25));
          waited++;
        }
      });
      await tester.pumpAndSettle();

      expect(
        find.textContaining('Straighten undone'),
        findsOneWidget,
      );
      // Byte-exact restoration, on screen AND on disk.
      expect(MeshCodec.encodeMesh(scan.mesh), originalBytes);
      await tester.runAsync(() async {
        final reloaded = await ScanStore.load(scan.id);
        expect(MeshCodec.encodeMesh(reloaded.mesh), originalBytes);
        expect(await ScanStore.hasStraightenBackup(scan.id), isFalse);
      });
      // The action is "Straighten walls" again.
      expect(find.text('Straighten walls'), findsOneWidget);
    });

    testWidgets('not gravity-aligned: disabled with the honest reason',
        (tester) async {
      final scan = qualifyingScan()..gravityAligned = false;
      await pumpSavedScan(tester, scan);
      expect(straightenButton(tester).onPressed, isNull);
      expect(find.byTooltip('Needs gravity-aligned scan'), findsOneWidget);
      expect(find.text('Undo straighten'), findsNothing);
    });

    testWidgets('non-room preset: disabled with the honest reason',
        (tester) async {
      await pumpSavedScan(tester, qualifyingScan(preset: ScanPreset.object));
      expect(straightenButton(tester).onPressed, isNull);
      expect(find.byTooltip('Room scans only'), findsOneWidget);
    });

    testWidgets('too few planes: disabled with the honest reason',
        (tester) async {
      await pumpSavedScan(
        tester,
        qualifyingScan(preset: ScanPreset.room)
          ..planes = roomPlanes().sublist(0, 2),
      );
      expect(straightenButton(tester).onPressed, isNull);
      expect(
        find.byTooltip('Needs at least 3 structural planes'),
        findsOneWidget,
      );
    });

    testWidgets('points-only scan: disabled with the honest reason',
        (tester) async {
      final scan = qualifyingScan()
        ..mesh = MeshData(positions: Float32List(0), indices: Uint32List(0));
      await pumpSavedScan(tester, scan);
      expect(straightenButton(tester).onPressed, isNull);
      expect(find.byTooltip('Needs a mesh'), findsOneWidget);
    });

    testWidgets(
        'an unlabelled (null-preset) scan with ≥3 planes qualifies',
        (tester) async {
      await pumpSavedScan(tester, qualifyingScan(preset: null));
      expect(straightenButton(tester).onPressed, isNotNull);
    });
  });
}

Map<String, dynamic> jsonOf(String raw) =>
    (jsonDecode(raw) as Map).cast<String, dynamic>();
