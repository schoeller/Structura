import 'dart:math' as math;
import 'dart:typed_data';

import '../model/scan.dart';
import '../vectorize/plane_objects.dart';
import 'optimize.dart' show MeshOptimizer;

/// regularize — straighten a room scan against its detected structural planes,
/// and measure the result.
///
/// ARCore's tracked planes are the strongest indoor signal we have, but the
/// estimates wobble: wall normals lean a degree or two out of vertical, adjacent
/// walls land 88° apart, recorded offsets drift a few centimetres, and the mesh
/// itself carries sensor noise. This module is the "make it square" pass for
/// rooms:
///
///   • [fitPlaneToPolygon] turns a [ScanPlaneInfo] into an oriented [PlaneFit];
///     [residualOf] / [rmsResidual] measure signed distance and RMS against it.
///   • [regularizeRoom] straightens qualifying vertical planes (exactly
///     vertical, exactly square to each other, offset re-fit as the median of
///     inlier signed distances) and snaps nearby vertices onto them. Floor and
///     ceiling planes are never modified — their tilt is measured, not fixed.
///   • [measureRoom] reports honest numbers for the report: per-plane
///     inliers/RMS/max residual, floor & ceiling tilt, right-angle errors, and
///     wall-to-wall spans with a fit uncertainty.
///
/// Pure functions over plain data: no platform, no Random, no mutation of the
/// input mesh (processing stays NON-DESTRUCTIVE), input-order iteration so the
/// result is deterministic. Degenerate planes (zero-length normals) are skipped
/// everywhere — never NaN.

/// An oriented plane: unit normal, a point on the plane, inlier count and the
/// RMS signed-distance residual of the fit (metres).
class PlaneFit {
  const PlaneFit({
    required this.nx,
    required this.ny,
    required this.nz,
    required this.px,
    required this.py,
    required this.pz,
    this.inliers = 1,
    this.rms = 0,
  });

  /// Unit normal — or the zero vector when [isValid] is false.
  final double nx, ny, nz;

  /// A point on the plane (metres).
  final double px, py, pz;

  /// How many observations the fit is based on (for a polygon fit: the
  /// recorded polygon vertex count, never 0).
  final int inliers;

  /// RMS signed-distance residual of the fit (metres).
  final double rms;

  /// False only for degenerate planes (zero-length normal) — callers skip
  /// those instead of dividing by zero.
  bool get isValid => (nx * nx + ny * ny + nz * nz) > 0;

  /// Plane offset: [nx]·[px] + [ny]·[py] + [nz]·[pz].
  double get offset => nx * px + ny * py + nz * pz;
}

/// Build a [PlaneFit] from a recorded [ScanPlaneInfo]: the recorded normal
/// (unit-normalized) through the recorded centre. [PlaneFit.rms] is the
/// planarity of the recorded outline against that plane. Zero-length normals
/// produce an invalid fit (never NaN).
PlaneFit fitPlaneToPolygon(ScanPlaneInfo p) {
  final len = math.sqrt(p.nx * p.nx + p.ny * p.ny + p.nz * p.nz);
  if (!len.isFinite || len <= 1e-9) {
    return PlaneFit(nx: 0, ny: 0, nz: 0, px: p.cx, py: p.cy, pz: p.cz);
  }
  final nx = p.nx / len, ny = p.ny / len, nz = p.nz / len;
  final px = p.cx, py = p.cy, pz = p.cz;
  final off = nx * px + ny * py + nz * pz;
  var sum = 0.0;
  var n = 0;
  for (var i = 0; i + 2 < p.polygon.length; i += 3) {
    final d = nx * p.polygon[i] + ny * p.polygon[i + 1] + nz * p.polygon[i + 2] - off;
    if (!d.isFinite) continue;
    sum += d * d;
    n++;
  }
  return PlaneFit(
    nx: nx,
    ny: ny,
    nz: nz,
    px: px,
    py: py,
    pz: pz,
    inliers: p.polygonVertices > 0
        ? p.polygonVertices
        : (p.polygon.length >= 3 ? p.polygon.length ~/ 3 : 1),
    rms: n > 0 ? math.sqrt(sum / n) : 0.0,
  );
}

/// Signed distance from (x, y, z) to [plane] — positive on the normal side.
/// Defined (0.0, finite) for invalid planes so callers never see NaN.
double residualOf(PlaneFit plane, double x, double y, double z) {
  if (!plane.isValid) return 0;
  return plane.nx * x + plane.ny * y + plane.nz * z - plane.offset;
}

/// RMS [residualOf] over [points] (metres). Empty / non-finite points → 0.0.
double rmsResidual(PlaneFit plane, Iterable<(double, double, double)> points) {
  if (!plane.isValid) return 0;
  var sum = 0.0;
  var n = 0;
  for (final p in points) {
    final d = residualOf(plane, p.$1, p.$2, p.$3);
    if (!d.isFinite) continue;
    sum += d * d;
    n++;
  }
  return n > 0 ? math.sqrt(sum / n) : 0.0;
}

/// What happened to a vertex: snapped onto a structural plane, or kept.
enum RegularizeVerb { snap, keep }

