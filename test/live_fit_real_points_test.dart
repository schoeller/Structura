import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:structura/model/scan.dart';
import 'package:structura/vectorize/live_fit.dart';
import 'package:structura/vectorize/plane_fit.dart';
import 'package:structura/vectorize/plane_objects.dart';

/// The live fit on the REAL corridor points (regression for the zero-object
/// defect on the user's 20 × 3 × 2.5 m corridor scan).
///
/// [test/fixtures/corridor_live_points.f32] holds 4,795 points (little-
/// endian float32 XYZ triples, metres, scan world frame) replayed from the
/// user's recording at the Room setting (confidence cutoff 64): the floor
/// well captured, the two long walls noisy and partial, the ceiling almost
/// absent. In the scan's world frame the corridor runs diagonally — the
/// captured long wall's normal is ≈ (0.63, 0, 0.77) at offset −1.5, the
/// floor sits at y ≈ −1.45.
///
/// The defect: during capture the live fitter returned ZERO objects for the
/// whole scan. The post-capture fit (indexed mesh) found the long wall and
/// the floor on the same scan, so the pipeline worked — but the LIVE path
/// bailed before it ever fitted: with no previous objects yet and no ARCore
/// planes (the corridor has none), `fitLivePlanes` returned an empty list
/// instead of letting [fitPlanes] seed itself from the estimated point
/// normals, which is exactly the fallback that works on this data. The user
/// therefore saw no live planes while scanning.
void main() {
  // The fixture as a positions-only buffer (the live snapshot's shape: no
  // indices, no normals — the fitter derives what it needs).
  Float32List loadFixture() {
    final b = File('test/fixtures/corridor_live_points.f32').readAsBytesSync();
    final floats = b.length ~/ 4;
    final bd = ByteData.sublistView(b);
    final out = Float32List(floats);
    for (var i = 0; i < floats; i++) {
      out[i] = bd.getFloat32(4 * i, Endian.little);
    }
    return out;
  }

  // The live snapshot budget the native side decimates to: four offset
  // copies of the fixture ≈ the same point count (19,180 vs ≤ 20,000) with
  // the same per-surface density — the timing proxy for a full-corridor
  // snapshot. Copies sit 15 m apart along x, beyond the fixture's 13.6 m
  // extent, so each surface's geometry is preserved.
  Float32List tileFixture4() {
    final base = loadFixture();
    final floats = base.length;
    final out = Float32List(floats * 4);
    for (var copy = 0; copy < 4; copy++) {
      final dx = 15.0 * copy;
      for (var i = 0; i < floats; i += 3) {
        out[copy * floats + i] = base[i] + dx;
        out[copy * floats + i + 1] = base[i + 1];
        out[copy * floats + i + 2] = base[i + 2];
      }
    }
    return out;
  }

  group('live fit on real corridor points (fixture)', () {
    test('fitPlanes, positions-only, no seeds: floor and long wall are '
        'found on the real points', () {
      final positions = loadFixture();
      final mesh = MeshData(positions: positions, indices: Uint32List(0));
      final r = fitPlanes(mesh, const [], scanId: 'fixture');
      expect(r.pointCount, 4795);
      final grounds = r.objects.where((o) => o.cls == VectorClass.ground);
      final walls = r.objects.where((o) => o.cls == VectorClass.wall);
      expect(
        grounds.map((o) => o.inlierCount),
        anyElement(greaterThanOrEqualTo(300)),
        reason: 'the well-captured floor seeds as ground',
      );
      expect(
        walls.map((o) => o.inlierCount),
        anyElement(greaterThanOrEqualTo(300)),
        reason: 'the partially captured long wall still fits in the '
            'hundreds of inliers',
      );
    });

    test('fitLivePlanes with no ARCore planes and no previous objects: the '
        'floor arrives as ground and the long wall as wall, provisional',
        () {
      final objects = fitLivePlanes(
        LiveFitInput(
          seq: 1,
          positions: loadFixture(),
          planes: const [],
          previousObjects: const [],
        ),
        voxelSizeMeters: 0.03, // the Room preset's live voxel size
      );
      expect(objects, isNotEmpty);

      final grounds =
          objects.where((o) => o.cls == VectorClass.ground).toList();
      final walls = objects.where((o) => o.cls == VectorClass.wall).toList();
      expect(grounds, isNotEmpty, reason: 'the floor is seen live as ground');
      expect(walls, isNotEmpty, reason: 'a long wall is seen live as wall');
      expect(
        grounds.map((o) => o.inlierCount),
        anyElement(greaterThanOrEqualTo(300)),
      );
      expect(
        walls.map((o) => o.inlierCount),
        anyElement(greaterThanOrEqualTo(300)),
      );
      // The long wall the fixture actually contains: normal ≈ (0.63, 0,
      // 0.77), offset ≈ −1.5 — assert the found wall is that surface, not
      // some phantom.
      final longWall = walls.reduce(
        (a, b) => a.inlierCount >= b.inlierCount ? a : b,
      );
      expect(
        (longWall.normal.x - 0.63).abs() < 0.1 &&
            (longWall.normal.z - 0.77).abs() < 0.1,
        isTrue,
        reason: 'the dominant wall is the corridor wall at ≈ 52° in the '
            'scan frame, got normal '
            '${longWall.normal}',
      );
      expect(
        longWall.rmsMm,
        lessThan(100.0),
        reason: 'the fit stays inside the noisy-but-real band',
      );
      for (final o in objects) {
        expect(o.provisional, isTrue, reason: 'live fits are provisional');
        expect(o.sourcePass, FitSource.live);
        expect(o.id, startsWith('live-p'));
      }
    });

    test('the fit is deterministic on real points', () {
      LiveFitInput build() => LiveFitInput(
            seq: 1,
            positions: loadFixture(),
            planes: const [],
            previousObjects: const [],
          );
      final a = fitLivePlanes(build(), voxelSizeMeters: 0.03);
      final b = fitLivePlanes(build(), voxelSizeMeters: 0.03);
      expect(a.length, b.length);
      for (var i = 0; i < a.length; i++) {
        expect(a[i].toJson(), b[i].toJson(), reason: 'object $i differs');
      }
    });

    test('a full-corridor snapshot (fixture ×4 ≈ 19k points) still fits '
        'the floor and the long wall inside the live tick', () {
      final positions = tileFixture4();
      expect(positions.length, 19180 * 3);
      final sw = Stopwatch()..start();
      final objects = fitLivePlanes(
        LiveFitInput(seq: 1, positions: positions),
        voxelSizeMeters: 0.03,
      );
      final ms = sw.elapsedMilliseconds;
      // ignore: avoid_print
      print('live fit on ${positions.length ~/ 3} points: '
          '${objects.length} objects in ${ms}ms');
      expect(
        objects.where((o) => o.cls == VectorClass.ground),
        isNotEmpty,
      );
      expect(
        objects.where((o) => o.cls == VectorClass.wall),
        isNotEmpty,
      );
      // Generous smoke bound against a complexity blow-up at the live
      // snapshot budget (measured ≈ 0.5 s on the dev machine); the real
      // gate is the printed time, watched on device.
      expect(ms, lessThan(10000));
    });
  });
}
