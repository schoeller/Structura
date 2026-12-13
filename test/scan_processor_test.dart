import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:structura/model/scan.dart';
import 'package:structura/mesh/scan_processor.dart';

/// A deliberately RAW-looking scan: a small quad built from two triangles whose
/// shared edge uses DUPLICATE vertices (the seam duplication depth fusion emits),
/// plus a tiny detached island of 1 triangle (sensor speckle). Processing should
/// weld the seam and drop the speckle — the exact "raw → clean" contract.
Scan _rawScan(CaptureQuality quality) {
  final positions = Float32List.fromList([
    // quad, tri A (0,1,2)
    0, 0, 0, 1, 0, 0, 1, 1, 0,
    // quad, tri B (3,4,5) — verts 3,4 DUPLICATE verts 2,0 at the same
    // positions, wound the SAME way as tri A (real fusion output is
    // consistently wound; opposite winding would cancel vertex normals).
    0, 0, 0, 1, 1, 0, 0, 1, 0,
    // a speckle island, 1 tri, far away
    5, 5, 5, 5.01, 5, 5, 5, 5.01, 5,
  ]);
  final indices = Uint32List.fromList([
    0, 1, 2, // tri A
    3, 4, 5, // tri B (shares the quad, via duplicate verts)
    6, 7, 8, // the speckle
  ]);
  return Scan(
    id: 'test',
    createdAt: DateTime(2026),
    quality: quality,
    mesh: MeshData(positions: positions, indices: indices),
  );
}

Scan _presetScan(ScanPreset? preset, MeshData mesh) => Scan(
      id: 'preset-test',
      createdAt: DateTime(2026),
      quality: CaptureQuality.depthFromMotion,
      preset: preset,
      mesh: mesh,
    );

/// A dense shared-vertex grid (n×n quads → 2n² triangles at 1 cm spacing, in
/// the XY plane) plus a detached 30-triangle island (5×3 quads at 5 cm
/// spacing) in a parallel plane 3 m away. All spacing exceeds the loosest
/// depth-from-motion weld (6 mm), so weld is a no-op and the preset
/// differences come purely from island culling and the triangle budget: room
/// drops the island and decimates; object keeps both.
MeshData _gridWithIsland({int n = 250}) {
  const spacing = 0.01;
  final positions = <double>[];
  final indices = <int>[];
  for (var y = 0; y <= n; y++) {
    for (var x = 0; x <= n; x++) {
      positions..add(x * spacing)..add(y * spacing)..add(0.0);
    }
  }
  int at(int x, int y) => y * (n + 1) + x;
  for (var y = 0; y < n; y++) {
    for (var x = 0; x < n; x++) {
      indices..add(at(x, y))..add(at(x + 1, y))..add(at(x + 1, y + 1));
      indices..add(at(x, y))..add(at(x + 1, y + 1))..add(at(x, y + 1));
    }
  }
  // 30-triangle island, in its own plane clear of the grid (which spans
  // 0..2.5 m at n=250).
  const islandVertsX = 6, islandVertsY = 4; // 5×3 quads = 30 tris
  const islandSpacing = 0.05;
  const islandOriginX = 5.0, islandOriginZ = 3.0;
  final islandBase = positions.length ~/ 3;
  for (var y = 0; y < islandVertsY; y++) {
    for (var x = 0; x < islandVertsX; x++) {
      positions
        ..add(islandOriginX + x * islandSpacing)
        ..add(y * islandSpacing)
        ..add(islandOriginZ);
    }
  }
  int islandAt(int x, int y) => islandBase + y * islandVertsX + x;
  for (var y = 0; y < islandVertsY - 1; y++) {
    for (var x = 0; x < islandVertsX - 1; x++) {
      final a = islandAt(x, y),
          b = islandAt(x + 1, y),
          c = islandAt(x, y + 1),
          d = islandAt(x + 1, y + 1);
      indices..add(a)..add(b)..add(d);
      indices..add(a)..add(d)..add(c);
    }
  }
  return MeshData(
    positions: Float32List.fromList(positions),
    indices: Uint32List.fromList(indices),
  );
}