/// Tuning for [regularizeRoom]. Distances in metres, angles in degrees.
class RegularizeOptions {
  RegularizeOptions({
    this.snapDistance = 0.03,
    this.minPlaneInliers = 50,
    this.verticalToleranceDeg = 10.0,
    this.rightAngleToleranceDeg = 10.0,
    this.enforceVertical = true,
    this.enforceRightAngles = true,
    this.gravityAligned = true,
  });

  /// Vertices at most this far from a plane (and inside its footprint) snap
  /// onto it. Also the margin for footprint boundary tests.
  double snapDistance;

  /// A plane participates only when at least this many mesh vertices lie
  /// within 2×[snapDistance] of it (inside its footprint).
  double minPlaneInliers;

  /// A VERTICAL plane qualifies only when its normal is at most this far from
  /// horizontal. Anything more tilted is treated as a bad detection and left
  /// alone.
  double verticalToleranceDeg;

  /// Pairing tolerance for right-angle (90° ± this) and opposite-wall
  /// (180° ± this) heading pairs; also the parallelism threshold that keeps
  /// vertices from being snapped to two near-parallel planes at once.
  double rightAngleToleranceDeg;

  /// Rotate qualifying vertical normals to be exactly horizontal (heading
  /// kept). Requires [gravityAligned].
  bool enforceVertical;

  /// Adjust heading pairs minimally so perpendicular walls are exactly 90°
  /// apart and opposite walls exactly 180°.
  bool enforceRightAngles;

  /// Whether the scan's Y axis is gravity-aligned — the precondition for
  /// deciding what "vertical" means.
  bool gravityAligned;
}

/// The non-destructive output of [regularizeRoom].
class RegularizeResult {
  const RegularizeResult({
    required this.mesh,
    required this.adjustedPlanes,
    required this.verbs,
    required this.movedVertices,
    required this.maxDisplacementMeters,
    this.extraPositions,
    this.movedExtraPoints = 0,
    this.maxExtraDisplacementMeters = 0.0,
  });

  /// New mesh: fresh positions (snapped), copied indices/colours; normals are
  /// recomputed via [MeshOptimizer.recomputeNormals] when the input had them
  /// (they are stale after snapping) and left empty otherwise.
  final MeshData mesh;

  /// Input planes in input order. Qualifying vertical planes carry the
  /// straightened normal / re-fit offset; every other plane is the SAME
  /// instance as the input (floor/ceiling are never touched).
  final List<ScanPlaneInfo> adjustedPlanes;

  /// Per-vertex verb in input order ([RegularizeVerb.snap] when the vertex was
  /// projected onto at least one plane).
  final List<RegularizeVerb> verbs;

  /// Number of [RegularizeVerb.snap] vertices.
  final int movedVertices;

  /// Largest Euclidean displacement of any moved vertex (metres).
  final double maxDisplacementMeters;

  /// The snapped copy of [regularizeRoom]'s `extraPositions` (the scan's own
  /// points, e.g. a `fused-voxels` cloud): same length, same order, the
  /// SAME per-position snap rule as the mesh's vertices, applied with the
  /// same straightened planes. Null when no extra positions were given
  /// (every call of today's callers).
  final Float32List? extraPositions;

  /// How many of the [extraPositions] moved. 0 when none were given.
  final int movedExtraPoints;

  /// Largest Euclidean displacement of any moved extra point (metres).
  /// 0.0 when none were given.
  final double maxExtraDisplacementMeters;
}

/// The orientation split between VERTICAL and horizontal converted planes:
/// a plane whose normal tilts more than this from horizontal (i.e. |ny|
/// exceeds sin of this angle) is a floor/ceiling, anything else a wall.
/// Mirrors [RegularizeOptions.verticalToleranceDeg]'s default. Unvalidated
/// until device-tested.
const double _objectVerticalToleranceDeg = 10.0;

