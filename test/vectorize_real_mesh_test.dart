import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:structura/capture/synthetic_scan.dart';
import 'package:structura/mesh/scan_processor.dart';
import 'package:structura/model/scan.dart';
import 'package:structura/vectorize/persistence.dart';
import 'package:structura/vectorize/plane_fit.dart';
import 'package:structura/vectorize/plane_objects.dart';

/// Vectorize over a REAL processed mesh: `SyntheticScan.room()` run through
/// the actual [ScanProcessor] pipeline (weld → island cull → normals), then
/// fitted with the Phase 1 fitter. The hand-built grids in
/// test/plane_fit_test.dart pass by construction; this file pins the fitter
/// to a mesh that came out of the real clean-up — per-vertex noise, welded
/// seam duplicates, and vertex normals whose SIGN follows raw triangle
/// winding (no scan mesh carries a global normal orientation).
///
/// Regression: on exactly this mesh the fitter used to return zero objects —
/// the sign-sensitive normal gate rejected every vertex whose normal pointed
/// anti-parallel to the seed, and the (theta, phi) histogram averaged the
/// offsets of parallel surfaces into phantom mid-room planes.
///
/// Every threshold below is a named constant, doc-commented "unvalidated
/// until device-tested": they encode what the fitter MUST do on this known
/// synthetic room, not a measured device guarantee.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // The synthetic room's dimensions (lib/capture/synthetic_scan.dart
  // defaults): x 0..4, y 0..2.6, z 0..3.2, 25×25 vertices per face.
  const roomW = 4.0, roomH = 2.6, roomD = 3.2;

  /// Grid vertices per face after weld: 25 × 25. Unvalidated until
  /// device-tested.
  const vertsPerFace = 625;

  /// Every face must survive as (almost) one region: seam vertices shared
  /// between faces can drop a few, so the bound is ~96% of a face.
  /// Unvalidated until device-tested.
  const minInliersPerFace = 600;

  /// Histogram fallback: the room's six faces must seed at least this many
  /// planes (floor + ceiling + four walls). Unvalidated until device-tested.
  const minHistogramPlanes = 5;

  /// Histogram fallback: the fitted planes must claim at least this share of
  /// the mesh's vertices in total. Unvalidated until device-tested.
  const minHistogramCoverage = 0.8;

  /// Inliers a single seed may miss from its face while seam vertices sort
  /// themselves out. Unvalidated until device-tested.
  const maxSeedMiss = 25;

  ScanPlaneInfo plane(String type, double cy, double ny) => ScanPlaneInfo(
        type: type,
        cx: roomW / 2,
        cy: cy,
        cz: roomD / 2,
        nx: 0,
        ny: ny,
        nz: 0,
        extentX: roomW,
        extentZ: roomD,
        polygonVertices: 0,
      );

  /// The floor plane: horizontal, normal (0, 1, 0), through y = 0.
  ScanPlaneInfo floorSeed() => plane('HORIZONTAL_UPWARD', 0, 1);

  /// The ceiling plane: horizontal, normal (0, −1, 0), through y = 2.6.
  ScanPlaneInfo ceilingSeed() => plane('HORIZONTAL_DOWNWARD', roomH, -1);

  /// One long wall: vertical, normal (0, 0, 1), through z = 3.2.
  ScanPlaneInfo wallSeed() => const ScanPlaneInfo(
        type: 'VERTICAL',
        cx: roomW / 2,
        cy: roomH / 2,
        cz: roomD,
        nx: 0,
        ny: 0,
        nz: 1,
        extentX: roomW,
        extentZ: roomH,
        polygonVertices: 0,
      );

  Future<Scan> processedRoom() async {
    final base = SyntheticScan.room();
    final scan = Scan(
      id: 'vectorize-real-mesh',
      createdAt: DateTime(2026, 12, 3, 9, 0, 0),
      quality: base.quality,
      mesh: base.mesh,
      name: 'Vectorize real mesh',
      gravityAligned: true,
      preset: ScanPreset.room,
      planes: const [],
      diagnosticsJson:
          '{"settings":{"voxelSizeMeters":0.03},"sessionStats":{"durationMs":1000,'
          '"trackingMs":1000,"trackingLostTransitions":0,"depthMs":1000,'
          '"freshDepthFrames":10}}',
    );
    return ScanProcessor.process(scan);
  }

  /// The fitter options the processor itself derives: the voxel size from
  /// the diagnostics JSON, everything else default.
  PlaneFitOptions fitterOptions(Scan scan) => PlaneFitOptions()
    ..voxelSizeMeters = voxelSizeFromDiagnosticsJson(scan.diagnosticsJson);

  test('floor seed alone: one ground plane holding the whole floor', () async {
    final scan = await processedRoom();
    final result = fitPlanes(
      scan.mesh,
      [floorSeed()],
      options: fitterOptions(scan),
      scanId: scan.id,
    );

    // Residual seeding (corridor fix): the faces the single seed never
    // looked at are searched after the fit, so the whole room resolves —
    // but the seed's own surface must still be EXACTLY ONE ground object.
    final grounds =
        result.objects.where((o) => o.cls == VectorClass.ground).toList();
    expect(grounds, hasLength(1), reason: 'exactly the floor is ground');
    final floor = grounds.single;

    // The seed's band also grazes the four walls' bottom rows; the normal
    // gate keeps them out, so the region is the floor face itself.
    expect(
      floor.inlierCount,
      inInclusiveRange(vertsPerFace - maxSeedMiss, vertsPerFace),
      reason: 'floor inliers ${floor.inlierCount} vs $vertsPerFace grid verts',
    );
    // Every claimed vertex really is floor-level.
    for (final p in floor.outline) {
      expect(p.y.abs(), lessThan(0.05), reason: 'outline stays at y ≈ 0');
    }

    // …and the residual search completed the room: floor + 4 walls +
    // ceiling, each a full face, nothing left unclaimed.
    expect(result.objects, hasLength(6), reason: 'floor + 4 walls + ceiling');
    for (final o in result.objects) {
      expect(
        o.inlierCount,
        greaterThanOrEqualTo(vertsPerFace - maxSeedMiss),
        reason: '${o.id} holds ${o.inlierCount} of $vertsPerFace',
      );
    }
    expect(result.unclaimedPointCount, 0);
  });

  test('floor + ceiling + wall seeds: the full room, floor classed ground',
      () async {
    final scan = await processedRoom();
    final result = fitPlanes(
      scan.mesh,
      [floorSeed(), ceilingSeed(), wallSeed()],
      options: fitterOptions(scan),
      scanId: scan.id,
    );

    // Residual seeding (corridor fix): the three seeded faces fit first,
    // then the histogram search over the unclaimed points finds the three
    // walls no seed covered — the full room, each face one object.
    expect(result.objects, hasLength(6), reason: 'floor + ceiling + 4 walls');
    final ground =
        result.objects.where((o) => o.cls == VectorClass.ground).toList();
    expect(ground, hasLength(1), reason: 'exactly the floor is ground');
    expect(ground.single.inlierCount, greaterThanOrEqualTo(minInliersPerFace));
    expect(
      result.objects.where((o) => o.cls == VectorClass.wall),
      hasLength(4),
      reason: 'the seeded wall plus the three residual walls',
    );
    for (final o in result.objects) {
      expect(
        o.inlierCount,
        greaterThanOrEqualTo(minInliersPerFace),
        reason: '${o.id} holds ${o.inlierCount} of $vertsPerFace',
      );
    }
  });

  test('histogram fallback finds all six faces without detected planes',
      () async {
    final scan = await processedRoom();
    final result = fitPlanes(
      scan.mesh,
      const [],
      options: fitterOptions(scan),
      scanId: scan.id,
    );

    expect(
      result.objects.length,
      greaterThanOrEqualTo(minHistogramPlanes),
      reason: 'floor, ceiling and the four walls must seed',
    );
    final ground = result.objects.where((o) => o.cls == VectorClass.ground);
    expect(ground, hasLength(1), reason: 'the floor is the only ground plane');
    final walls = result.objects.where((o) => o.cls == VectorClass.wall);
    expect(walls.length, greaterThanOrEqualTo(4), reason: 'four walls');

    var claimed = 0;
    for (final o in result.objects) {
      claimed += o.inlierCount;
    }
    expect(
      claimed / result.pointCount,
      greaterThanOrEqualTo(minHistogramCoverage),
      reason: 'claimed $claimed of ${result.pointCount} vertices',
    );
  });

  test('two full pipeline runs produce identical vector JSON', () async {
    Future<List<PrimitiveObject>> run() async {
      final scan = await processedRoom();
      final fit = fitPlanes(
        scan.mesh,
        [floorSeed(), ceilingSeed(), wallSeed()],
        options: fitterOptions(scan),
        scanId: scan.id,
      );
      return fit.objects;
    }

    final a = await run();
    final b = await run();
    expect(
      jsonEncode([for (final o in a) o.toJson()]),
      jsonEncode([for (final o in b) o.toJson()]),
    );
  });

  test('the mesh is genuinely the processed pipeline output', () async {
    // Pins the fixture: the room must arrive welded (one grid per face, not
    // the raw duplicated cells), normals-bearing, and speckle-free — so this
    // file keeps testing the real pipeline even if SyntheticScan changes.
    final scan = await processedRoom();
    expect(scan.mesh.vertexCount, 6 * vertsPerFace);
    expect(scan.mesh.hasNormals, isTrue);
    final (min, max) = scan.mesh.bounds();
    expect(min.x, closeTo(-0.01, 0.01));
    expect(max.x, closeTo(roomW + 0.01, 0.01));
    expect(min.y, closeTo(-0.01, 0.01));
    expect(max.y, closeTo(roomH + 0.01, 0.01));
    const expectedFaces = 6 * 24 * 24; // subdivisions 24 → 576 cells per face
    expect(
      scan.mesh.triangleCount,
      2 * expectedFaces,
      reason: 'island cull dropped the speckle, nothing else',
    );
  });
}
