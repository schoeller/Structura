import 'dart:math' as math;
import 'dart:typed_data';

import 'package:vector_math/vector_math_64.dart';

import 'plane_fit.dart' show weightedPlaneFit;
import 'plane_objects.dart';

/// vectorize/live_aim — the AIM-TO-FIT preview (live capture).
///
/// The "point at a surface and see it recognised instantly" behaviour: while
/// the capture screen receives live snapshots, [fitAimPlane] selects the
/// points in a narrow cylinder around the camera's view ray and fits ONE
/// plane to them — a cheap, single-surface preview that lands in the same
/// event tick the snapshot arrives, well before (and independent of) the full
/// live fit and its confidence. The result is a provisional
/// [PrimitiveObject] with id [aimObjectId] that the HUD draws at a fixed,
/// strong opacity and never confuses with the fitted objects: the aim plane
/// is a preview only — it never replaces the live or final fits.
///
/// Pipeline (all pure, deterministic, exception-free):
///   1. Select: every point whose perpendicular distance to the camera ray
///      is at most [aimRadiusMeters] and whose distance ALONG the ray lies
///      in [[aimMinDistanceMeters], [aimMaxDistanceMeters]] — the half-line
///      in front of the camera, not the full line. Non-finite points never
///      select.
///   2. Gate: fewer than [aimMinPoints] selected points → null. A handful of
///      points can "fit" anything; the gate is what makes the preview mean
///      "a surface is there".
///   3. Fit: ONE weighted least-squares plane over the selection via the
///      Phase 1 fitter's public [weightedPlaneFit] (uniform weights — the
///      snapshot carries no per-point confidence).
///   4. Reject: a degenerate fit (coinciding points → zero normal) or an RMS
///      residual above [aimMaxRmsMeters] → null. A preview that is not flat
///      is not a preview, it is noise.
///   5. Shape: the outline is the convex hull of the selection projected
///      into the plane basis (written back as scan-frame points); the class
///      follows the fitter's geometry rules exactly — near-horizontal below
///      the reference height → ground, at or above it → ceiling
///      ([VectorClass.ceiling]), near-vertical → wall, else
///      unclassifiedPlane. The ground/ceiling reference is the midpoint of
///      the selection's vertical bounds EXTENDED to include the camera
///      height: a flat floor fills the whole aim cylinder with one height,
///      and without the camera the strict comparison would strand a pure
///      floor selection on the ceiling side (and vice versa). The two tilt
///      thresholds come from [PlaneFitOptions] (defaults
///      [aimGroundMaxTiltDeg]/[aimWallMaxTiltDeg] — the fitter's own 15°).
///
/// No Flutter imports, no I/O, no clock — safe to run on the event tick
/// (or in an isolate) like every module under lib/vectorize/.

// ── thresholds (unvalidated until device-tested) ─────────────────────────────

/// Fewer selected points than this → null: the minimum sample that makes a
/// plane preview meaningful. Unvalidated until device-tested.
const int aimMinPoints = 60;

/// RMS signed-distance residual (metres) above which the fit is rejected —
/// an 8 cm "flat" surface is not a recognisable plane. Unvalidated until
/// device-tested.
const double aimMaxRmsMeters = 0.08;

/// Selection cylinder radius around the camera ray (metres): how far off the
/// view centre a surface may sit and still be "what the user points at".
/// Unvalidated until device-tested.
const double aimRadiusMeters = 1.2;

/// Nearest distance along the ray that selects (metres): the phone's own
/// near-field junk must not seed the preview. Unvalidated until
/// device-tested.
const double aimMinDistanceMeters = 0.4;

/// Farthest distance along the ray that selects (metres): beyond the depth
/// sensor's usable range the points are noise. Unvalidated until
/// device-tested.
const double aimMaxDistanceMeters = 6.0;

/// Ground tilt threshold (degrees from vertical, asin|ny|) — replicated from
/// the fitter's classing ([PlaneFitOptions.defaultGroundMaxTiltDeg]); a
/// caller passing [PlaneFitOptions] gets exactly the fitter's value.
const double aimGroundMaxTiltDeg = PlaneFitOptions.defaultGroundMaxTiltDeg;

/// Wall tilt threshold (degrees from vertical, asin|ny|) — replicated from
/// the fitter's classing ([PlaneFitOptions.defaultWallMaxTiltDeg]).
const double aimWallMaxTiltDeg = PlaneFitOptions.defaultWallMaxTiltDeg;

/// The aim preview's fixed object id. Provisional and never persisted — a
/// debug handle, like the live fit's `live-pN` ids.
const String aimObjectId = 'aim';