/// Convert fitted [PrimitiveObject]s to the [ScanPlaneInfo] shape the
/// straightening pipeline consumes: the object's unit normal, its outline as
/// the boundary polygon (world-space xyz triplets), the outline's AREA
/// centroid as the plane centre, and the in-plane bbox extents
/// ([PrimitiveObject.bboxExtent].x/.y along the object's own basis) as the
/// extent rectangle fallback. The type string follows the plane's geometry
/// (near-vertical → VERTICAL, else HORIZONTAL_UPWARD/DOWNWARD by the normal's
/// y sign) so the vertical-qualification logic works unchanged. Objects with
/// fewer than 3 outline points are skipped. Deterministic, input order.
List<ScanPlaneInfo> scanPlanesFromObjects(List<PrimitiveObject> objects) {
  final out = <ScanPlaneInfo>[];
  for (final o in objects) {
    if (o.outline.length < 3) continue;
    var nx = o.normal.x, ny = o.normal.y, nz = o.normal.z;
    final len = math.sqrt(nx * nx + ny * ny + nz * nz);
    if (!len.isFinite || len <= 1e-9) continue;
    nx /= len;
    ny /= len;
    nz /= len;

    // Deterministic in-plane basis; the outline projects to (u, v) around
    // the outline's vertex mean.
    final (t1x, t1y, t1z, t2x, t2y, t2z) = _basis(nx, ny, nz);
    final n = o.outline.length;
    var mx = 0.0, my = 0.0, mz = 0.0;
    for (final p in o.outline) {
      mx += p.x;
      my += p.y;
      mz += p.z;
    }
    mx /= n;
    my /= n;
    mz /= n;
    final us = <double>[];
    final vs = <double>[];
    for (final p in o.outline) {
      final dx = p.x - mx, dy = p.y - my, dz = p.z - mz;
      us.add(dx * t1x + dy * t1y + dz * t1z);
      vs.add(dx * t2x + dy * t2y + dz * t2z);
    }

    // Polygon area centroid in (u, v) (CCW loop; falls back to the vertex
    // mean for degenerate, near-zero-area outlines).
    var area2 = 0.0, cu = 0.0, cv = 0.0;
    for (var i = 0; i < n; i++) {
      final j = (i + 1) % n;
      final cross = us[i] * vs[j] - us[j] * vs[i];
      area2 += cross;
      cu += (us[i] + us[j]) * cross;
      cv += (vs[i] + vs[j]) * cross;
    }
    if (area2.abs() > 1e-12) {
      cu /= 3 * area2;
      cv /= 3 * area2;
    } else {
      cu = 0;
      cv = 0;
    }
    final cx = mx + cu * t1x + cv * t2x;
    final cy = my + cu * t1y + cv * t2y;
    final cz = mz + cu * t1z + cv * t2z;

    final verticalNy = math.sin(_objectVerticalToleranceDeg * math.pi / 180.0);
    final type = ny.abs() <= verticalNy
        ? 'VERTICAL'
        : (ny > 0 ? 'HORIZONTAL_UPWARD' : 'HORIZONTAL_DOWNWARD');

    out.add(
      ScanPlaneInfo(
        type: type,
        cx: cx,
        cy: cy,
        cz: cz,
        nx: nx,
        ny: ny,
        nz: nz,
        extentX: o.bboxExtent.x,
        extentZ: o.bboxExtent.y,
        polygonVertices: n,
        polygon: [
          for (final p in o.outline) ...[p.x, p.y, p.z],
        ],
      ),
    );
  }
  return out;
}

