import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math_64.dart';

import 'package:structura/model/scan.dart';
import 'package:structura/vectorize/live_fit.dart';
import 'package:structura/vectorize/plane_objects.dart';

/// Unit tests for the Phase 2 LIVE plane fitter (lib/vectorize/live_fit.dart):
/// warm start reuses the previous fit's planes, live planes seed when there
/// are no previous objects, malformed input degrades to an empty list, the
/// live-seed cap holds, and the fit is deterministic. The fit itself runs
/// SYNCHRONOUSLY here — the `compute` wrapper (live_fit_isolate.dart) is a
/// one-liner over the same pure function.
void main() {
  // A surface sampled on an n×n grid: [at](u, v) → world position.
  Float32List surface(int n, Vector3 Function(double u, double v) at) {
    final out = Float32List(n * n * 3);
    var i = 0;
    for (var a = 0; a < n; a++) {
      for (var b = 0; b < n; b++) {
        final p = at(a / (n - 1), b / (n - 1));
        out[i++] = p.x;
        out[i++] = p.y;
        out[i++] = p.z;
      }
    }
    return out;
  }

  // A synthetic room in the ARCore session frame (Y-up, phone starts at the
  // origin): floor below (y = −1), ceiling above (y = +1), one wall at x = 2.
  Float32List roomPoints({bool withCeiling = true}) {
    final parts = <Float32List>[
      surface(12, (u, v) => Vector3(u * 2 - 1, -1, v * 2 - 1)), // floor
      surface(12, (u, v) => Vector3(2, u - 1, v * 2 - 1)), // wall x=2
      if (withCeiling)
        surface(12, (u, v) => Vector3(u * 2 - 1, 1, v * 2 - 1)), // ceiling
    ];
    final total = parts.fold<int>(0, (n, p) => n + p.length);
    final out = Float32List(total);
    var o = 0;
    for (final part in parts) {
      out.setAll(o, part);
      o += part.length;
    }
    return out;
  }

  LivePlaneSeed seed(Vector3 normal, Vector3 centre) =>
      LivePlaneSeed(normal: normal, centre: centre);

  PrimitiveObject prevPlane(
    Vector3 normal,
    double d, {
    VectorClass cls = VectorClass.unclassifiedPlane,
  }) {
    final unit = normal.normalized();
    return PrimitiveObject(
      id: 'previous',
      cls: cls,
      kind: PrimitiveKind.plane,
      normal: unit,
      d: d,
      frame: PrimitiveFrame.fromNormal(unit, unit * d),
      outline: const [],
      inlierCount: 100,
      inlierRatio: 0.9,
      extentCovered: 0.9,
      rmsMm: 1,
      confidence: 0.9,
      provisional: true,
      sourcePass: FitSource.live,
      fittedMesh: FittedMesh.processed,
      bboxExtent: Vector3(2, 2, 0.01),
    );
  }

  group('seeding from live planes (no previous objects)', () {
    test('floor, wall and ceiling points + live seeds → one object per '
        'surface, provisional and live-pass', () {
      final objects = fitLivePlanes(
        LiveFitInput(
          seq: 1,
          positions: roomPoints(),
          planes: [
            seed(Vector3(0, 1, 0), Vector3(0, -1, 0)), // floor
            seed(Vector3(1, 0, 0), Vector3(2, 0, 0)), // wall
            seed(Vector3(0, 1, 0), Vector3(0, 1, 0)), // ceiling
          ],
        ),
        voxelSizeMeters: 0.03,
      );

      expect(objects, hasLength(3));
      expect(
        objects.map((o) => o.cls).toSet(),
        {
          VectorClass.ground, // floor: near-horizontal, below mid-height
          VectorClass.wall,
          VectorClass.unclassifiedPlane, // ceiling: horizontal, above mid
        },
      );
      for (final o in objects) {
        expect(o.provisional, isTrue, reason: 'live fits are provisional');
        expect(o.sourcePass, FitSource.live);
        expect(o.id, startsWith('live-p'));
      }
    });

    test('no ARCore planes and no previous objects → the fit seeds itself '
        'from the point normals', () {
      // A snapshot dense relative to the Room band (3 cm voxels → 6 cm band;
      // 5 cm grid spacing keeps the normal-estimation neighbourhoods
      // populated) — the first ticks of a scan have no warm start, and a
      // room without ARCore planes has no live seeds either; the fitter's
      // own dominant-normal histogram over the estimated point normals must
      // still surface the room.
      final dense = <Float32List>[
        surface(41, (u, v) => Vector3(u * 2 - 1, -1, v * 2 - 1)), // floor
        surface(41, (u, v) => Vector3(2, u - 1, v * 2 - 1)), // wall x=2
        surface(41, (u, v) => Vector3(u * 2 - 1, 1, v * 2 - 1)), // ceiling
      ];
      final total = dense.fold<int>(0, (n, p) => n + p.length);
      final positions = Float32List(total);
      var o = 0;
      for (final part in dense) {
        positions.setAll(o, part);
        o += part.length;
      }
      final objects = fitLivePlanes(
        LiveFitInput(seq: 1, positions: positions),
        voxelSizeMeters: 0.03,
      );
      expect(
        objects.map((o) => o.cls),
        containsAll([VectorClass.ground, VectorClass.wall]),
        reason: 'the self-seeded fit still sees the room',
      );
    });

    test('a snapshot sparser than the normal-estimation neighbourhood → '
        'empty list (isolated points carry no normal, nothing seeds)', () {
      // The 12-point grid spans 2 m at ≈ 18 cm spacing — beyond the reach
      // of the 3 × 3 × 3 block of 6 cm band cells, so no point gets a
      // usable normal and the histogram finds no dominant orientation.
      final objects = fitLivePlanes(
        LiveFitInput(seq: 1, positions: roomPoints()),
        voxelSizeMeters: 0.03,
      );
      expect(objects, isEmpty);
    });

    test('a room ABOVE world zero still classes its floor as ground', () {
      // Regression: the live mesh is positions-only (no indices), and the
      // ground test's mid-height once came from a bounds() that returned
      // zero vectors for such meshes — so every floor at or above world
      // Y = 0 failed the "below mid-height" check and the verdict kept
      // saying the floor was missing.
      final parts = <Float32List>[
        surface(12, (u, v) => Vector3(u * 2 - 1, 1, v * 2 - 1)), // floor y=1
        surface(12, (u, v) => Vector3(2, u + 1, v * 2 - 1)), // wall x=2
        surface(12, (u, v) => Vector3(u * 2 - 1, 3, v * 2 - 1)), // ceiling y=3
      ];
      final total = parts.fold<int>(0, (n, p) => n + p.length);
      final positions = Float32List(total);
      var o = 0;
      for (final part in parts) {
        positions.setAll(o, part);
        o += part.length;
      }
      final objects = fitLivePlanes(
        LiveFitInput(
          seq: 1,
          positions: positions,
          planes: [
            seed(Vector3(0, 1, 0), Vector3(0, 1, 0)), // floor
            seed(Vector3(1, 0, 0), Vector3(2, 1, 0)), // wall
            seed(Vector3(0, 1, 0), Vector3(0, 3, 0)), // ceiling
          ],
        ),
        voxelSizeMeters: 0.03,
      );
      expect(objects, hasLength(3));
      final floor = objects.firstWhere(
        (o) => o.normal.y.abs() > 0.9 && o.frame.centroid.y < 2,
      );
      expect(
        floor.cls,
        VectorClass.ground,
        reason: 'floor y=1 is below the room mid-height y=2',
      );
    });
  });

  group('warm start', () {
    test('a previous object seeds its plane even with no matching live '
        'seed — the surface it saw keeps being fitted', () {
      final objects = fitLivePlanes(
        LiveFitInput(
          seq: 2,
          positions: roomPoints(withCeiling: false),
          planes: [
            seed(Vector3(1, 0, 0), Vector3(2, 0, 0)), // wall only
          ],
          previousObjects: [
            prevPlane(Vector3(0, 1, 0), -1, cls: VectorClass.ground),
          ],
        ),
        voxelSizeMeters: 0.03,
      );

      expect(objects, hasLength(2));
      expect(objects.map((o) => o.cls), containsAll(
        [VectorClass.ground, VectorClass.wall],
      ),);
    });

    test('a live plane beyond the offset tolerance of every previous object '
        'joins as a NEW seed (a second parallel floor is a second plane)',
        () {
      // Full room (ceiling included) so BOTH floors sit below the fit's
      // mid-height and class ground: with the bounds fix the mid-height is
      // the real midpoint of the point cloud, not a degenerate 0.
      final positions = Float32List.fromList([
        ...roomPoints(),
        ...surface(12, (u, v) => Vector3(u * 2 - 1, -2, v * 2 - 1)), // y=-2
      ]);
      final objects = fitLivePlanes(
        LiveFitInput(
          seq: 3,
          positions: positions,
          planes: [
            seed(Vector3(0, 1, 0), Vector3(0, -1, 0)), // matches previous
            seed(Vector3(0, 1, 0), Vector3(0, -2, 0)), // 1 m lower: new
          ],
          previousObjects: [
            prevPlane(Vector3(0, 1, 0), -1, cls: VectorClass.ground),
          ],
        ),
        voxelSizeMeters: 0.03,
      );

      final grounds = objects.where((o) => o.cls == VectorClass.ground).length;
      expect(grounds, 2, reason: 'two distinct parallel floor planes');
    });

    test('a live plane within the tolerance of a previous object is '
        'represented — it never seeds a duplicate of the same plane', () {
      final objects = fitLivePlanes(
        LiveFitInput(
          seq: 4,
          positions: roomPoints(withCeiling: false),
          planes: [
            // The same wall, drifted 10 cm: inside liveFitSeedMaxOffsetMeters.
            seed(Vector3(1, 0, 0), Vector3(2.1, 0, 0)),
          ],
          previousObjects: [
            prevPlane(Vector3(0, 1, 0), -1, cls: VectorClass.ground),
            prevPlane(Vector3(1, 0, 0), 2, cls: VectorClass.wall),
          ],
        ),
        voxelSizeMeters: 0.03,
      );

      expect(objects, hasLength(2));
      expect(
        objects.where((o) => o.cls == VectorClass.wall),
        hasLength(1),
        reason: 'the drifted wall is the SAME plane as the previous one',
      );
    });
  });

  group('live-seed cap', () {
    test('more distinct live planes than the cap → the cap bounds the fit',
        () {
      // 12 distinct parallel walls 1 m apart; only liveFitMaxLiveSeeds may
      // seed (the rest of the points stay unclaimed, honestly).
      final parts = <Float32List>[
        for (var w = 2; w < 14; w++)
          surface(12, (u, v) => Vector3(w.toDouble(), u - 1, v * 2 - 1)),
      ];
      final total = parts.fold<int>(0, (n, p) => n + p.length);
      final positions = Float32List(total);
      var o = 0;
      for (final part in parts) {
        positions.setAll(o, part);
        o += part.length;
      }
      final objects = fitLivePlanes(
        LiveFitInput(
          seq: 5,
          positions: positions,
          planes: [
            for (var w = 2; w < 14; w++)
              seed(Vector3(1, 0, 0), Vector3(w.toDouble(), 0, 0)),
          ],
        ),
        voxelSizeMeters: 0.03,
      );
      expect(objects.length, liveFitMaxLiveSeeds);
    });
  });

  group('malformed input', () {
    test('empty positions → empty list', () {
      expect(
        fitLivePlanes(
          LiveFitInput(seq: 1, positions: Float32List(0)),
          voxelSizeMeters: 0.03,
        ),
        isEmpty,
      );
    });

    test('positions not a whole number of XYZ triples → empty list', () {
      expect(
        fitLivePlanes(
          LiveFitInput(seq: 1, positions: Float32List(10)), // 10 % 3 != 0
          voxelSizeMeters: 0.03,
        ),
        isEmpty,
      );
    });

    test('NaN positions → empty list, never NaN objects', () {
      final positions = roomPoints(withCeiling: false);
      positions[0] = double.nan;
      expect(
        fitLivePlanes(
          LiveFitInput(seq: 1, positions: positions),
          voxelSizeMeters: 0.03,
        ),
        isEmpty,
      );
    });

    test('degenerate live-plane normals are skipped; no usable seeds → '
        'empty list', () {
      expect(
        fitLivePlanes(
          LiveFitInput(
            seq: 1,
            positions: roomPoints(),
            planes: [
              seed(Vector3.zero(), Vector3.zero()), // zero normal
              seed(
                Vector3(double.nan, 0, 0),
                Vector3(2, 0, 0),
              ), // NaN normal
              seed(Vector3(1, 0, 0), Vector3(double.nan, 0, 0)), // NaN centre
            ],
          ),
          voxelSizeMeters: 0.03,
        ),
        isEmpty,
      );
    });
  });

  test('the fit is deterministic: identical input → identical objects',
      () {
    LiveFitInput build() => LiveFitInput(
          seq: 9,
          positions: roomPoints(),
          planes: [
            seed(Vector3(0, 1, 0), Vector3(0, -1, 0)),
            seed(Vector3(1, 0, 0), Vector3(2, 0, 0)),
            seed(Vector3(0, 1, 0), Vector3(0, 1, 0)),
          ],
          previousObjects: [
            prevPlane(Vector3(0, 1, 0), -1, cls: VectorClass.ground),
          ],
        );

    final a = fitLivePlanes(build(), voxelSizeMeters: 0.03);
    final b = fitLivePlanes(build(), voxelSizeMeters: 0.03);
    expect(a.length, b.length);
    for (var i = 0; i < a.length; i++) {
      expect(a[i].toJson(), b[i].toJson(), reason: 'object $i differs');
    }
  });

  test('liveFitVoxelSizeFor matches the setup sheet numbers per preset', () {
    expect(liveFitVoxelSizeFor(ScanPreset.room), 0.03);
    expect(liveFitVoxelSizeFor(ScanPreset.object), 0.005);
    expect(liveFitVoxelSizeFor(ScanPreset.outdoor), 0.05);
    expect(liveFitVoxelSizeFor(null), 0.03);
  });
}
