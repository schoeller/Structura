import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math_64.dart';

import 'package:structura/model/scan.dart';
import 'package:structura/vectorize/coverage_verdict.dart';
import 'package:structura/vectorize/plane_objects.dart';

/// Unit tests for the Phase 2 coverage verdict (lib/vectorize/
/// coverage_verdict.dart): every rule, the priority order, the direction
/// naming relative to the camera yaw, and the honesty contract (never a
/// percentage, never the word "accuracy"). All thresholds are constants of
/// the module — the tests pin their documented values.
void main() {
  var nextId = 0;

  // A plane object at a world-frame centroid; bearing 0° = ahead of the
  // start pose, +X = right (90°), 180° = behind.
  PrimitiveObject plane(
    VectorClass cls, {
    Vector3? normal,
    Vector3? centroid,
    double extent = 0.9,
    double confidence = 0.9,
  }) {
    final n = (normal ?? Vector3(0, 1, 0)).normalized();
    return PrimitiveObject(
      id: 'live-p${nextId++}',
      cls: cls,
      kind: PrimitiveKind.plane,
      normal: n,
      d: n.dot(centroid ?? Vector3.zero()),
      frame: PrimitiveFrame.fromNormal(n, centroid ?? Vector3.zero()),
      outline: const [],
      inlierCount: 100,
      inlierRatio: 0.9,
      extentCovered: extent,
      rmsMm: 1,
      confidence: confidence,
      provisional: true,
      sourcePass: FitSource.live,
      fittedMesh: FittedMesh.processed,
      bboxExtent: Vector3(2, 2, 0.01),
    );
  }

  PrimitiveObject ground() =>
      plane(VectorClass.ground, centroid: Vector3(0, -1, 0));
  PrimitiveObject ceiling() =>
      plane(VectorClass.unclassifiedPlane, centroid: Vector3(0, 1, 0));

  /// A wall whose centroid sits at a world position; |ny| ≈ 0 → vertical.
  PrimitiveObject wallAt(Vector3 centroid, {double? extent, double? conf}) =>
      plane(
        VectorClass.wall,
        normal: Vector3(0, 0, -1),
        centroid: centroid,
        extent: extent ?? 0.9,
        confidence: conf ?? 0.9,
      );

  const fullSectors = <double>[0.5, 0.5, 0.5, 0.5, 0.5, 0.5, 0.5, 0.5];

  CoverageVerdict judge(
    List<PrimitiveObject> objects, {
    List<double> sectors = fullSectors,
    double yaw = 0,
    double floor = 0,
    double ceiling = 0,
    ScanPreset? preset = ScanPreset.room,
  }) =>
      verdict(
        objects: objects,
        sectorCoverage: sectors,
        cameraYawDeg: yaw,
        floorCoverage: floor,
        ceilingCoverage: ceiling,
        preset: preset,
      );

  test('nothing fitted yet → point the phone down', () {
    final v = judge(const []);
    expect(v.status, CoverageStatus.keepScanning);
    expect(v.reason, 'Nothing captured of the floor yet — point the phone '
        'down');
  });

  test('floor observed but not resolved into a plane yet says so', () {
    final v = judge(const [], floor: 0.5);
    expect(v.reason,
        'The floor has not resolved into a plane yet — keep moving slowly.',);
  });

  test('ground but no wall → point at a wall', () {
    final v = judge([ground()]);
    expect(v.status, CoverageStatus.keepScanning);
    expect(
      v.reason,
      'No walls captured yet — point at a wall and move slowly sideways',
    );
  });

  test('no ceiling after walls → tilt up; and the unresolved-ceiling '
      'variant when the native score says the ceiling was seen', () {
    final walls = [
      wallAt(Vector3(0, 0, -3)),
      wallAt(Vector3(3, 0, 0)),
      wallAt(Vector3(-3, 0, 0)),
    ];
    expect(judge([ground(), ...walls]).reason,
        'No ceiling captured yet — tilt the phone up.',);
    expect(judge([ground(), ...walls], ceiling: 0.5).reason,
        'The ceiling has not resolved into a plane yet — keep moving slowly.',);
  });

  test('a partly captured wall is named by its side relative to the camera',
      () {
    final partial = wallAt(Vector3(0, 0, -3), extent: 0.2);
    expect(judge([ground(), wallAt(Vector3(3, 0, 0)), partial]).reason,
        'The wall ahead is only partly captured',);
  });

  test('direction naming: left, right and behind at yaw 0', () {
    List<PrimitiveObject> scene(Vector3 c) =>
        [ground(), wallAt(Vector3(0, 0, -3)), wallAt(c, extent: 0.2)];

    expect(judge(scene(Vector3(-3, 0, 0))).reason,
        'The wall to your left is only partly captured',);
    expect(judge(scene(Vector3(3, 0, 0))).reason,
        'The wall to your right is only partly captured',);
    expect(judge(scene(Vector3(0, 0, 3))).reason,
        'The wall behind you is only partly captured',);
  });

  test('direction naming rotates with cameraYawDeg (facing +X now)', () {
    // Facing bearing 90° (+X): +X is ahead, 0° is to the left, 270° behind.
    List<PrimitiveObject> scene(Vector3 partialCentroid) => [
          ground(),
          wallAt(Vector3(0, 0, -3)), // bearing 0
          wallAt(partialCentroid, extent: 0.2),
        ];

    expect(judge(scene(Vector3(3, 0, 0)), yaw: 90).reason,
        'The wall ahead is only partly captured',); // bearing 90
    expect(judge(scene(Vector3(-3, 0, 0)), yaw: 90).reason,
        'The wall behind you is only partly captured',); // bearing 270
    expect(judge(scene(Vector3(3, 0, 3)), yaw: 90).reason,
        'The wall to your right is only partly captured',); // bearing 135
    expect(judge(scene(Vector3(3, 0, -3)), yaw: 90).reason,
        'The wall to your left is only partly captured',); // bearing 45
  });

  test('the most complete partial wall wins the naming', () {
    final scene = [
      ground(),
      wallAt(Vector3(0, 0, -3)),
      wallAt(Vector3(0, 0, 3), extent: 0.2), // behind, barely started
      wallAt(Vector3(3, 0, 0), extent: 0.55), // right, nearly done
    ];
    expect(judge(scene).reason,
        'The wall to your right is only partly captured',);
  });

  test('a wall below the extent or confidence gate is NOT captured — the '
      'boundaries are the named constants', () {
    // Three walls where the third just misses the extent gate → it is a
    // partial wall, and naming it outranks counting walls.
    final shortExtent = [
      ground(),
      wallAt(Vector3(0, 0, -3)),
      wallAt(Vector3(3, 0, 0)),
      wallAt(Vector3(-3, 0, 0), extent: kVerdictMinExtentCaptured - 0.01),
    ];
    expect(judge(shortExtent).reason,
        'The wall to your left is only partly captured',);

    // … and just misses the confidence gate.
    final lowConfidence = [
      ground(),
      wallAt(Vector3(0, 0, -3)),
      wallAt(Vector3(3, 0, 0)),
      wallAt(Vector3(-3, 0, 0), conf: kVerdictMinConfidence - 0.01),
    ];
    expect(judge(lowConfidence).reason,
        'The wall to your left is only partly captured',);

    // Exactly at both gates the wall IS captured.
    final atGates = [
      ground(),
      ceiling(),
      wallAt(Vector3(0, 0, -3)),
      wallAt(Vector3(3, 0, 0)),
      wallAt(Vector3(-3, 0, 0),
          extent: kVerdictMinExtentCaptured, conf: kVerdictMinConfidence,),
    ];
    expect(judge(atGates).status, CoverageStatus.enough);
  });

  test('an empty sector is named by its side relative to the camera', () {
    // Without a ceiling: the empty sector must win over the missing-ceiling
    // rule (priority: sector before ceiling).
    final noCeiling = [
      ground(),
      wallAt(Vector3(0, 0, -3)),
      wallAt(Vector3(3, 0, 0)),
      wallAt(Vector3(-3, 0, 0)),
    ];
    List<double> sectorsWith(int lowIndex) => List<double>.generate(
          8,
          (i) => i == lowIndex ? 0.1 : 0.5,
        );

    // Sector 4 covers [180°, 225°) — behind at yaw 0.
    expect(judge(noCeiling, sectors: sectorsWith(4)).reason,
        'Nothing captured behind you yet',);
    expect(judge(noCeiling, sectors: sectorsWith(0)).reason,
        'Nothing captured ahead of you yet',);
    expect(judge(noCeiling, sectors: sectorsWith(2)).reason,
        'Nothing captured to your right yet',);
    expect(judge(noCeiling, sectors: sectorsWith(6)).reason,
        'Nothing captured to your left yet',);

    // The same low sector reads differently once the camera turns: sector 2
    // (centre 112.5°) at yaw 90 is straight ahead.
    final complete = [...noCeiling, ceiling()];
    expect(judge(complete, sectors: sectorsWith(2), yaw: 90).reason,
        'Nothing captured ahead of you yet',);
  });

  test('all-zero sectors are "too early to steer" — the sector rule is '
      'skipped', () {
    final scene = [
      ground(),
      wallAt(Vector3(0, 0, -3)),
      wallAt(Vector3(3, 0, 0)),
      wallAt(Vector3(-3, 0, 0)),
    ];
    expect(judge(scene, sectors: List<double>.filled(8, 0)).reason,
        'No ceiling captured yet — tilt the phone up.',);
  });

  test('enough: floor, ceiling and walls on all sides', () {
    final v = judge([
      ground(),
      ceiling(),
      wallAt(Vector3(0, 0, -3)),
      wallAt(Vector3(3, 0, 0)),
      wallAt(Vector3(-3, 0, 0)),
    ]);
    expect(v.status, CoverageStatus.enough);
    expect(v.reason, 'Enough for a room: floor, ceiling and walls on all '
        'sides.');
  });

  test('enough without sector data says the sector rule was skipped', () {
    final v = judge(
      [
        ground(),
        ceiling(),
        wallAt(Vector3(0, 0, -3)),
        wallAt(Vector3(3, 0, 0)),
        wallAt(Vector3(-3, 0, 0)),
      ],
      sectors: const [],
    );
    expect(v.status, CoverageStatus.enough);
    expect(
      v.reason,
      'Enough for a room: floor, ceiling and walls captured (direction '
      'coverage unavailable).',
    );
  });

  test('a sheet-pile candidate counts as a wall (it is one)', () {
    final pile = plane(
      VectorClass.sheetPile,
      normal: Vector3(0, 0, -1),
      centroid: Vector3(-3, 0, 0),
    );
    final v = judge([
      ground(),
      ceiling(),
      wallAt(Vector3(0, 0, -3)),
      wallAt(Vector3(3, 0, 0)),
      pile,
    ]);
    expect(v.status, CoverageStatus.enough);
  });

  test('two captured walls hold the verdict back with a count, not a '
      'percentage', () {
    final v = judge([
      ground(),
      ceiling(),
      wallAt(Vector3(0, 0, -3)),
      wallAt(Vector3(3, 0, 0)),
    ]);
    expect(v.status, CoverageStatus.keepScanning);
    expect(v.reason, 'Keep scanning: 2 of $kVerdictMinWallsForRoom walls '
        'captured so far.');
  });

  test('non-room presets are not judged by room rules', () {
    for (final preset in [ScanPreset.object, ScanPreset.outdoor]) {
      final v = judge(
        [
          ground(),
          ceiling(),
          wallAt(Vector3(0, 0, -3)),
          wallAt(Vector3(3, 0, 0)),
          wallAt(Vector3(-3, 0, 0)),
        ],
        preset: preset,
      );
      expect(v.status, CoverageStatus.keepScanning);
      expect(v.reason, 'Live object fitting judges Room scans only.');
    }
  });

  test('honesty contract: no percentage, no "accuracy", one sentence', () {
    final reasons = <String>[
      judge(const []).reason,
      judge(const [], floor: 0.5).reason,
      judge([ground()]).reason,
      judge([ground(), wallAt(Vector3(0, 0, -3), extent: 0.2)]).reason,
      judge([ground(), ceiling()]).reason,
      judge(
        [
          ground(),
          ceiling(),
          wallAt(Vector3(0, 0, -3)),
          wallAt(Vector3(3, 0, 0)),
        ],
      ).reason,
      judge(
        [
          ground(),
          ceiling(),
          wallAt(Vector3(0, 0, -3)),
          wallAt(Vector3(3, 0, 0)),
          wallAt(Vector3(-3, 0, 0)),
        ],
      ).reason,
      judge(
        [
          ground(),
          ceiling(),
          wallAt(Vector3(0, 0, -3)),
          wallAt(Vector3(3, 0, 0)),
          wallAt(Vector3(-3, 0, 0)),
        ],
        sectors: const [],
      ).reason,
    ];
    for (final r in reasons) {
      expect(r.contains('%'), isFalse, reason: r);
      expect(r.toLowerCase().contains('accuracy'), isFalse, reason: r);
    }
  });
}