/// Straighten a room scan. See the library doc for the pipeline; the pass is
/// NON-DESTRUCTIVE — the input mesh is only read, the result is a new
/// [MeshData]. Empty planes / empty mesh → identity result.
///
/// Snap targets: the recorded [planes] by default. When [fittedObjects] is
/// non-empty, the fitted [PrimitiveObject]s REPLACE them (owner decision D4 —
/// fitting IS straightening, one set of fitted planes drives both): the
/// objects are converted internally ([scanPlanesFromObjects]: normal + the
/// outline as the polygon, centre = the outline's area centroid) and the same
/// pipeline runs unchanged over the converted planes. [RegularizeResult
/// .adjustedPlanes] then describes the converted/straightened planes.
///
/// [extraPositions] — 3 floats per point — lets the caller put additional
/// positions (a scan's own point cloud, e.g. a `fused-voxels` scan's plugin
/// points) through the SAME snap rule as the mesh's vertices, with the SAME
/// straightened planes: step 6 runs over them AFTER the mesh pass, while
/// steps 2 and 5 (eligibility, headings, median offsets) keep reading MESH
/// vertices only. The snapped copy and its counts come back on
/// [RegularizeResult.extraPositions] / `.movedExtraPoints` /
/// `.maxExtraDisplacementMeters`. Without [extraPositions] the result is
/// byte-for-byte the pass without it.
RegularizeResult regularizeRoom(
  MeshData mesh,
  List<ScanPlaneInfo> planes,
  RegularizeOptions o, {
  List<PrimitiveObject>? fittedObjects,
  Float32List? extraPositions,
}) {
  if (fittedObjects != null && fittedObjects.isNotEmpty) {
    planes = scanPlanesFromObjects(fittedObjects);
  }
  if (mesh.isEmpty || planes.isEmpty) {
    return RegularizeResult(
      mesh: _copyMesh(mesh),
      adjustedPlanes: List.of(planes),
      verbs: List.filled(mesh.vertexCount, RegularizeVerb.keep),
      movedVertices: 0,
      maxDisplacementMeters: 0,
      extraPositions:
          extraPositions == null ? null : Float32List.fromList(extraPositions),
    );
  }

  final band = 2 * o.snapDistance;
  final count = planes.length;
  final vertexCount = mesh.vertexCount;

  // ── 1. fit every plane; degenerate fits (zero normals) are skipped ──
  final fits = List<PlaneFit?>.filled(count, null);
  for (var i = 0; i < count; i++) {
    final f = fitPlaneToPolygon(planes[i]);
    if (f.isValid) fits[i] = f;
  }

  // ── 2. eligibility: enough mesh vertices must live near the plane ──
  final eligible = <int>[];
  for (var i = 0; i < count; i++) {
    final f = fits[i];
    if (f == null) continue;
    final sp = _SnapPlane.of(f, planes[i]);
    var inliers = 0;
    for (var v = 0; v < vertexCount; v++) {
      final x = mesh.positions[v * 3];
      final y = mesh.positions[v * 3 + 1];
      final z = mesh.positions[v * 3 + 2];
      final r = residualOf(f, x, y, z);
      if (!r.isFinite || r.abs() > band) continue;
      if (!sp.contains(x, y, z, o.snapDistance)) continue;
      inliers++;
    }
    if (inliers >= o.minPlaneInliers) eligible.add(i);
  }

  // ── 3. qualifying vertical planes: heading state (θ, |n_h|, n_y) ──
  final theta = <int, double>{};
  final hLen = <int, double>{};
  final nyKeep = <int, double>{};
  for (final i in eligible) {
    if (planes[i].type != 'VERTICAL') continue;
    final f = fits[i]!;
    final tilt = _deg(math.asin(f.ny.abs().clamp(0.0, 1.0)));
    if (tilt > o.verticalToleranceDeg) continue;
    theta[i] = math.atan2(f.nx, f.nz);
    hLen[i] = math.sqrt(f.nx * f.nx + f.nz * f.nz);
    nyKeep[i] = f.ny;
    if (o.enforceVertical && o.gravityAligned) {
      hLen[i] = 1.0;
      nyKeep[i] = 0.0; // exactly vertical, heading unchanged
    }
  }
  final vertical = theta.keys.toList(growable: false);

  // ── 4. right angles: minimal least-squares heading corrections ──
  if (o.enforceRightAngles && vertical.length >= 2) {
    final initial = <int, double>{for (final k in vertical) k: theta[k]!};
    _squareUp(vertical, theta, initial, o.rightAngleToleranceDeg);
  }

  // ── 5. adjusted planes: new normal (+ median re-fit where it changed) ──
  final adjusted = List<ScanPlaneInfo>.of(planes);
  final snapByPlane = <int, _SnapPlane>{};
  for (final i in eligible) {
    final f = fits[i]!;
    if (!theta.containsKey(i)) {
      snapByPlane[i] = _SnapPlane.of(f, planes[i]); // plane untouched
      continue;
    }
    final headingChanged =
        _wrapPi(theta[i]! - math.atan2(f.nx, f.nz)).abs() > 1e-12;
    final verticalized = o.enforceVertical && o.gravityAligned;
    if (!verticalized && !headingChanged) {
      snapByPlane[i] = _SnapPlane.of(f, planes[i]);
      continue;
    }
    final th = _wrapPi(theta[i]!);
    final h = hLen[i]!;
    final ny = nyKeep[i]!;
    final nx = math.sin(th) * h, nz = math.cos(th) * h;
    var cx = planes[i].cx, cy = planes[i].cy, cz = planes[i].cz;
    // Re-fit the offset as the MEDIAN of inlier signed distances — robust to
    // the ±noise the mean would chase.
    final nf = PlaneFit(
      nx: nx,
      ny: ny,
      nz: nz,
      px: cx,
      py: cy,
      pz: cz,
      inliers: f.inliers,
    );
    final nsp = _SnapPlane.of(nf, planes[i]);
    final dists = <double>[];
    for (var v = 0; v < vertexCount; v++) {
      final x = mesh.positions[v * 3];
      final y = mesh.positions[v * 3 + 1];
      final z = mesh.positions[v * 3 + 2];
      final r = residualOf(nf, x, y, z);
      if (!r.isFinite || r.abs() > band) continue;
      if (!nsp.contains(x, y, z, o.snapDistance)) continue;
      dists.add(r);
    }
    if (dists.isNotEmpty) {
      // Move the plane ALONG its normal by the median residual — the median is
      // the robust offset correction, not the median's absolute value.
      final shift = _median(dists);
      cx += shift * nx;
      cy += shift * ny;
      cz += shift * nz;
    }
    adjusted[i] = ScanPlaneInfo(
      type: planes[i].type,
      cx: cx,
      cy: cy,
      cz: cz,
      nx: nx,
      ny: ny,
      nz: nz,
      extentX: planes[i].extentX,
      extentZ: planes[i].extentZ,
      polygonVertices: planes[i].polygonVertices,
      polygon: List.of(planes[i].polygon),
    );
    snapByPlane[i] = _SnapPlane.of(fitPlaneToPolygon(adjusted[i]), adjusted[i]);
  }
  final candidates = <_SnapPlane>[
    for (final i in eligible) snapByPlane[i]!,
  ];

  // ── 6. snap pass: nearest eligible plane, then corner-consistent extras ──
  final newPos = Float32List.fromList(mesh.positions);
  final verbs = List<RegularizeVerb>.filled(vertexCount, RegularizeVerb.keep);
  // |n_i · n_j| ≥ this → the planes are parallel; never snap to both.
  final parallelCos = math.cos(o.rightAngleToleranceDeg * math.pi / 180.0);
  var moved = 0;
  var maxDisp = 0.0;
  for (var v = 0; v < vertexCount; v++) {
    final x0 = newPos[v * 3], y0 = newPos[v * 3 + 1], z0 = newPos[v * 3 + 2];
    final snapped =
        _snapPosition(x0, y0, z0, candidates, parallelCos, o.snapDistance);
    if (snapped == null) continue; // keep
    final (bx, by, bz) = snapped;
    final dx = bx - x0, dy = by - y0, dz = bz - z0;
    final disp = math.sqrt(dx * dx + dy * dy + dz * dz);
    newPos[v * 3] = bx;
    newPos[v * 3 + 1] = by;
    newPos[v * 3 + 2] = bz;
    verbs[v] = RegularizeVerb.snap;
    moved++;
    if (disp > maxDisp) maxDisp = disp;
  }

  // ── 6b. the same rule for the caller's extra positions (the scan's own
  // points, e.g. a `fused-voxels` cloud) — same candidates, same order of
  // planes, applied AFTER the mesh pass. A point starts from its OWN
  // position; the rule (nearest eligible plane, corner extras) is shared
  // with the mesh pass via [_snapPosition].
  Float32List? newExtra;
  var extraMoved = 0;
  var extraMaxDisp = 0.0;
  if (extraPositions != null) {
    newExtra = Float32List.fromList(extraPositions);
    for (var p = 0; p + 2 < extraPositions.length; p += 3) {
      final x0 = extraPositions[p],
          y0 = extraPositions[p + 1],
          z0 = extraPositions[p + 2];
      final snapped =
          _snapPosition(x0, y0, z0, candidates, parallelCos, o.snapDistance);
      if (snapped == null) continue; // already verbatim
      final (bx, by, bz) = snapped;
      final dx = bx - x0, dy = by - y0, dz = bz - z0;
      final disp = math.sqrt(dx * dx + dy * dy + dz * dz);
      newExtra[p] = bx;
      newExtra[p + 1] = by;
      newExtra[p + 2] = bz;
      extraMoved++;
      if (disp > extraMaxDisp) extraMaxDisp = disp;
    }
  }

  // ── 7. result mesh: fresh buffers; refresh normals when present ──
  var out = MeshData(
    positions: newPos,
    indices: Uint32List.fromList(mesh.indices),
    colors: mesh.hasColors ? Uint8List.fromList(mesh.colors) : null,
  );
  if (mesh.hasNormals) out = MeshOptimizer.recomputeNormals(out);

  return RegularizeResult(
    mesh: out,
    adjustedPlanes: adjusted,
    verbs: verbs,
    movedVertices: moved,
    maxDisplacementMeters: maxDisp,
    extraPositions: newExtra,
    movedExtraPoints: extraMoved,
    maxExtraDisplacementMeters: extraMaxDisp,
  );
}

