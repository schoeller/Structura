import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math_64.dart';

import 'package:structura/vectorize/live_overlay.dart';
import 'package:structura/vectorize/plane_objects.dart';

/// Unit tests for the Phase 3 live-overlay payload (lib/vectorize/
/// live_overlay.dart): outline concatenation, class codes, the alpha
/// rule (confidence, × 0.35 when stale — the ONE global dimmer is the
/// native renderer's OVERLAY_ALPHA), the skip rules, the empty/clear
/// payload, determinism — and the region-change ("updated") staleness rule
/// at the named 0.25 relative threshold.
void main() {
  /// A provisional plane object with a triangle outline around [centroid].
  PrimitiveObject obj(
    VectorClass cls,
    Vector3 centroid, {
    double confidence = 0.9,
    bool provisional = true,
    List<Vector3>? outline,
    int inlierCount = 500,
    String? id,
  }) {
    final n = switch (cls) {
      VectorClass.ground => Vector3(0, 1, 0),
      VectorClass.road => Vector3(0, 1, 0),
      VectorClass.wall => Vector3(1, 0, 0),
      VectorClass.sheetPile => Vector3(0, 0, 1),
      VectorClass.unclassifiedPlane => Vector3(0, 0, 1),
      VectorClass.ceiling => Vector3(0, 1, 0),
    }.normalized();
    return PrimitiveObject(
      id: id ?? 'live-p${cls.name}',
      cls: cls,
      kind: PrimitiveKind.plane,
      normal: n,
      d: n.dot(centroid),
      frame: PrimitiveFrame.fromNormal(n, centroid),
      outline: outline ??
          [
            centroid + Vector3(1, 0, 0),
            centroid + Vector3(-1, 0, 0),
            centroid + Vector3(0, 0, 1),
          ],
      inlierCount: inlierCount,
      inlierRatio: 0.9,
      extentCovered: 0.9,
      rmsMm: 1,
      confidence: confidence,
      provisional: provisional,
      sourcePass: provisional ? FitSource.live : FitSource.finalPass,
      fittedMesh: FittedMesh.processed,
      bboxExtent: Vector3(2, 2, 0.01),
    );
  }

  group('buildLiveOverlay', () {
    test('concatenates outlines in fit order with counts and class codes',
        () {
      final ground = obj(VectorClass.ground, Vector3(0, -1, 0));
      final wall = obj(VectorClass.wall, Vector3(2, 0, 0));
      final p = buildLiveOverlay([ground, wall]);

      expect(p.isEmpty, isFalse);
      expect(p.counts, [3, 3]);
      expect(p.classCodes, [0, 2]); // ground → 0, wall → 2
      expect(p.points, hasLength(18)); // 2 objects × 3 vertices × XYZ
      // First object's outline first, verbatim world-frame coordinates.
      expect(p.points[0], closeTo(1, 1e-6));
      expect(p.points[1], closeTo(-1, 1e-6));
      expect(p.points[2], closeTo(0, 1e-6));
      // The second object's outline starts exactly after the first's.
      expect(p.points[9], closeTo(3, 1e-6)); // wall centroid.x + 1
      expect(p.points[10], closeTo(0, 1e-6));
      expect(p.points[11], closeTo(0, 1e-6));
    });

    test('all five classes map to their contract codes', () {
      final p = buildLiveOverlay([
        obj(VectorClass.ground, Vector3.zero()),
        obj(VectorClass.road, Vector3.zero(), id: 'r'),
        obj(VectorClass.wall, Vector3.zero(), id: 'w'),
        obj(VectorClass.sheetPile, Vector3.zero(), id: 's'),
        obj(VectorClass.unclassifiedPlane, Vector3.zero(), id: 'u'),
      ]);
      expect(p.classCodes, [0, 1, 2, 3, 4]);
    });

    test('alpha = confidence, × 0.35 when the object is stale', () {
      final fresh = obj(VectorClass.wall, Vector3(2, 0, 0), confidence: 0.9);
      final stale = obj(VectorClass.wall, Vector3(-2, 0, 0), confidence: 0.9,
          id: 'stale-one',);
      final p = buildLiveOverlay([fresh, stale], staleIds: {'stale-one'});
      expect(p.alphas[0], closeTo(0.9, 1e-6));
      expect(
        p.alphas[1],
        closeTo(0.9 * kLiveOverlayStaleAlphaFactor, 1e-6), // 0.315
      );
    });

    test('alpha is clamped into 0..1 for degenerate confidence', () {
      final p = buildLiveOverlay([
        obj(VectorClass.wall, Vector3.zero(), confidence: 1.0),
        obj(VectorClass.wall, Vector3(1, 0, 0), confidence: -3, id: 'neg'),
        obj(VectorClass.wall, Vector3(2, 0, 0), confidence: double.nan,
            id: 'nan',),
      ]);
      expect(p.alphas[0], closeTo(1.0, 1e-6)); // confidence passes through
      expect(p.alphas[1], 0.0); // negative confidence clamps to 0
      expect(p.alphas[2], 0.0); // NaN confidence reads as 0
    });

    test('invalid objects are skipped: final pass, tiny outline, NaN '
        'coordinates — drawable ones still draw', () {
      final p = buildLiveOverlay([
        obj(
          VectorClass.wall,
          Vector3.zero(),
          provisional: false,
        ), // final pass
        obj(
          VectorClass.wall,
          Vector3(1, 0, 0),
          outline: [
            Vector3(0, 0, 0),
            Vector3(1, 0, 0),
          ],
        ), // only 2 vertices
        obj(
          VectorClass.wall,
          Vector3(2, 0, 0),
          outline: [
            Vector3(0, 0, 0),
            Vector3(1, 0, double.nan),
            Vector3(2, 0, 0),
          ],
        ), // non-finite coordinate
        obj(VectorClass.ground, Vector3(0, -1, 0)), // drawable
      ]);
      expect(p.counts, [3]);
      expect(p.classCodes, [0]);
    });

    test('no objects → the empty (clearing) payload', () {
      final p = buildLiveOverlay(const []);
      expect(p.isEmpty, isTrue);
      expect(p.points, hasLength(0));
      expect(p.counts, hasLength(0));
      expect(p.classCodes, hasLength(0));
      expect(p.alphas, hasLength(0));
      expect(LiveOverlayPayload.empty().isEmpty, isTrue);
    });

    test('deterministic: the same objects build a byte-identical payload',
        () {
      final objects = [
        obj(VectorClass.ground, Vector3(0, -1, 0)),
        obj(VectorClass.wall, Vector3(2, 0, 0)),
      ];
      final a = buildLiveOverlay(objects, staleIds: {'live-pwall'});
      final b = buildLiveOverlay(objects, staleIds: {'live-pwall'});
      expect(a.points, b.points);
      expect(a.counts, b.counts);
      expect(a.classCodes, b.classCodes);
      expect(a.alphas, b.alphas);
    });

    test('toChannelArgs carries the exact wire keys and typed lists', () {
      final args =
          buildLiveOverlay([obj(VectorClass.ground, Vector3.zero())])
              .toChannelArgs();
      expect(args.keys, containsAll(['points', 'counts', 'classCodes']));
      expect(args['points'], isA<Float32List>());
      expect(args['counts'], isA<Int32List>());
      expect(args['classCodes'], isA<Int32List>());
      expect(args['alphas'], isA<Float32List>());
    });
  });

  group('liveOverlayUpdatedIds (region-change staleness)', () {
    test('an inlier change beyond 25% (relative) labels the object updated',
        () {
      final before = [
        obj(VectorClass.ground, Vector3.zero(), inlierCount: 500),
        obj(VectorClass.wall, Vector3(2, 0, 0), inlierCount: 500,
            id: 'wall',),
      ];
      final after = [
        obj(VectorClass.ground, Vector3.zero(), inlierCount: 200), // −60%
        obj(VectorClass.wall, Vector3(2, 0, 0), inlierCount: 550,
            id: 'wall',), // +10%
      ];
      expect(liveOverlayUpdatedIds(before, after), {'live-pground'});
    });

    test('exactly at the threshold is NOT updated; new objects never are',
        () {
      final before = [
        obj(VectorClass.ground, Vector3.zero(), inlierCount: 400),
        obj(VectorClass.wall, Vector3(2, 0, 0), inlierCount: 100,
            id: 'wall',),
      ];
      final after = [
        obj(VectorClass.ground, Vector3.zero(), inlierCount: 500), // +25% flat
        obj(VectorClass.wall, Vector3(2, 0, 0), inlierCount: 999,
            id: 'wall',), // +899% → updated
        obj(VectorClass.sheetPile, Vector3(0, 0, 2), inlierCount: 50,
            id: 'new',), // no previous fit
      ];
      final updated = liveOverlayUpdatedIds(before, after);
      expect(updated, contains('wall'));
      expect(updated, isNot(contains('live-pground')));
      expect(updated, isNot(contains('new')));
    });

    test('a previous count of 0 with inliers now is the maximal change', () {
      final before = [obj(VectorClass.ground, Vector3.zero(), inlierCount: 0)];
      final after = [obj(VectorClass.ground, Vector3.zero(), inlierCount: 1)];
      expect(liveOverlayUpdatedIds(before, after), {'live-pground'});
    });

    test('named thresholds keep their contract values', () {
      expect(kLiveOverlayStaleAlphaFactor, 0.35);
      expect(kLiveOverlayUpdatedRelativeChange, 0.25);
      expect(kLiveOverlayLoopSeamDriftMeters, 0.10);
      expect(kLiveOverlayMinOutlineVertices, 3);
    });
  });
}
