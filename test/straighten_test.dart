import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:structura/capture/capture_channel.dart' show MeshCodec;
import 'package:structura/export/exporters.dart' show MeshExporters;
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

  /// The qualifying room as a `fused-voxels` capture: the cloud carries its
  /// OWN positions buffer (a copy of [positions] — never the mesh's) plus
  /// the per-point arrays the plugin produces (CONTRACT v2 sections 1–2).
  Scan fusedScan({
    required List<double> positions,
    Uint8List? colors,
    Float32List? confidence,
    Uint32List? sampleCount,
    Uint8List? pointClass,
    String id = 'straighten-fused',
  }) =>
      Scan(
        id: id,
        createdAt: DateTime(2026, 1, 1),
        quality: CaptureQuality.lidar,
        name: 'Fused probe',
        preset: ScanPreset.room,
        gravityAligned: true,
        mesh: roomMesh(),
        planes: roomPlanes(),
        loop: const ScanLoopInfo(closed: true, driftMeters: 0.05, pathMeters: 9),
        pointCloudOrigin: PointCloudOrigin.fusedVoxels,
        pointCloud: PointCloud(
          positions: Float32List.fromList(positions),
          colors: colors,
          confidence: confidence,
          sampleCount: sampleCount,
          pointClass: pointClass,
        ),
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

    test('a fused-voxels scan\'s points follow the snap: a point at the '
        'position of a snapped mesh vertex lands exactly where the vertex '
        'lands', () {
      // The cloud carries a COPY of every mesh vertex position (its own
      // buffer, as a plugin produces) plus one far-away point (kept — the
      // next test). The pass must move the copies with the vertices, under
      // the SAME per-position rule: bit-for-bit the same landing spots.
      final vertexPositions = roomMesh().positions;
      final scan = fusedScan(
        positions: [...vertexPositions, 5, 5, 5],
      );
      final result = straightenRoom(scan, RegularizeOptions());
      final out = result.pointCloud!.positions;
      final meshOut = result.mesh.positions;
      // The fixture IS 2° out of vertical: the mesh really moved.
      expect(
        straightenMetricsOf(result)!.movedVertices,
        greaterThan(0),
      );
      expect(out.length, meshOut.length + 3);
      for (var v = 0; v < meshOut.length; v++) {
        expect(out[v], meshOut[v],
            reason: 'cloud point $v started at mesh vertex $v\'s position '
                'and must land EXACTLY where the vertex lands',);
      }
    });

    test('a point farther than snapDistance from every eligible plane is '
        'kept verbatim', () {
      // (5, 5, 5) is ≥ 4 m from every plane of the 2 m room — far outside
      // the 0.03 m snap band and every footprint.
      final scan = fusedScan(positions: [5, 5, 5]);
      final result = straightenRoom(scan, RegularizeOptions());
      expect(result.pointCloud!.positions, [5, 5, 5]);
      final metrics = straightenMetricsOf(result)!;
      expect(metrics.straightenedPoints, 0);
      expect(metrics.straightenedPointsMaxDisplacementMeters, 0.0);
    });

    test('colours, confidence, sampleCount, pointClass and origin ride '
        'through unchanged', () {
      final n = roomMesh().vertexCount;
      final colors = Uint8List.fromList(
          List.generate((n + 1) * 4, (i) => (i * 7) % 256),);
      final confidence =
          Float32List.fromList(List.generate(n + 1, (i) => i / (n + 1)));
      final sampleCount =
          Uint32List.fromList(List.generate(n + 1, (i) => i * 3));
      final pointClass = Uint8List.fromList(
          List.generate(n + 1, (i) => i % 2 == 0 ? 0 : 32),);
      final scan = fusedScan(
        positions: [...roomMesh().positions, 5, 5, 5],
        colors: colors,
        confidence: confidence,
        sampleCount: sampleCount,
        pointClass: pointClass,
      );
      final result = straightenRoom(scan, RegularizeOptions());
      final cloud = result.pointCloud!;
      expect(result.pointCloudOrigin, PointCloudOrigin.fusedVoxels);
      expect(cloud.colors, colors);
      expect(cloud.confidence, confidence);
      expect(cloud.sampleCount, sampleCount);
      expect(cloud.pointClass, pointClass);
      // The SAME instances: the pass must never rebuild the arrays.
      expect(identical(cloud.colors, colors), isTrue);
      expect(identical(cloud.confidence, confidence), isTrue);
      expect(identical(cloud.sampleCount, sampleCount), isTrue);
      expect(identical(cloud.pointClass, pointClass), isTrue);
    });

    test('the point metrics: present for fused-voxels, absent — with '
        'today\'s bytes — for every other scan', () {
      // A `fused-voxels` scan: both keys with real counts, and #57's stale
      // key gone.
      final fusedResult = straightenRoom(
        fusedScan(positions: [...roomMesh().positions]),
        RegularizeOptions(),
      );
      final decodedFused = jsonOf(fusedResult.processMetricsJson!);
      final metrics = straightenMetricsOf(fusedResult)!;
      expect(decodedFused['straightenedPoints'], greaterThan(0));
      expect(decodedFused['straightenedPoints'], metrics.straightenedPoints);
      expect(decodedFused['straightenedPointsMaxDisplacement'], isA<num>());
      expect(decodedFused.containsKey('straightenedPointsUnchanged'), isFalse,
          reason: '#57\'s stale key must not survive the new pass',);
      expect(metrics.straightenedPoints, isNotNull);
      expect(metrics.straightenedPointsMaxDisplacementMeters, isNotNull);

      // A `processedMesh` scan: NO point keys — and its cloud is re-derived
      // from the mesh (the wild cloud below must be neither carried nor
      // snapped), mesh and metrics byte-identical to a run of the same
      // input through the pass without extra positions (the old path; the
      // cross-run digest in dart2/LOG.md pins this against #57's build).
      final plain = qualifyingScan()
        ..pointCloudOrigin = PointCloudOrigin.processedMesh
        ..pointCloud = PointCloud(positions: Float32List.fromList([99, 99, 99]));
      final plainResult = straightenRoom(plain, RegularizeOptions());
      final decodedPlain = jsonOf(plainResult.processMetricsJson!);
      expect(decodedPlain.containsKey('straightenedPoints'), isFalse);
      expect(decodedPlain.containsKey('straightenedPointsMaxDisplacement'),
          isFalse,);
      expect(decodedPlain.containsKey('straightenedPointsUnchanged'), isFalse);
      expect(straightenMetricsOf(plainResult)!.straightenedPoints, isNull);
      // The cloud IS the straightened mesh's vertices (shared buffer).
      expect(plainResult.pointCloud!.positions.length,
          plainResult.mesh.positions.length,);
      expect(
        identical(plainResult.pointCloud!.positions,
            plainResult.mesh.positions,),
        isTrue,
        reason: 'cloudFromMesh shares the mesh positions buffer',
      );
      // …and equal to the bare regularizeRoom run (no extra positions).
      final bare = regularizeRoom(
        plain.mesh,
        plain.planes,
        RegularizeOptions()..gravityAligned = true,
      );
      expect(plainResult.mesh.positions.length, bare.mesh.positions.length);
      for (var i = 0; i < bare.mesh.positions.length; i++) {
        expect(plainResult.mesh.positions[i], bare.mesh.positions[i]);
      }
      expect(decodedPlain['straightenedVertices'], bare.movedVertices);
      expect(decodedPlain['straightenedMaxDisplacementMeters'],
          bare.maxDisplacementMeters,);
    });

    test('a straightened fused-voxels scan exports the same classes and '
        'sample counts as before the pass', () {
      final n = roomMesh().vertexCount;
      final before = fusedScan(
        positions: [...roomMesh().positions, 5, 5, 5],
        sampleCount: Uint32List.fromList(List.generate(n + 1, (i) => 100 + i)),
        pointClass: Uint8List.fromList(
            List.generate(n + 1, (i) => i % 3 == 0 ? 32 : 0),),
      );
      final after = straightenRoom(before, RegularizeOptions());
      // The PLY cloud export carries sample_count (uint32) and
      // classification (uchar) per point — here with no colours and no
      // confidence, the body stride is 12 + 4 + 1 = 17 bytes.
      Uint8List plyOf(Scan s) => MeshExporters.encodePlyCloud(
            s.pointCloud!,
            origin: PointCloudOrigin.fusedVoxels,
          );
      // Byte offset where the binary body starts (after 'end_header\n').
      int bodyStart(Uint8List ply) {
        const marker = [0x65, 0x6e, 0x64, 0x5f, 0x68, 0x65, 0x61, 0x64,
          0x65, 0x72, 0x0a,]; // 'end_header\n'
        outer:
        for (var i = 0; i + marker.length <= ply.length; i++) {
          for (var j = 0; j < marker.length; j++) {
            if (ply[i + j] != marker[j]) continue outer;
          }
          return i + marker.length;
        }
        fail('the PLY export has no end_header');
      }
      Uint32List samplesOf(Uint8List ply) {
        final start = bodyStart(ply);
        final out = Uint32List(n + 1);
        for (var i = 0; i <= n; i++) {
          final bd = ByteData.sublistView(ply, start + i * 17 + 12);
          out[i] = bd.getUint32(0, Endian.little);
        }
        return out;
      }
      Uint8List classesOf(Uint8List ply) {
        final start = bodyStart(ply);
        final out = Uint8List(n + 1);
        for (var i = 0; i <= n; i++) {
          out[i] = ply[start + i * 17 + 16];
        }
        return out;
      }
      expect(classesOf(plyOf(after)), classesOf(plyOf(before)));
      expect(samplesOf(plyOf(after)), samplesOf(plyOf(before)));
      // Sanity: the fixtures really carry classes the export must preserve.
      expect(classesOf(plyOf(before)), before.pointCloud!.pointClass);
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

    test('a fused-voxels backup archives the cloud as a third file; the '
        'load restores every array; the delete removes the file', () async {
      final n = roomMesh().vertexCount;
      final List<double> positions = [...roomMesh().positions, 5, 5, 5];
      final colors = Uint8List.fromList(
          List.generate((n + 1) * 4, (i) => (i * 7) % 256),);
      final confidence =
          Float32List.fromList(List.generate(n + 1, (i) => i / (n + 1)));
      final sampleCount =
          Uint32List.fromList(List.generate(n + 1, (i) => i * 3));
      final pointClass = Uint8List.fromList(
          List.generate(n + 1, (i) => i % 2 == 0 ? 0 : 32),);
      final scan = fusedScan(
        id: 'straighten-fv-store',
        positions: positions,
        colors: colors,
        confidence: confidence,
        sampleCount: sampleCount,
        pointClass: pointClass,
      );
      await ScanStore.save(scan);
      final preCloud = scan.pointCloud!;

      await ScanStore.saveStraightenBackup(
        scan,
        planes: List.of(scan.planes),
        processMetricsJson: scan.processMetricsJson,
      );
      // The third file sits beside mesh.raw.stm1 + straighten.json and
      // carries the cloud in the SAME codec as the scan's own cloud.stc1.
      final cloudFile =
          File('${(await ScanStore.root()).path}/${scan.id}/cloud.raw.stc1');
      expect(await cloudFile.exists(), isTrue,
          reason: 'a fused-voxels backup must archive the cloud',);
      expect(
        await cloudFile.length(),
        MeshCodec.encodeCloud(preCloud).length,
        reason: 'the backup cloud costs the STC1 bytes of the cloud itself',
      );

      final backup = await ScanStore.loadStraightenBackup(scan.id);
      expect(backup, isNotNull);
      final restored = backup!.cloud;
      expect(restored, isNotNull,
          reason: 'the archived cloud must come back with the mesh',);
      expect(restored!.positions.length, preCloud.positions.length);
      for (var i = 0; i < preCloud.positions.length; i++) {
        expect(restored.positions[i], preCloud.positions[i],
            reason: 'position float $i must be exactly the original value',);
      }
      expect(restored.count, preCloud.count);
      expect(restored.colors, colors);
      expect(restored.confidence, confidence);
      expect(restored.sampleCount, sampleCount);
      expect(restored.pointClass, pointClass);

      await ScanStore.deleteStraightenBackup(scan.id);
      expect(await cloudFile.exists(), isFalse,
          reason: 'deleteStraightenBackup removes the cloud file too',);
      expect(await ScanStore.loadStraightenBackup(scan.id), isNull);
    });

    test('a backup of a scan of ANOTHER origin holds no cloud', () async {
      final scan = qualifyingScan(id: 'straighten-pm-store')
        ..pointCloudOrigin = PointCloudOrigin.processedMesh;
      await ScanStore.save(scan);
      await ScanStore.saveStraightenBackup(
        scan,
        planes: List.of(scan.planes),
        processMetricsJson: scan.processMetricsJson,
      );
      final cloudFile =
          File('${(await ScanStore.root()).path}/${scan.id}/cloud.raw.stc1');
      expect(await cloudFile.exists(), isFalse,
          reason: 'only a fused-voxels scan has points to archive — every '
              'other origin re-derives its cloud from the restored mesh',);
      final backup = await ScanStore.loadStraightenBackup(scan.id);
      expect(backup, isNotNull);
      expect(backup!.cloud, isNull);
    });

    test('a backup WITHOUT the cloud file (written by an older version) '
        'loads exactly as before — no cloud, not an error', () async {
      final scan = fusedScan(
          id: 'straighten-fv-old', positions: [...roomMesh().positions],);
      await ScanStore.save(scan);
      await ScanStore.saveStraightenBackup(
        scan,
        planes: List.of(scan.planes),
        processMetricsJson: scan.processMetricsJson,
      );
      // Simulate the older format: only mesh.raw.stm1 + straighten.json.
      final cloudFile =
          File('${(await ScanStore.root()).path}/${scan.id}/cloud.raw.stc1');
      await cloudFile.delete();
      final backup = await ScanStore.loadStraightenBackup(scan.id);
      expect(backup, isNotNull);
      expect(backup!.cloud, isNull,
          reason: 'an old backup loads exactly as before this change',);
      expect(backup.mesh.positions.length, roomMesh().positions.length);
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

    testWidgets('fused-voxels scan: straightens like any other — today\'s '
        'result toast (its "N points" are mesh vertices)', (tester) async {
      // The scan qualifies (mesh + gravity + ≥3 planes) and its points ARE
      // the scan: they follow the snap now, so the result toast is the same
      // for every origin — vertex count and shift, nothing about points.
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
        find.textContaining(RegExp('Straightened \\d+ points')),
        findsOneWidget,
        reason: 'the result toast is today\'s for every origin — vertex '
            'count and shift, nothing about points',
      );
      // The points themselves follow the straightened mesh (see the unit
      // tests above); the scan keeps its origin statement.
      expect(fused.pointCloudOrigin, PointCloudOrigin.fusedVoxels);
    });

    testWidgets('processed-mesh scan: the same result toast, nothing about '
        'points', (tester) async {
      // A processed-mesh scan re-derives its cloud from the straightened
      // mesh — the result reports the shift and nothing about points (the
      // #57 sentence is gone for every origin).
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

    testWidgets('fused-voxels scan: undo gives the ORIGINAL points back',
        (tester) async {
      // Since E-2 the straighten snaps a fused-voxels scan's plugin points;
      // the undo must therefore give the backed-up cloud back — every
      // position exactly as it was, the per-point arrays with it, the
      // origin still fusedVoxels.
      final n = roomMesh().vertexCount;
      final prePositions = Float32List.fromList(
        [...roomMesh().positions, 5, 5, 5],
      );
      final preColors = Uint8List.fromList(
          List.generate((n + 1) * 4, (i) => (i * 7) % 256),);
      final preConfidence =
          Float32List.fromList(List.generate(n + 1, (i) => i / (n + 1)));
      final preSamples =
          Uint32List.fromList(List.generate(n + 1, (i) => i * 3));
      final preClass = Uint8List.fromList(
          List.generate(n + 1, (i) => i % 2 == 0 ? 0 : 32),);
      final scan = await pumpSavedScan(
        tester,
        fusedScan(
          id: 'straighten-fv-undo',
          positions: [...prePositions],
          colors: preColors,
          confidence: preConfidence,
          sampleCount: preSamples,
          pointClass: preClass,
        ),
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

      // The snap really moved the points, so the restore below is tested
      // against a genuinely straightened state.
      var movedPoints = 0;
      final snapped = scan.pointCloud!.positions;
      expect(snapped.length, prePositions.length);
      for (var i = 0; i < prePositions.length; i++) {
        if (snapped[i] != prePositions[i]) movedPoints++;
      }
      expect(movedPoints, greaterThan(0),
          reason: 'the straighten must have snapped points for the undo to '
              'have something to restore',);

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

      // On screen: the exact original positions, arrays and origin.
      final cloud = scan.pointCloud!;
      expect(cloud.positions.length, prePositions.length);
      for (var i = 0; i < prePositions.length; i++) {
        expect(cloud.positions[i], prePositions[i],
            reason: 'position float $i must be exactly the pre-straighten '
                'value after the undo',);
      }
      expect(cloud.colors, preColors);
      expect(cloud.confidence, preConfidence);
      expect(cloud.sampleCount, preSamples);
      expect(cloud.pointClass, preClass);
      expect(scan.pointCloudOrigin, PointCloudOrigin.fusedVoxels);
      // On disk: the saved scan holds the restored cloud and no backup.
      await tester.runAsync(() async {
        final reloaded = await ScanStore.load(scan.id);
        final rc = reloaded.pointCloud!;
        expect(rc.positions.length, prePositions.length);
        for (var i = 0; i < prePositions.length; i++) {
          expect(rc.positions[i], prePositions[i]);
        }
        expect(rc.colors, preColors);
        expect(rc.pointClass, preClass);
        expect(reloaded.pointCloudOrigin, PointCloudOrigin.fusedVoxels);
        expect(await ScanStore.hasStraightenBackup(scan.id), isFalse);
      });
    });

    testWidgets('processed-mesh scan: undo keeps today\'s behaviour — the '
        'cloud is re-derived from the RESTORED mesh', (tester) async {
      // A scan of another origin has nothing to restore: its cloud is a
      // by-product of the mesh, so the undo re-derives it from the
      // restored mesh (never the straightened one).
      final mesh = roomMesh();
      final prePositions = Float32List.fromList(mesh.positions);
      final scan = qualifyingScan(id: 'straighten-pm-undo')
        ..pointCloudOrigin = PointCloudOrigin.processedMesh
        ..pointCloud = PointCloud(
          positions: prePositions,
          colors: mesh.colors,
        );
      await pumpSavedScan(tester, scan);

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

      expect(scan.pointCloudOrigin, PointCloudOrigin.processedMesh);
      expect(scan.pointCloud!.positions.length, prePositions.length);
      for (var i = 0; i < prePositions.length; i++) {
        expect(scan.pointCloud!.positions[i], prePositions[i],
            reason: 'the undo must re-derive the cloud from the restored '
                '(pre-straighten) mesh',);
      }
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