/// Step 6's snap rule for ONE position — shared verbatim by the mesh pass
/// and the extra-positions pass so both move under the same rule with the
/// same planes: the nearest eligible plane by |residual| within
/// [snapDistance] whose footprint contains the position (strict `<` on the
/// residual: ties keep the FIRST plane), the position projected onto it;
/// then the corner rule — every NON-parallel plane the position still lies
/// within [snapDistance] of AFTER the first snap, footprint tested
/// tangentially at the ORIGINAL position. Returns the snapped position, or
/// null when the position is kept.
(double, double, double)? _snapPosition(
  double x0,
  double y0,
  double z0,
  List<_SnapPlane> candidates,
  double parallelCos,
  double snapDistance,
) {
  var best = -1;
  var bestAbs = snapDistance;
  var bestR = 0.0;
  for (var k = 0; k < candidates.length; k++) {
    final c = candidates[k];
    final r = residualOf(c.fit, x0, y0, z0);
    if (!r.isFinite) continue;
    final a = r.abs();
    if (a > bestAbs) continue; // strict: ties keep the FIRST plane
    if (!c.contains(x0, y0, z0, snapDistance)) continue;
    best = k;
    bestAbs = a;
    bestR = r;
  }
  if (best < 0) return null; // keep
  final f = candidates[best].fit;
  var bx = x0 - bestR * f.nx;
  var by = y0 - bestR * f.ny;
  var bz = z0 - bestR * f.nz;
  // Corner rule: a vertex within snapDistance of a second NON-parallel plane
  // is snapped onto it as well — but only if it still qualifies AFTER the
  // first snap, so the two moves agree instead of fighting. For mutually
  // perpendicular planes this lands the vertex exactly on the shared edge /
  // corner; a near-miss (second plane now farther than snapDistance) leaves
  // the vertex on the first plane only.
  for (var k = 0; k < candidates.length; k++) {
    if (k == best) continue;
    final g = candidates[k].fit;
    final dot = f.nx * g.nx + f.ny * g.ny + f.nz * g.nz;
    if (dot.abs() >= parallelCos) continue;
    final r2 = residualOf(g, bx, by, bz);
    if (!r2.isFinite || r2.abs() > snapDistance) continue;
    // The footprint is tangential: test it at the ORIGINAL vertex position —
    // an out-of-plane correction (e.g. onto a tilted floor) must not evict
    // the vertex from a plane it tangentially belongs to.
    if (!candidates[k].contains(x0, y0, z0, snapDistance)) continue;
    bx -= r2 * g.nx;
    by -= r2 * g.ny;
    bz -= r2 * g.nz;
  }
  return (bx, by, bz);
}