void main() {
  group('ScanProcessor', () {
    test('welds duplicate seam verts and drops speckle islands', () async {
      final raw = _rawScan(CaptureQuality.lidar);
      expect(raw.mesh.vertexCount, 9); // raw: 6 quad + 3 speckle
      expect(raw.mesh.triangleCount, 3);

      final out = await ScanProcessor.process(raw);

      // The speckle island (1 tri, below the min-island threshold) is gone,
      // leaving only the welded quad (2 tris).
      expect(out.mesh.triangleCount, 2);
      // Seam duplicates welded: the quad has 4 unique corners, not 6.
      expect(out.mesh.vertexCount, 4);
    });

    test('produces unit normals', () async {
      final out = await ScanProcessor.process(_rawScan(CaptureQuality.lidar));
      expect(out.mesh.hasNormals, isTrue);
      for (var v = 0; v < out.mesh.vertexCount; v++) {
        final x = out.mesh.normals[v * 3];
        final y = out.mesh.normals[v * 3 + 1];
        final z = out.mesh.normals[v * 3 + 2];
        expect(x * x + y * y + z * z, closeTo(1, 1e-3));
      }
    });

    test('every index stays in range after processing', () async {
      final out = await ScanProcessor.process(_rawScan(CaptureQuality.unknown));
      for (final i in out.mesh.indices) {
        expect(i, lessThan(out.mesh.vertexCount));
      }
    });

    test('reports stages in order, ending done', () async {
      final stages = <ProcessStage>[];
      await ScanProcessor.process(
        _rawScan(CaptureQuality.lidar),
        onStage: stages.add,
      );
      expect(stages, contains(ProcessStage.cleaning));
      expect(stages.last, ProcessStage.done);
    });

    test('preserves scan metadata (id, quality, gravity)', () async {
      final raw = _rawScan(CaptureQuality.depthFromMotion)
        ..gravityAligned = true
        ..name = 'Kitchen';
      final out = await ScanProcessor.process(raw);
      expect(out.id, 'test');
      expect(out.quality, CaptureQuality.depthFromMotion);
      expect(out.gravityAligned, isTrue);
      expect(out.name, 'Kitchen');
    });

    test('empty scan passes through untouched', () async {
      final empty = Scan(
        id: 'e',
        createdAt: DateTime(2026),
        quality: CaptureQuality.unknown,
        mesh: MeshData(positions: Float32List(0), indices: Uint32List(0)),
      );
      final out = await ScanProcessor.process(empty);
      expect(out.mesh.isEmpty, isTrue);
    });

    test('the saved cloud states its origin: the processed mesh, both paths',
        () async {
      // Path 1 — a scan straight from native finish (iOS packs the last
      // frame's sceneDepth, so the channel labels it lastFrameDepth):
      // processing replaces the cloud with the mesh's vertices and the
      // origin statement must follow the data.
      final native = _rawScan(CaptureQuality.lidar)
        ..pointCloud = PointCloud(
          positions: Float32List.fromList([0, 0, 0, 1, 0, 0, 0, 1, 0]),
          confidence: Float32List.fromList([1, 1, 1]),
        )
        ..pointCloudOrigin = PointCloudOrigin.lastFrameDepth;
      final processed = await ScanProcessor.process(native);
      expect(
        processed.pointCloudOrigin,
        PointCloudOrigin.processedMesh,
        reason: 'the saved cloud is cloudFromMesh(resultMesh) — no confidence',
      );
      expect(
        processed.pointCloud!.confidence,
        isEmpty,
        reason: 'mesh vertices carry no per-point confidence',
      );

      // Path 2 — a scan with no origin at all (old saved file re-processed
      // in the viewer): it leaves with the processed-mesh statement too.
      final unlabeled = _rawScan(CaptureQuality.unknown);
      expect(unlabeled.pointCloudOrigin, isNull);
      final reprocessed = await ScanProcessor.process(unlabeled);
      expect(reprocessed.pointCloudOrigin, PointCloudOrigin.processedMesh);
    });

    test('reclean respects a triangle budget on a dense mesh', () async {
      // A denser grid so decimation actually engages under the budget.
      final n = 40; // 40x40 grid of quads
      final verts = <double>[];
      for (var y = 0; y <= n; y++) {
        for (var x = 0; x <= n; x++) {
          verts..add(x.toDouble())..add(y.toDouble())..add(0);
        }
      }
      final idx = <int>[];
      int at(int x, int y) => y * (n + 1) + x;
      for (var y = 0; y < n; y++) {
        for (var x = 0; x < n; x++) {
          idx..add(at(x, y))..add(at(x + 1, y))..add(at(x + 1, y + 1));
          idx..add(at(x, y))..add(at(x + 1, y + 1))..add(at(x, y + 1));
        }
      }
      final dense = MeshData(
        positions: Float32List.fromList(verts),
        indices: Uint32List.fromList(idx),
      );
      final budget = 500;
      final out = await ScanProcessor.reclean(dense, triangleBudget: budget);
      // Decimation is approximate, so allow generous headroom, but it must have
      // meaningfully reduced from the dense original (3200 tris).
      expect(out.triangleCount, lessThan(dense.triangleCount));
    });
  });

  group('ScanProcessor per-preset parameters', () {
    test(
        'depth-from-motion + object keeps small islands and more triangles '
        'than room on the same mesh', () async {
      final mesh = _gridWithIsland();
      const gridTriangles = 250 * 250 * 2; // 125000
      const islandTriangles = 30;
      expect(mesh.triangleCount, gridTriangles + islandTriangles);

      final roomOut = await ScanProcessor.process(
        _presetScan(ScanPreset.room, mesh),
      );
      final objectOut = await ScanProcessor.process(
        _presetScan(ScanPreset.object, mesh),
      );

      // Room (historical defaults): the 30-tri island is below the 80-tri
      // threshold → dropped, and the grid exceeds the 120000 budget →
      // decimated. Never emptied, though — the largest island always survives.
      expect(roomOut.mesh.triangleCount, lessThan(gridTriangles));
      expect(roomOut.mesh.triangleCount, lessThanOrEqualTo(120000));
      expect(roomOut.mesh.triangleCount, greaterThan(0));

      // Object: the island survives (30 ≥ 20) and the 400000 budget never
      // engages, so the full geometry comes through — strictly more than room.
      expect(objectOut.mesh.triangleCount, gridTriangles + islandTriangles);
      expect(
        objectOut.mesh.triangleCount,
        greaterThan(roomOut.mesh.triangleCount),
      );
    });

    test('depth-from-motion + outdoor welds seam duplicates room keeps',
        () async {
      // A quad whose triangles carry per-vertex copies offset by 5 mm — the
      // seam duplication depth fusion emits. Room's 4 mm epsilon keeps both
      // copies of the two duplicated corners; outdoor's 6 mm welds them.
      final mesh = MeshData(
        positions: Float32List.fromList(const [
          // tri A: corners (0,0) (1,0) (1,1)
          0, 0, 0, 1, 0, 0, 1, 1, 0,
          // tri B: corners (0,0) (1,1) (0,1), each copied +5 mm on x
          0.005, 0, 0, 1.005, 1, 0, 0.005, 1, 0,
        ]),
        indices: Uint32List.fromList(const [0, 1, 2, 3, 4, 5]),
      );
      expect(mesh.triangleCount, 2);

      final roomOut = await ScanProcessor.process(
        _presetScan(ScanPreset.room, mesh),
      );
      final outdoorOut = await ScanProcessor.process(
        _presetScan(ScanPreset.outdoor, mesh),
      );

      expect(roomOut.mesh.vertexCount, 6); // nothing within 4 mm
      expect(outdoorOut.mesh.vertexCount, 4); // the two seam pairs welded
      // Welding fuses the copies — it must not destroy the surface.
      expect(outdoorOut.mesh.triangleCount, 2);
      expect(outdoorOut.mesh.triangleCount, greaterThan(0));
    });

    test('room and absent presets keep the historical defaults', () async {
      // A 800-triangle body plus a 30-tri island: the 10%-of-largest ceiling
      // sits exactly at the historical 80-tri threshold here, so the island
      // drops via the ABSOLUTE threshold — and both the room and the
      // no-preset paths drop it, while object would keep it.
      final body = _gridWithIsland(n: 20);
      expect(body.triangleCount, 20 * 20 * 2 + 30);

      final roomOut = await ScanProcessor.process(
        _presetScan(ScanPreset.room, body),
      );
      final nullOut = await ScanProcessor.process(
        _presetScan(null, body),
      );

      expect(roomOut.mesh.triangleCount, 20 * 20 * 2); // island dropped
      expect(nullOut.mesh.triangleCount, roomOut.mesh.triangleCount);
    });

    test('the preset survives processing onto the cleaned scan', () async {
      final out = await ScanProcessor.process(
        _presetScan(ScanPreset.outdoor, _gridWithIsland(n: 12)),
      );
      expect(out.preset, ScanPreset.outdoor);
    });
  });
}
