import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math_64.dart';

import 'package:structura/vectorize/live_aim.dart';
import 'package:structura/vectorize/plane_objects.dart';

/// Unit tests for the aim-to-fit preview ([fitAimPlane]): selection along
/// the camera ray (window + radius), the minimum-points gate, the RMS
/// rejection, the fitter's ground/ceiling/wall classing, and the degenerate
/// inputs that must yield null instead of a bogus preview.
///
/// Test geometry: every cloud lies on a plane the camera ray actually
/// pierces, inside the selection cylinder — quarter/eighth steps stay exact
/// in float32, so good fits read ~0 RMS and inlier counts are exact.
void main() {
  /// Pack XYZ triples.
  Float32List pack(List<Vector3> pts) => Float32List.fromList(
        [for (final p in pts) ...[p.x, p.y, p.z]],
      );

  /// A grid on the vertical plane z = [z] facing the camera (the camera at
  /// the origin looks down −z): x/y across, quarter steps.
  List<Vector3> facingGrid({double z = -2.0}) => [
        for (var x = -0.8; x <= 0.8 + 1e-9; x += 0.2)
          for (var y = -0.8; y <= 0.8 + 1e-9; y += 0.2) Vector3(x, y, z),
      ];

  /// A grid on the horizontal plane y = [y] scanned from a camera at
  /// [cam] looking 45° down (or up — [forward] decides): a 45° cone keeps
  /// every grid point inside the selection cylinder.
  List<Vector3> floorGrid(double y, Vector3 cam, Vector3 forward) => [
        for (var x = -0.6; x <= 0.6 + 1e-9; x += 0.2)
          for (var z = -1.0; z >= -3.0 - 1e-9; z -= 0.25)
            Vector3(
              x,
              y,
              // Mirror z for the upward-facing camera so the grid sits in
              // FRONT of it either way (forward +y −z looks "up and away").
              forward.y > 0 ? z : z,
            ),
      ];

  final origin = Vector3.zero();
  final straightAhead = Vector3(0, 0, -1);
  final highCam = Vector3(0, 2, 0);
  final lookingDown = Vector3(0, -1, -1)..normalize();
  final lookingUp = Vector3(0, 1, -1)..normalize();

  group('selection along the ray', () {
    test('points behind the camera, too close, too far or off-radius are '
        'excluded; the surface inside the cylinder fits', () {
      final pts = [
        ...facingGrid(), // 9 × 9 = 81 inside the cylinder
        Vector3(0, 0, 1), // behind the camera (along < 0)
        Vector3(0, 0, -0.2), // too close (along < min 0.4)
        Vector3(0, 0, -7), // too far (along > max 6)
        Vector3(0, 3, -2), // off-radius (perp 3 m > 1.2)
      ];
      final aim = fitAimPlane(
        positions: pack(pts),
        cameraPosition: origin,
        cameraForward: straightAhead,
      );
      expect(aim, isNotNull);
      expect(aim!.inlierCount, 81);
      expect(aim.cls, VectorClass.wall);
    });

    test('the radius tightens the selection', () {
      // Dense facing grid (0.1 steps, 17 × 17 = 289) at radius 0.55: the
      // selection keeps the 97 points whose x² + y² ≤ 0.3025 — the four
      // (±0.5, ±0.5) corners and their nearest neighbours drop out.
      final dense = [
        for (var x = -0.8; x <= 0.8 + 1e-9; x += 0.1)
          for (var y = -0.8; y <= 0.8 + 1e-9; y += 0.1) Vector3(x, y, -2.0),
      ];
      final aim = fitAimPlane(
        positions: pack(dense),
        cameraPosition: origin,
        cameraForward: straightAhead,
        radiusMeters: 0.55,
      );
      expect(aim, isNotNull);
      expect(aim!.inlierCount, 97);
    });

    test('the distance window along the ray is honoured on both ends', () {
      // Three facing grids at 1 m, 2 m, 3 m; the window keeps the middle one.
      final pts = [
        ...facingGrid(z: -1),
        ...facingGrid(z: -2),
        ...facingGrid(z: -3),
      ];
      final aim = fitAimPlane(
        positions: pack(pts),
        cameraPosition: origin,
        cameraForward: straightAhead,
        minDistanceMeters: 1.5,
        maxDistanceMeters: 2.5,
      );
      expect(aim, isNotNull);
      expect(aim!.inlierCount, 81);
    });
  });

  group('gates', () {
    test('fewer than the minimum selected points → null; exactly the '
        'minimum fits', () {
      final grid = facingGrid();
      expect(
        fitAimPlane(
          positions: pack(grid.sublist(0, 59)),
          cameraPosition: origin,
          cameraForward: straightAhead,
        ),
        isNull,
        reason: '59 points is below the named minimum of 60',
      );
      expect(
        fitAimPlane(
          positions: pack(grid.sublist(0, 60)),
          cameraPosition: origin,
          cameraForward: straightAhead,
        ),
        isNotNull,
      );
    });

    test('an RMS residual above the maximum is rejected', () {
      // Alternating ±0.2 m of out-of-plane noise on the facing grid → RMS
      // exactly 0.2 m, far above the 0.08 m gate: a corrugated "surface" is
      // not a recognisable plane.
      final base = facingGrid();
      final pts = [
        for (var i = 0; i < base.length; i++)
          Vector3(base[i].x, base[i].y, base[i].z + (i.isEven ? 0.2 : -0.2)),
      ];
      expect(
        fitAimPlane(
          positions: pack(pts),
          cameraPosition: origin,
          cameraForward: straightAhead,
        ),
        isNull,
      );
    });
  });

  group('classing (the fitter\'s geometry rules)', () {
    test('a near-horizontal surface below the camera classes ground', () {
      final aim = fitAimPlane(
        positions: pack(floorGrid(0, highCam, lookingDown)),
        cameraPosition: highCam,
        cameraForward: lookingDown,
      );
      expect(aim, isNotNull);
      expect(aim!.cls, VectorClass.ground);
    });

    test('a near-horizontal surface above the camera classes ceiling', () {
      final aim = fitAimPlane(
        positions: pack(floorGrid(4, highCam, lookingUp)),
        cameraPosition: highCam,
        cameraForward: lookingUp,
      );
      expect(aim, isNotNull);
      expect(aim!.cls, VectorClass.ceiling);
    });

    test('a near-vertical surface classes wall', () {
      final aim = fitAimPlane(
        positions: pack(facingGrid()),
        cameraPosition: origin,
        cameraForward: straightAhead,
      );
      expect(aim!.cls, VectorClass.wall);
    });

    test('a tilted (neither horizontal nor vertical) surface stays '
        'unclassified', () {
      // 60° off vertical (asin|ny| = 60°): outside both 15° bands.
      final pts = <Vector3>[
        for (var a = -1.0; a <= 1.0 + 1e-9; a += 0.25)
          for (var b = -1.0; b <= 1.0 + 1e-9; b += 0.25)
            Vector3(0.866 * a, -0.5 * a, -2.0 + b),
      ];
      final aim = fitAimPlane(
        positions: pack(pts),
        cameraPosition: origin,
        cameraForward: straightAhead,
      );
      expect(aim, isNotNull);
      expect(aim!.cls, VectorClass.unclassifiedPlane);
    });

    test('the tilt thresholds follow the passed options', () {
      // A plane tilted 10° from vertical (asin|ny| = 10°): a wall by the
      // default 15° band, but with wallMaxTiltDeg tightened to 5° it falls
      // through to unclassified.
      const sin10 = 0.17364817766693033;
      const cos10 = 0.984807753012208;
      final pts = <Vector3>[
        for (var a = -1.0; a <= 1.0 + 1e-9; a += 0.25)
          for (var b = -1.0; b <= 1.0 + 1e-9; b += 0.25)
            Vector3(sin10 * a, -cos10 * a, -2.0 + b),
      ];
      final o = PlaneFitOptions()..wallMaxTiltDeg = 5.0;
      final aim = fitAimPlane(
        positions: pack(pts),
        cameraPosition: origin,
        cameraForward: straightAhead,
        options: o,
      );
      expect(aim, isNotNull);
      expect(aim!.cls, VectorClass.unclassifiedPlane);
    });
  });

  group('the returned preview object', () {
    test('is a provisional live plane with the aim id, honest RMS and a '
        'closed on-plane outline', () {
      final aim = fitAimPlane(
        positions: pack(facingGrid()),
        cameraPosition: origin,
        cameraForward: straightAhead,
      )!;
      expect(aim.id, 'aim');
      expect(aim.provisional, isTrue);
      expect(aim.sourcePass, FitSource.live);
      expect(aim.kind, PrimitiveKind.plane);
      expect(aim.rmsMm, lessThan(1e-2)); // float32-exact grid → ~0
      expect(aim.inlierRatio, 1.0);
      expect(aim.confidence, closeTo(1.0, 1e-6)); // flat against the 0.08 gate

      // The outline is closed (≥ 3 vertices) and lies ON the fitted plane.
      expect(aim.outline.length, greaterThanOrEqualTo(3));
      for (final p in aim.outline) {
        final s = aim.normal.x * p.x +
            aim.normal.y * p.y +
            aim.normal.z * p.z -
            aim.d;
        expect(s.abs(), lessThan(1e-4));
      }
      // The normal is unit and perpendicular to the facing plane.
      expect(aim.normal.length, closeTo(1.0, 1e-6));
      expect(aim.normal.z.abs(), closeTo(1.0, 1e-6));
      // In-plane extents: 1.6 m across both axes; ~0 thickness.
      expect(aim.bboxExtent.x, closeTo(1.6, 1e-3));
      expect(aim.bboxExtent.y, closeTo(1.6, 1e-3));
      expect(aim.bboxExtent.z, lessThan(1e-3));
    });

    test('confidence degrades with the RMS while the fit still passes', () {
      // Out-of-plane bend on the facing grid (z += sag·x²): still well under
      // the 0.08 m gate, but measurably less flat than the exact grid.
      List<Vector3> bent(double sag) => [
            for (var x = -0.8; x <= 0.8 + 1e-9; x += 0.2)
              for (var y = -0.8; y <= 0.8 + 1e-9; y += 0.2)
                Vector3(x, y, -2.0 + sag * x * x),
          ];
      final flat = fitAimPlane(
        positions: pack(bent(0.0)),
        cameraPosition: origin,
        cameraForward: straightAhead,
      )!;
      final curved = fitAimPlane(
        positions: pack(bent(0.05)),
        cameraPosition: origin,
        cameraForward: straightAhead,
      )!;
      expect(curved, isNotNull);
      expect(flat.confidence, 1.0);
      expect(curved.confidence, lessThan(flat.confidence));
      expect(curved.confidence, greaterThan(0.0));
    });
  });

  group('degenerate input', () {
    test('all points coinciding → null (degenerate covariance)', () {
      expect(
        fitAimPlane(
          positions: pack(
            List.filled(80, Vector3(0, 0, -2)),
          ),
          cameraPosition: origin,
          cameraForward: straightAhead,
        ),
        isNull,
      );
    });

    test('collinear selection → null (no closed outline)', () {
      final pts = [
        for (var i = 0; i < 80; i++) Vector3(0, 0, -1.0 - i * 0.05),
      ];
      expect(
        fitAimPlane(
          positions: pack(pts),
          cameraPosition: origin,
          cameraForward: straightAhead,
        ),
        isNull,
      );
    });

    test('empty, truncated, non-finite and nonsensical inputs → null', () {
      expect(
        fitAimPlane(
          positions: Float32List(0),
          cameraPosition: origin,
          cameraForward: straightAhead,
        ),
        isNull,
      );
      // Not a whole number of XYZ triples.
      expect(
        fitAimPlane(
          positions: Float32List(61),
          cameraPosition: origin,
          cameraForward: straightAhead,
        ),
        isNull,
      );
      // Non-finite point coordinates never select: below the minimum.
      final bad = Float32List(81 * 3);
      for (var i = 0; i < bad.length; i++) {
        bad[i] = i == 4 ? double.nan : 1.0;
      }
      expect(
        fitAimPlane(
          positions: bad,
          cameraPosition: origin,
          cameraForward: straightAhead,
        ),
        isNull,
      );
      // A degenerate ray.
      expect(
        fitAimPlane(
          positions: pack(facingGrid()),
          cameraPosition: origin,
          cameraForward: Vector3.zero(),
        ),
        isNull,
      );
      // A NaN camera would sneak points through NaN comparisons — guarded.
      expect(
        fitAimPlane(
          positions: pack(facingGrid()),
          cameraPosition: Vector3(double.nan, 0, 0),
          cameraForward: straightAhead,
        ),
        isNull,
      );
      // An inverted or zero-size distance window.
      expect(
        fitAimPlane(
          positions: pack(facingGrid()),
          cameraPosition: origin,
          cameraForward: straightAhead,
          minDistanceMeters: 6.0,
          maxDistanceMeters: 0.4,
        ),
        isNull,
      );
      expect(
        fitAimPlane(
          positions: pack(facingGrid()),
          cameraPosition: origin,
          cameraForward: straightAhead,
          radiusMeters: 0,
        ),
        isNull,
      );
    });
  });

  test('the HUD label maps every class to one short word', () {
    expect(aimClassLabel(VectorClass.ground), 'Ground');
    expect(aimClassLabel(VectorClass.ceiling), 'Ceiling');
    expect(aimClassLabel(VectorClass.wall), 'Wall');
    expect(aimClassLabel(VectorClass.sheetPile), 'Sheet pile');
    expect(aimClassLabel(VectorClass.road), 'Road');
    expect(aimClassLabel(VectorClass.unclassifiedPlane), 'Plane');
  });
}