/// Pure measurements for the report, over the GIVEN state (input planes, or
/// [RegularizeResult.adjustedPlanes] after straightening).
class PlaneMeasure {
  const PlaneMeasure({
    required this.type,
    required this.inliers,
    required this.rmsResidualMeters,
    required this.maxResidualMeters,
  });

  /// The plane's type string (HORIZONTAL_UPWARD / HORIZONTAL_DOWNWARD / VERTICAL).
  final String type;

  /// Mesh vertices within 2×snapDistance of the plane (inside its footprint).
  final int inliers;
  final double rmsResidualMeters;
  final double maxResidualMeters;
}

/// Distance between two parallel, opposing vertical planes.
class WallSpan {
  const WallSpan({
    required this.meters,
    required this.fitUncertaintyMeters,
    required this.planeA,
    required this.planeB,
  });

  /// Plane-to-plane distance (metres).
  final double meters;

  /// sqrt(rmsA² + rmsB²) — how much the two plane fits themselves wobble.
  final double fitUncertaintyMeters;

  /// Indices into the planes list that was measured (planeA < planeB).
  final int planeA;
  final int planeB;
}

/// The measurement bundle for the report.
class RoomMeasurements {
  const RoomMeasurements({
    required this.planes,
    required this.floorTiltDeg,
    required this.ceilingTiltDeg,
    required this.rightAngleErrorsDeg,
    required this.wallToWall,
  });

  /// One entry per non-degenerate input plane, in input order.
  final List<PlaneMeasure> planes;

  /// Angle between the plane normal and vertical; only meaningful (and only
  /// non-null) when the scan is gravityAligned. Null when no such plane.
  final double? floorTiltDeg;
  final double? ceilingTiltDeg;

  /// |angle − 90°| for each pair of vertical planes whose heading difference
  /// is 90° ± rightAngleToleranceDeg, in input-pair order.
  final List<double> rightAngleErrorsDeg;

  /// Distances between parallel opposing vertical planes (normals pointing
  /// away from each other), in input-pair order.
  final List<WallSpan> wallToWall;
}

/// Measure a mesh against its planes. Pure, deterministic, never NaN:
/// degenerate planes are skipped, empty planes → empty measurements.
RoomMeasurements measureRoom(
  MeshData mesh,
  List<ScanPlaneInfo> planes, {
  required bool gravityAligned,
}) {
  final o = RegularizeOptions();
  final band = 2 * o.snapDistance;
  final count = planes.length;

  final fits = List<PlaneFit?>.filled(count, null);
  final footprints = List<_SnapPlane?>.filled(count, null);
  for (var i = 0; i < count; i++) {
    final f = fitPlaneToPolygon(planes[i]);
    if (f.isValid) {
      fits[i] = f;
      footprints[i] = _SnapPlane.of(f, planes[i]);
    }
  }

  // per-plane residual statistics over the inlier band
  final inliers = List<int>.filled(count, 0);
  final sumSq = List<double>.filled(count, 0);
  final maxA = List<double>.filled(count, 0);
  for (var v = 0; v < mesh.vertexCount; v++) {
    final x = mesh.positions[v * 3];
    final y = mesh.positions[v * 3 + 1];
    final z = mesh.positions[v * 3 + 2];
    for (var i = 0; i < count; i++) {
      final f = fits[i];
      if (f == null) continue;
      final r = residualOf(f, x, y, z);
      if (!r.isFinite) continue;
      final a = r.abs();
      if (a > band) continue;
      if (!footprints[i]!.contains(x, y, z, o.snapDistance)) continue;
      inliers[i]++;
      sumSq[i] += r * r;
      if (a > maxA[i]) maxA[i] = a;
    }
  }

  final measures = <PlaneMeasure>[];
  final rmsOfPlane = List<double>.filled(count, 0);
  for (var i = 0; i < count; i++) {
    final f = fits[i];
    if (f == null) continue;
    final rms = inliers[i] > 0 ? math.sqrt(sumSq[i] / inliers[i]) : 0.0;
    rmsOfPlane[i] = rms;
    measures.add(
      PlaneMeasure(
        type: planes[i].type,
        inliers: inliers[i],
        rmsResidualMeters: rms,
        maxResidualMeters: maxA[i],
      ),
    );
  }

  double? floorTilt;
  double? ceilingTilt;
  if (gravityAligned) {
    for (var i = 0; i < count; i++) {
      final f = fits[i];
      if (f == null) continue;
      if (floorTilt == null && planes[i].type == 'HORIZONTAL_UPWARD') {
        floorTilt = _deg(math.acos(f.ny.abs().clamp(0.0, 1.0)));
      } else if (ceilingTilt == null && planes[i].type == 'HORIZONTAL_DOWNWARD') {
        ceilingTilt = _deg(math.acos(f.ny.abs().clamp(0.0, 1.0)));
      }
    }
  }

  final rightAngles = <double>[];
  final spans = <WallSpan>[];
  final vertical = <int>[];
  for (var i = 0; i < count; i++) {
    final f = fits[i];
    if (f == null || planes[i].type != 'VERTICAL') continue;
    final tilt = _deg(math.asin(f.ny.abs().clamp(0.0, 1.0)));
    if (tilt <= o.verticalToleranceDeg) vertical.add(i);
  }
  final tol = o.rightAngleToleranceDeg;
  for (var a = 0; a < vertical.length; a++) {
    for (var b = a + 1; b < vertical.length; b++) {
      final i = vertical[a], j = vertical[b];
      final fi = fits[i]!, fj = fits[j]!;
      final dot =
          (fi.nx * fj.nx + fi.ny * fj.ny + fi.nz * fj.nz).clamp(-1.0, 1.0);
      final ang = _deg(math.acos(dot));
      final e90 = (ang - 90).abs();
      if (e90 <= tol) {
        rightAngles.add(e90);
      } else if ((ang - 180).abs() <= tol) {
        spans.add(
          WallSpan(
            meters: (fi.offset + fj.offset).abs(),
            fitUncertaintyMeters: math.sqrt(
              rmsOfPlane[i] * rmsOfPlane[i] + rmsOfPlane[j] * rmsOfPlane[j],
            ),
            planeA: i,
            planeB: j,
          ),
        );
      }
    }
  }

  return RoomMeasurements(
    planes: measures,
    floorTiltDeg: floorTilt,
    ceilingTiltDeg: ceilingTilt,
    rightAngleErrorsDeg: rightAngles,
    wallToWall: spans,
  );
}