/// Short HUD label for an aim object's class ("Wall · flat within 12 mm …").
/// Deliberately NOT persistence.dart's `vectorClassLabel` report wording —
/// the aim line is one short word per class.
String aimClassLabel(VectorClass cls) => switch (cls) {
      VectorClass.ground => 'Ground',
      VectorClass.road => 'Road',
      VectorClass.wall => 'Wall',
      VectorClass.sheetPile => 'Sheet pile',
      VectorClass.ceiling => 'Ceiling',
      VectorClass.unclassifiedPlane => 'Plane',
    };

// ── the fit ──────────────────────────────────────────────────────────────────

/// Fit the one surface the camera is pointing at.
///
/// [positions] are packed float32 XYZ triples in the scan world frame (the
/// live stream's feature points, or the decimated snapshot when a build
/// sends no separate feature stream). [cameraPosition]/[cameraForward] are
/// the snapshot's camera pose in the same frame; the forward direction is
/// normalised here, so it only needs to be non-zero and finite.
///
/// Returns null — never throws — when the input is malformed, the selection
/// holds fewer than [aimMinPoints] points, the fit is degenerate, or the RMS
/// residual exceeds [aimMaxRmsMeters]. See the module doc for the pipeline.
PrimitiveObject? fitAimPlane({
  required Float32List positions,
  required Vector3 cameraPosition,
  required Vector3 cameraForward,
  double radiusMeters = aimRadiusMeters,
  double minDistanceMeters = aimMinDistanceMeters,
  double maxDistanceMeters = aimMaxDistanceMeters,
  PlaneFitOptions? options,
}) {
  // A degenerate ray or a nonsensical window selects nothing — and a NaN
  // camera must not sneak points through NaN comparisons below.
  final forwardLength = cameraForward.length;
  if (!forwardLength.isFinite || forwardLength <= 1e-9) return null;
  if (!cameraPosition.x.isFinite ||
      !cameraPosition.y.isFinite ||
      !cameraPosition.z.isFinite) {
    return null;
  }
  if (!(radiusMeters > 0) ||
      !(minDistanceMeters >= 0) ||
      !(maxDistanceMeters > minDistanceMeters)) {
    return null;
  }
  if (positions.length < 3 || positions.length % 3 != 0) return null;
  final fx = cameraForward.x / forwardLength;
  final fy = cameraForward.y / forwardLength;
  final fz = cameraForward.z / forwardLength;
  final radius2 = radiusMeters * radiusMeters;

  // 1. Select the cylinder around the view ray.
  final selected = <int>[];
  var minY = double.infinity, maxY = -double.infinity;
  final count = positions.length ~/ 3;
  for (var v = 0; v < count; v++) {
    final px = positions[v * 3];
    final py = positions[v * 3 + 1];
    final pz = positions[v * 3 + 2];
    if (!px.isFinite || !py.isFinite || !pz.isFinite) continue;
    final vx = px - cameraPosition.x;
    final vy = py - cameraPosition.y;
    final vz = pz - cameraPosition.z;
    final along = vx * fx + vy * fy + vz * fz;
    if (along < minDistanceMeters || along > maxDistanceMeters) continue;
    final length2 = vx * vx + vy * vy + vz * vz;
    final perp2 = math.max(0.0, length2 - along * along);
    if (perp2 > radius2) continue;
    selected.add(v);
    if (py < minY) minY = py;
    if (py > maxY) maxY = py;
  }

  // 2. Not enough surface in the aim → nothing to recognise.
  if (selected.length < aimMinPoints) return null;

  // 3. One weighted least-squares plane over the selection (the fitter's
  //    public hook; uniform weights — no confidence channel on the wire).
  final o = options ?? PlaneFitOptions();
  final fit = weightedPlaneFit(positions, selected);
  final n = fit.normal;
  final len = n.length;
  if (!len.isFinite || len <= 0) return null; // degenerate (coinciding points)
  n.scale(1 / len);
  final centroid = fit.centroid;
  final d = n.x * centroid.x + n.y * centroid.y + n.z * centroid.z;

  // 4. Honest flatness gate: RMS over ALL selected points — the fit must
  //    explain the whole aim, not a cherry-picked subset.
  var sumSq = 0.0;
  var sMin = double.infinity, sMax = -double.infinity;
  for (final v in selected) {
    final s = n.x * positions[v * 3] +
        n.y * positions[v * 3 + 1] +
        n.z * positions[v * 3 + 2] -
        d;
    sumSq += s * s;
    if (s < sMin) sMin = s;
    if (s > sMax) sMax = s;
  }
  final rms = math.sqrt(sumSq / selected.length);
  if (!rms.isFinite || rms > aimMaxRmsMeters) return null;

  // 5. Shape: plane basis, convex hull of the projected selection, extents.
  final frame = PrimitiveFrame.fromNormal(n, centroid);
  final t1 = frame.basis[0];
  final t2 = frame.basis[1];
  final us = <double>[];
  final ws = <double>[];
  var uMin = double.infinity, uMax = -double.infinity;
  var wMin = double.infinity, wMax = -double.infinity;
  for (final v in selected) {
    final dx = positions[v * 3] - centroid.x;
    final dy = positions[v * 3 + 1] - centroid.y;
    final dz = positions[v * 3 + 2] - centroid.z;
    final u = dx * t1.x + dy * t1.y + dz * t1.z;
    final w = dx * t2.x + dy * t2.y + dz * t2.z;
    us.add(u);
    ws.add(w);
    if (u < uMin) uMin = u;
    if (u > uMax) uMax = u;
    if (w < wMin) wMin = w;
    if (w > wMax) wMax = w;
  }
  final hull = _convexHull(us, ws);
  if (hull.length < 3) return null; // collinear selection — no closed outline
  final outline = <Vector3>[
    for (final k in hull)
      Vector3(
        centroid.x + us[k] * t1.x + ws[k] * t2.x,
        centroid.y + us[k] * t1.y + ws[k] * t2.y,
        centroid.z + us[k] * t1.z + ws[k] * t2.z,
      ),
  ];

  // Class — the fitter's geometry rules, replicated (see the module doc for
  // the ground/ceiling reference height). The aim never classes sheet pile:
  // the ripple search is a post-capture measurement, not a preview's job.
  final thetaDeg =
      math.asin(n.y.abs().clamp(0.0, 1.0)).toDouble() * 180.0 / math.pi;
  final refMin = math.min(minY, cameraPosition.y);
  final refMax = math.max(maxY, cameraPosition.y);
  final midHeight = (refMin + refMax) / 2;
  final cls = thetaDeg >= 90.0 - o.groundMaxTiltDeg
      ? (centroid.y < midHeight ? VectorClass.ground : VectorClass.ceiling)
      : thetaDeg <= o.wallMaxTiltDeg
          ? VectorClass.wall
          : VectorClass.unclassifiedPlane;

  // A single-surface preview's honest confidence: flatness against the
  // rejection bound (1.0 perfectly flat, → 0 at [aimMaxRmsMeters]). The HUD
  // draws the aim at a FIXED alpha regardless — confidence-independent by
  // contract (see live_overlay.dart's kLiveOverlayAimAlpha).
  final confidence = (1.0 - rms / aimMaxRmsMeters).clamp(0.0, 1.0).toDouble();

  return PrimitiveObject(
    id: aimObjectId,
    cls: cls,
    kind: PrimitiveKind.plane,
    normal: n,
    d: d,
    frame: frame,
    outline: outline,
    inlierCount: selected.length,
    // Every selected point is an inlier of this single-plane fit (the RMS
    // gate rejects the fit otherwise) — the fitter's slab ratio has no
    // unclaimed-points notion here.
    inlierRatio: 1.0,
    // The fitter's extentCovered compares against the densest plane of the
    // same pass; with ONE plane that is this plane, so the ratio is 1 by
    // construction.
    extentCovered: 1.0,
    rmsMm: rms * 1000.0,
    confidence: confidence,
    provisional: true,
    sourcePass: FitSource.live,
    fittedMesh: FittedMesh.processed,
    bboxExtent: Vector3(uMax - uMin, wMax - wMin, sMax - sMin),
  );
}

// ── convex hull (Andrew's monotone chain, as the fitter's outline step) ──────

/// Strictly convex hull of (xs, ys): indices counter-clockwise, collinear
/// points dropped. Deterministic; ≤ 3 input points or a fully collinear set
/// yields fewer than 3 hull indices (the caller rejects).
List<int> _convexHull(List<double> xs, List<double> ys) {
  const epsilon = 1e-12;
  double cross(int o, int a, int b) =>
      (xs[a] - xs[o]) * (ys[b] - ys[o]) - (ys[a] - ys[o]) * (xs[b] - xs[o]);

  List<int> half(List<int> points) {
    final out = <int>[];
    for (final i in points) {
      while (out.length >= 2 &&
          cross(out[out.length - 2], out.last, i) <= epsilon) {
        out.removeLast();
      }
      out.add(i);
    }
    return out;
  }

  final n = xs.length;
  final order = List<int>.generate(n, (i) => i)
    ..sort((a, b) {
      final c = xs[a].compareTo(xs[b]);
      return c != 0 ? c : ys[a].compareTo(ys[b]);
    });
  final lower = half(order);
  final upper = half(order.reversed.toList());
  lower.removeLast();
  upper.removeLast();
  return [...lower, ...upper];
}
