import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:structura/model/scan.dart';
import 'package:structura/vectorize/plane_fit.dart';
import 'package:structura/vectorize/plane_objects.dart';

/// Regression for the pipe acceptance stage on a scene shaped like the
/// trenchtwin `two-pipes` scan: two half-cylinder pipes of DIFFERENT
/// radii rest on one floor so close that their curved cells mark into
/// ONE connected component (measured on the real scan: both pipes plus
/// the floor junction search as a single 1840-cell component). The
/// component is searched seed by seed, so every seed block near the
/// junction mixes pipe arc, floor seat and the neighbour pipe.
///
/// Both pipes must still be accepted, the floor must keep its points
/// (the annulus tolerance sweeps the seat and the strip beside each
/// pipe into every candidate shell — a fit that masks them shreds the
/// floor into phantom fragments), and nothing may seed phantom walls.
class _Builder {
  final List<double> pos = [];
  final List<int> idx = [];

  void grid({
    required List<double> origin,
    required List<double> uAxis,
    required List<double> vAxis,
    required int stepsU,
    required int stepsV,
  }) {
    final ids = List.generate(
      stepsU + 1,
      (_) => List<int>.filled(stepsV + 1, 0),
    );
    for (var i = 0; i <= stepsU; i++) {
      for (var j = 0; j <= stepsV; j++) {
        ids[i][j] = pos.length ~/ 3;
        pos
          ..add(origin[0] + uAxis[0] * i + vAxis[0] * j)
          ..add(origin[1] + uAxis[1] * i + vAxis[1] * j)
          ..add(origin[2] + uAxis[2] * i + vAxis[2] * j);
      }
    }
    for (var i = 0; i < stepsU; i++) {
      for (var j = 0; j < stepsV; j++) {
        final a = ids[i][j], b = ids[i + 1][j];
        final c = ids[i][j + 1], d = ids[i + 1][j + 1];
        // Winding flipped relative to the raw quad order so the derived
        // vertex normals face UP, out of the floor — the orientation a
        // scanned surface carries. The raw order winds them INTO the
        // ground (u × v = +x × +z = −y), and the pipe mask's outward-
        // facing capture would then sweep this floor's seat ring in.
        idx
          ..add(a)
          ..add(c)
          ..add(b)
          ..add(c)
          ..add(d)
          ..add(b);
      }
    }
  }

  /// One half-cylinder pipe along x: seat line z = [zC] on the floor,
  /// crest vertically above it, arc bulging toward [sign] z — the shape
  /// of a pipe resting on a trench floor as scanned. [jitter] metres of
  /// fixed-seed noise roughens the surface (the measured scans carry
  /// ~35° of normal noise on their pipes — derived normals scatter the
  /// same way here); without it the exact analytic cylinder fits its
  /// own seeds exactly and the acceptance bug under test never engages.
  void pipe({
    required double zC,
    required double r,
    required double sign,
    double jitter = 0,
  }) {
    final noise = jitter == 0 ? null : math.Random(7);
    final ids = List.generate(76, (_) => List<int>.filled(11, 0));
    for (var i = 0; i <= 75; i++) {
      for (var j = 0; j <= 10; j++) {
        ids[i][j] = pos.length ~/ 3;
        double dx = 0, dy = 0, dz = 0;
        if (noise != null) {
          dx = (noise.nextDouble() - 0.5) * 2 * jitter;
          dy = (noise.nextDouble() - 0.5) * 2 * jitter;
          dz = (noise.nextDouble() - 0.5) * 2 * jitter;
        }
        pos
          ..add(3.0 * i / 75 + dx)
          ..add(r + r * math.cos(math.pi * j / 10) + dy)
          ..add(zC + sign * r * math.sin(math.pi * j / 10) + dz);
      }
    }
    for (var i = 0; i < 75; i++) {
      for (var j = 0; j < 10; j++) {
        final a = ids[i][j], b = ids[i + 1][j];
        final c = ids[i][j + 1], d = ids[i + 1][j + 1];
        // The +z arc winds its quads INWARD (u × v = +x × +z faces into
        // the axis) — flipped here so both pipes derive OUTWARD-facing
        // normals, the orientation a scanned surface carries; the −z arc
        // (sign < 0) already winds outward.
        if (sign > 0) {
          idx
            ..add(a)
            ..add(c)
            ..add(b)
            ..add(c)
            ..add(d)
            ..add(b);
        } else {
          idx
            ..add(a)
            ..add(b)
            ..add(c)
            ..add(b)
            ..add(d)
            ..add(c);
        }
      }
    }
  }

  int get vertexCount => pos.length ~/ 3;

  MeshData mesh() => MeshData(
        positions: Float32List.fromList(pos),
        indices: Uint32List.fromList(idx),
      );
}

void main() {
  test('two pipes sharing one marked component are both accepted', () {
    final b = _Builder();
    b.grid(
      origin: [0, 0, 0],
      uAxis: [0.05, 0, 0],
      vAxis: [0, 0, 0.05],
      stepsU: 80,
      stepsV: 80,
    );
    final groundVerts = b.vertexCount;
    // A thinner, tighter analogue of the measured two-pipes scene (pipes
    // of R 0.055 and R 0.08, axes 0.53 m apart, joined through the floor
    // strip between them): here R 0.040 and R 0.056 with centres 0.12 m
    // apart, so the arcs of the two half-pipes come within one voxel of
    // each other and the component cannot split — the failure this test
    // guards is the MERGED search, not two independent pipes (those the
    // detector always found).
    b.pipe(zC: 2.00, r: 0.040, sign: 1, jitter: 0.004);
    b.pipe(zC: 2.12, r: 0.056, sign: -1, jitter: 0.004);
    final pipeVerts = b.vertexCount - groundVerts;
    final res = fitPlanes(b.mesh(), const [], scanId: 'two-pipes-merge');

    final claimed = res.objects.fold(0, (s, o) => s + o.inlierCount);
    expect(
      claimed +
          res.unclaimedPointCount +
          res.removedOutlierCount +
          res.pipePointCount,
      res.pointCount,
      reason: 'pointCount = claimed + unclaimed + removedOutliers + '
          'pipePoints must hold exactly',
    );
    expect(
      res.pipePointCount,
      greaterThan((pipeVerts * 0.9).round()),
      reason: 'both pipes of the merged component must be accepted, '
          'not just the larger one ($pipeVerts pipe vertices built)',
    );
    // The mask may hold a few boundary points (the measured clean fit
    // over-masks 16 of 1672, ~1%: seat-adjacent vertices whose derived
    // normals lean far enough toward the radial direction), but a fit
    // that walks its radius outward wraps the floor seat and the strip
    // beside the pipes and over-masks 315 (~19%) — the floor-sweep
    // signature. The guard sits between, at 3.5%.
    expect(
      res.pipePointCount,
      lessThanOrEqualTo(pipeVerts + 60),
      reason: 'the pipe mask must hold pipe surface, not the floor seat '
          'and the strip the annulus tolerance sweeps in',
    );
    expect(
      res.objects.where((o) => o.cls == VectorClass.wall),
      isEmpty,
      reason: 'pipes on a bare floor must not seed phantom walls',
    );
    final grounds = res.objects.where((o) => o.cls == VectorClass.ground);
    expect(grounds, isNotEmpty);
    final groundInliers = grounds.fold(0, (s, o) => s + o.inlierCount);
    expect(
      groundInliers,
      greaterThan((groundVerts * 0.8).round()),
      reason: 'the floor under both pipes must survive as one plane — '
          'a fit that swallows the seat and the strip beside the pipes '
          'shreds it into phantom fragments',
    );
  });
}