// ── helpers ──────────────────────────────────────────────────────────────────

MeshData _copyMesh(MeshData m) => MeshData(
      positions: Float32List.fromList(m.positions),
      indices: Uint32List.fromList(m.indices),
      normals: m.hasNormals ? Float32List.fromList(m.normals) : null,
      colors: m.hasColors ? Uint8List.fromList(m.colors) : null,
    );

/// Make the headings of [vertical] planes square: every pair whose heading
/// difference is 90° ± [tolDeg] (perpendicular) or 180° ± [tolDeg] (opposite)
/// is driven to exactly that angle by repeatedly splitting each pair's error
/// half-and-half (least-squares over the pairs; deterministic input order).
/// Afterwards the rigid yaw gauge is removed by restoring the FIRST plane's
/// heading, so straightening squares the room without rotating it as a whole.
void _squareUp(
  List<int> vertical,
  Map<int, double> theta,
  Map<int, double> initial,
  double tolDeg,
) {
  final tol = tolDeg * math.pi / 180.0;
  for (var sweep = 0; sweep < 64; sweep++) {
    var maxErr = 0.0;
    for (var a = 0; a < vertical.length; a++) {
      for (var b = a + 1; b < vertical.length; b++) {
        final i = vertical[a], j = vertical[b];
        final d = _wrapPi(theta[j]! - theta[i]!);
        final target = _pairTarget(d, tol);
        if (target == null) continue;
        final err = d - target;
        theta[i] = theta[i]! + err / 2;
        theta[j] = theta[j]! - err / 2;
        final ae = err.abs();
        if (ae > maxErr) maxErr = ae;
      }
    }
    if (maxErr < 1e-12) break;
  }
  // Remove the gauge: pin the first plane's heading, shift everyone else.
  final gauge = _wrapPi(theta[vertical.first]! - initial[vertical.first]!);
  for (final i in vertical) {
    theta[i] = _wrapPi(theta[i]! - gauge);
  }
}

/// Nearest exact target for a heading difference, or null when the pair is
/// neither perpendicular nor opposite within [tol] radians.
double? _pairTarget(double d, double tol) {
  if ((d - math.pi / 2).abs() <= tol) return math.pi / 2;
  if ((d + math.pi / 2).abs() <= tol) return -math.pi / 2;
  if ((d - math.pi).abs() <= tol) return math.pi;
  if ((d + math.pi).abs() <= tol) return -math.pi;
  return null;
}

/// An eligible plane with precomputed footprint geometry: an in-plane
/// orthonormal basis (t1, t2) and the boundary — the recorded polygon
/// projected to (u, v), or the extent rectangle when no polygon is recorded.
class _SnapPlane {
  _SnapPlane._(
    this.fit,
    this.polyU,
    this.polyV,
    this.halfX,
    this.halfZ,
    this.t1x,
    this.t1y,
    this.t1z,
    this.t2x,
    this.t2y,
    this.t2z,
  );

  final PlaneFit fit;
  final List<double> polyU, polyV;
  final double halfX, halfZ;
  final double t1x, t1y, t1z, t2x, t2y, t2z;

  static _SnapPlane of(PlaneFit fit, ScanPlaneInfo info) {
    final (t1x, t1y, t1z, t2x, t2y, t2z) = _basis(fit.nx, fit.ny, fit.nz);
    final pu = <double>[];
    final pv = <double>[];
    for (var i = 0; i + 2 < info.polygon.length; i += 3) {
      final dx = info.polygon[i] - fit.px;
      final dy = info.polygon[i + 1] - fit.py;
      final dz = info.polygon[i + 2] - fit.pz;
      pu.add(dx * t1x + dy * t1y + dz * t1z);
      pv.add(dx * t2x + dy * t2y + dz * t2z);
    }
    return _SnapPlane._(
      fit,
      pu,
      pv,
      info.extentX / 2,
      info.extentZ / 2,
      t1x,
      t1y,
      t1z,
      t2x,
      t2y,
      t2z,
    );
  }

