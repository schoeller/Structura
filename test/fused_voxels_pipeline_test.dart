import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:structura/capture/capture_channel.dart' show MeshCodec;
import 'package:structura/mesh/regularize.dart';
import 'package:structura/mesh/scan_processor.dart';
import 'package:structura/mesh/straighten.dart';
import 'package:structura/model/scan.dart';
import 'package:structura/storage/scan_store.dart';

/// "Points are the scan" (CONTRACT v2 section 1, item D-1c): a scan the
/// plugin handed over with `pointCloudOrigin: 'fused-voxels'` keeps its
/// fused voxel points — arrays and origin statement — through post-capture
/// processing and straightening, because both passes rewrite the BY-PRODUCT
/// mesh per-vertex (non-rigid): there is no single transform the points
/// could follow. Every other scan is processed exactly as today: the saved
/// cloud is re-derived from the processed mesh and the statement says so.
/// Storage is covered too: a fused-voxels scan with all four arrays round
/// trips the scan directory (the STC1 blob of D-1a carries the sections).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const deg = math.pi / 180.0;

  double hash01(int i, int c) {
    final s = math.sin(i * 12.9898 + c * 78.233) * 43758.5453;
    return s - s.floorToDouble();
  }

  double noise(int i, int c) => 0.01 * (2 * hash01(i, c) - 1);

  /// Floor y=0, wall x=+1, wall z=+1 as 9×9-vertex grids (0.25 m steps over
  /// [-1, 1] / [0, 2]), each vertex ±1 cm of deterministic noise — the same
  /// qualifying room fixture straighten_test.dart straightens.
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
      var n = 0;
      for (var i = 0; i <= steps; i++) {
        for (var j = 0; j <= steps; j++) {
          base
            ..add(x(i, j) + noise(n, 1))
            ..add(y(i, j) + noise(n, 2))
            ..add(z(i, j) + noise(n, 3));
          n++;
        }
      }
      for (var i = 0; i < steps; i++) {
        for (var j = 0; j < steps; j++) {
          final a = start + i * (steps + 1) + j;
          idx.addAll([a, a + steps + 1, a + 1, a + 1, a + steps + 1, a]);
        }
      }
    }

    grid((i, j) => -1 + j * step, (i, j) => 0.0, (i, j) => -1 + i * step);
    grid((i, j) => 1.0, (i, j) => j * step, (i, j) => -1 + i * step);
    grid((i, j) => -1 + j * step, (i, j) => i * step, (i, j) => 1.0);
    return MeshData(
      positions: Float32List.fromList(base),
      indices: Uint32List.fromList(idx),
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

  /// A fused-voxels scan with the full array set the plugin would hand over.
  Scan fusedVoxelsScan({String id = 'fv-pipeline-1'}) {
    final count = roomMesh().vertexCount;
    return Scan(
      id: id,
      createdAt: DateTime(2026, 1, 1),
      quality: CaptureQuality.depthFromMotion,
      name: 'Fused voxels probe',
      preset: ScanPreset.room,
      gravityAligned: true,
      mesh: roomMesh(),
      pointCloudOrigin: PointCloudOrigin.fusedVoxels,
      pointCloud: PointCloud(
        positions: roomMesh().positions, // voxel means: one per mesh vertex
        colors: Uint8List.fromList(
          List.generate(count * 4, (i) => (i * 7 + 3) % 256),
        ),
        confidence: Float32List.fromList(
          List.generate(count, (i) => 0.5 + (i % 50) / 100),
        ),
        sampleCount: Uint32List.fromList(
          List.generate(count, (i) => (i % 17) + 1),
        ),
        pointClass: Uint8List.fromList(
          List.generate(count, (i) => i % 3 == 0 ? 2 : 32),
        ),
      ),
      planes: roomPlanes(),
      loop: const ScanLoopInfo(closed: true, driftMeters: 0.05, pathMeters: 9),
    );
  }

  test('process keeps the fused-voxels cloud, arrays and origin', () async {
    final scan = fusedVoxelsScan();
    final cloud = scan.pointCloud!;
    final out = await ScanProcessor.process(scan);

    expect(
      out.pointCloudOrigin,
      PointCloudOrigin.fusedVoxels,
      reason: 'the plugin points ARE the scan — the statement must survive',
    );
    expect(
      identical(out.pointCloud, cloud),
      isTrue,
      reason: 'the SAME cloud instance travels through — untouched',
    );
    expect(out.pointCloud!.count, cloud.count);
    expect(out.pointCloud!.positions, cloud.positions);
    expect(out.pointCloud!.colors, cloud.colors);
    expect(out.pointCloud!.confidence, cloud.confidence);
    expect(out.pointCloud!.sampleCount, cloud.sampleCount);
    expect(out.pointCloud!.pointClass, cloud.pointClass);
    // The mesh is still processed (the by-product is cleaned).
    expect(out.mesh.triangleCount, greaterThan(0));
  });

  test("today's behaviour is unchanged: lastFrameDepth still → processedMesh",
      () async {
    final scan = fusedVoxelsScan(id: 'fv-pipeline-2')
      ..pointCloudOrigin = PointCloudOrigin.lastFrameDepth;
    final out = await ScanProcessor.process(scan);
    expect(out.pointCloudOrigin, PointCloudOrigin.processedMesh);
    expect(
      out.pointCloud!.confidence,
      isEmpty,
      reason: 'mesh vertices carry no per-point confidence',
    );
  });

  test('straightenRoom keeps the fused-voxels cloud, arrays and origin',
      () {
    final scan = fusedVoxelsScan();
    final cloud = scan.pointCloud!;
    final out = straightenRoom(scan, RegularizeOptions());

    expect(out.pointCloudOrigin, PointCloudOrigin.fusedVoxels);
    // E-2 (points are the scan): for fused-voxels the points FOLLOW the
    // snap — a copied cloud whose eligible points landed on the straightened
    // mesh's vertices (the cloud here is one position per mesh vertex), not
    // the untouched instance.
    expect(identical(out.pointCloud, cloud), isFalse);
    expect(out.pointCloud!.positions, out.mesh.positions,
        reason: 'every point snapped bit-exactly to its mesh vertex',);
    expect(out.pointCloud!.count, cloud.count);
    // The arrays ride through as the SAME instances — only positions move.
    expect(out.pointCloud!.colors, same(cloud.colors));
    expect(out.pointCloud!.confidence, same(cloud.confidence));
    expect(out.pointCloud!.sampleCount, same(cloud.sampleCount));
    expect(out.pointCloud!.pointClass, same(cloud.pointClass));
    // The straightening engaged (metrics recorded, planes adjusted).
    expect(out.processMetricsJson, isNotNull);
    expect(out.processMetricsJson, contains('straighten'));
  });

  test("straightenRoom on today's scan still re-derives the cloud", () {
    final scan = fusedVoxelsScan(id: 'fv-pipeline-3')
      ..pointCloudOrigin = PointCloudOrigin.processedMesh;
    final out = straightenRoom(scan, RegularizeOptions());
    expect(out.pointCloudOrigin, PointCloudOrigin.processedMesh);
    expect(out.pointCloud!.confidence, isEmpty);
  });

  test('ScanStore save → load round trips a fused-voxels scan byte-exactly',
      () async {
    final tmp =
        await Directory.systemTemp.createTemp('structura-fv-store-test');
    ScanStore.setOverrideRoot(tmp);
    addTearDown(() async {
      ScanStore.setOverrideRoot(null);
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    final scan = fusedVoxelsScan();
    await ScanStore.save(scan);
    final loaded = await ScanStore.load(scan.id);

    expect(loaded, isNotNull);
    expect(
      loaded.pointCloudOrigin,
      PointCloudOrigin.fusedVoxels,
      reason: 'the wire name fused-voxels must survive scan.json',
    );
    final cloud = loaded.pointCloud!;
    final original = scan.pointCloud!;
    expect(
      MeshCodec.encodeCloud(cloud),
      MeshCodec.encodeCloud(original),
      reason: 'the loaded cloud re-encodes to the same STC1 bytes',
    );
    expect(cloud.count, original.count);
    expect(cloud.positions, original.positions);
    expect(cloud.colors, original.colors);
    expect(cloud.confidence, original.confidence);
    expect(cloud.sampleCount, original.sampleCount);
    expect(cloud.pointClass, original.pointClass);
    // The saved blob declares all four sections (colours, confidence,
    // sample count, class) — the plugin's full payload persisted.
    final blob =
        await File('${tmp.path}/${scan.id}/cloud.stc1').readAsBytes();
    final flags =
        ByteData.sublistView(blob).getUint32(8, Endian.little);
    expect(flags & 0xF, 0xF);
  });
}