  /// True when the point projects inside the polygon (or within [margin] of
  /// its boundary), or inside the extent rectangle grown by [margin]. The
  /// margin keeps boundary vertices — which carry up to snapDistance of noise
  /// tangentially — eligible for snapping.
  bool contains(double x, double y, double z, double margin) {
    final dx = x - fit.px, dy = y - fit.py, dz = z - fit.pz;
    final u = dx * t1x + dy * t1y + dz * t1z;
    final v = dx * t2x + dy * t2y + dz * t2z;
    if (polyU.length >= 3) {
      if (_pointInPolygon(polyU, polyV, u, v)) return true;
      final n = polyU.length;
      for (var i = 0; i < n; i++) {
        final j = (i + 1) % n;
        if (_segDist(u, v, polyU[i], polyV[i], polyU[j], polyV[j]) <= margin) {
          return true;
        }
      }
      return false;
    }
    return u.abs() <= halfX + margin && v.abs() <= halfZ + margin;
  }
}

/// A fitted plane with its footprint precomputed, for repeated point tests.
///
/// Exposes the straighten snap's footprint test (the private `_SnapPlane`)
/// for the export-time point claiming (D-8, CONTRACT v2 section 3): the
/// fitted plane is [fitPlaneToPolygon] of the recorded plane, and
/// [contains] is the snap's footprint test with margin 0 — the point must
/// lie strictly inside the recorded polygon (projected into the fitted
/// plane's basis) or the extent-rectangle fallback, with NO snapDistance
/// grace: a claimed point sits on the plane's footprint itself. Build once
/// per plane with [planeFootprint], then test many points.
class PlaneFootprint {
  PlaneFootprint._(this.fit, this._snap);

  /// The fitted plane (recorded normal through the recorded centre).
  final PlaneFit fit;

  final _SnapPlane _snap;

  /// True when the fitted plane's footprint strictly contains (x, y, z)
  /// (margin 0 — see the class doc).
  bool contains(double x, double y, double z) => _snap.contains(x, y, z, 0);
}

/// Precompute [p]'s fitted plane and its footprint for repeated
/// [PlaneFootprint.contains] tests — one build, many points.
PlaneFootprint planeFootprint(ScanPlaneInfo p) {
  final fit = fitPlaneToPolygon(p);
  return PlaneFootprint._(fit, _SnapPlane.of(fit, p));
}

/// Deterministic orthonormal in-plane basis for a unit normal: t1 = n × a with
/// a the world axis least parallel to n, t2 = n × t1.
(double, double, double, double, double, double) _basis(
  double nx,
  double ny,
  double nz,
) {
  final (ax, ay, az) = nx.abs() <= ny.abs() && nx.abs() <= nz.abs()
      ? (1.0, 0.0, 0.0)
      : (ny.abs() <= nz.abs() ? (0.0, 1.0, 0.0) : (0.0, 0.0, 1.0));
  var x = ny * az - nz * ay;
  var y = nz * ax - nx * az;
  var z = nx * ay - ny * ax;
  final len = math.sqrt(x * x + y * y + z * z);
  if (len <= 1e-12) return (1.0, 0.0, 0.0, 0.0, 1.0, 0.0);
  x /= len;
  y /= len;
  z /= len;
  return (x, y, z, ny * z - nz * y, nz * x - nx * z, nx * y - ny * x);
}

/// Ray-cast point-in-polygon on the projected outline (deterministic).
bool _pointInPolygon(List<double> xs, List<double> ys, double u, double v) {
  var inside = false;
  final n = xs.length;
  for (var i = 0, j = n - 1; i < n; j = i++) {
    final yi = ys[i], yj = ys[j];
    final crosses = (yi > v) != (yj > v);
    if (crosses &&
        u < (xs[j] - xs[i]) * (v - yi) / (yj - yi) + xs[i]) {
      inside = !inside;
    }
  }
  return inside;
}

double _segDist(
  double px,
  double py,
  double ax,
  double ay,
  double bx,
  double by,
) {
  final dx = bx - ax, dy = by - ay;
  final l2 = dx * dx + dy * dy;
  var t = 0.0;
  if (l2 > 0) {
    t = ((px - ax) * dx + (py - ay) * dy) / l2;
    t = t.clamp(0.0, 1.0);
  }
  final cx = ax + t * dx, cy = ay + t * dy;
  return math.sqrt((px - cx) * (px - cx) + (py - cy) * (py - cy));
}

/// Median of a non-empty list (sorted copy; even counts average the two
/// middle values). Deterministic.
double _median(List<double> values) {
  final sorted = List<double>.of(values)..sort();
  final n = sorted.length;
  if (n.isOdd) return sorted[n >> 1];
  return (sorted[n ~/ 2 - 1] + sorted[n ~/ 2]) / 2;
}

/// Wrap an angle to [−π, π).
double _wrapPi(double a) {
  const twoPi = 2 * math.pi;
  var x = a % twoPi;
  if (x >= math.pi) x -= twoPi;
  return x;
}

double _deg(double rad) => rad * 180.0 / math.pi;
