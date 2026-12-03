import 'dart:math' as math;
import 'dart:typed_data';

import 'package:vector_math/vector_math_64.dart';

import '../model/scan.dart';
import 'plane_objects.dart';

/// vectorize/plane_fit — the Phase 1 V1 plane fitter (post-capture, no ML).
///
/// Turns a scan mesh into parametric plane objects ([PrimitiveObject]):
///
///   1. Seeds: the scan's detected [ScanPlaneInfo]s (normal + centre) in
///      input order when present; otherwise a dominant-normal histogram —
///      over mesh triangle normals for indexed meshes, over estimated point
///      normals for positions-only snapshots (the live fitter's meshes) —
///      binned on a unit-cube map and split by signed offset. After the
///      first fit, RESIDUAL SEEDING re-runs the histogram search over every
///      point no surviving object claimed (bounded rounds): a corridor
///      whose seeds cover only the floor still gets its walls and ceiling.
///   2. Assignment: every vertex joins AT MOST ONE seed — the nearest seed
///      (smallest |signed distance|) whose band contains it and whose normal
///      agrees on the AXIS (|dot| — scan meshes carry no global normal
///      orientation, so a planar vertex's normal is as often anti-parallel
///      as parallel to the seed); ties go to the earliest seed in input
///      order. A seed whose first region is too small is re-grown at 2× and
///      3× the distance band before it is given up on.
///   3. Refinement: weighted least squares (normal + offset) per region —
///      uniform weights today, per-vertex confidence when a channel exists
///      ([weightedPlaneFit] carries the hook). Grow → refine → re-grow
///      iterates (bounded by [_maxGrowRefineIterations]) until the
///      assignment stops changing, so a seed that starts slightly off still
///      grows to its full extent — and never at the cost of a region
///      shrinking (a shrink iteration is rejected, see
///      [_growRefineLoop]).
///   4. Regions below [PlaneFitOptions.minRegionPoints] are dropped.
///   5. Merge: coplanar neighbouring regions — axes within
///      [_mergeMaxAngleDeg], plane gap below the distance band at the
///      midpoint of the two regions' centroids, outlines overlapping or
///      touching within one voxel — become ONE object (union outline,
///      summed inliers, combined RMS): a corridor floor reported as six
///      pieces is one floor.
///   6. Outline: convex hull of the inliers in the plane basis, simplified
///      to at most 16 vertices, written back as scan-frame points.
///   7. Classing (geometry only): near-horizontal below the scan's
///      mid-height → ground; near-vertical → wall; near-vertical + elongated
///      + large enough + a measurable ripple → sheetPile at halved
///      confidence (below [_sheetPileMinConfidence] it degrades back to
///      unclassifiedPlane); everything else → unclassifiedPlane. Road is
///      NEVER assigned by geometry — only via the explicit user tag. Noise
///      objects — confidence below [_minObjectConfidence] AND fewer than
///      [_noiseInlierFactor] × minRegionPoints inliers — are dropped.
///
/// Metrics are honest: `rmsMm` is the fit residual, `inlierRatio` counts
/// inliers against everything the outline's slab could hold, and
/// `extentCovered` compares each plane's inlier density against the densest
/// plane of the same pass. Never the word "accuracy".
///
/// Pure, deterministic, non-destructive: the input mesh is only read, there
/// is no Random, no clock, no platform access — safe to run in an isolate.

// ── internal thresholds (unvalidated until device-tested) ────────────────────

/// Minimum vertex-normal length for the normal-similarity gate to apply;
/// shorter (garbage/absent) normals skip the gate. Unvalidated until
/// device-tested.
const double _normalLengthEpsilon = 1e-9;

/// A histogram bin seeds a plane only when it holds at least this fraction
/// of all mesh triangles. Unvalidated until device-tested.
const double _histogramMinSupportFraction = 0.02;

/// … and at least this many triangles in absolute terms, so tiny meshes
/// still seed. Unvalidated until device-tested.
const int _histogramMinSupportTriangles = 24;

/// Two histogram seeds closer than this angle (radians, ≈ 15°) — AND within
/// one offset gap (see [_histogramOffsetGapBands]) — are merged.
/// Unvalidated until device-tested.
const double _histogramMinSeparationRad = 0.26;

/// Signed-offset gap for histogram seeding, in distance bands: triangles in
/// one orientation bin whose plane offsets are further apart than this are
/// two parallel surfaces (both x-walls, floor + ceiling), not one noisy
/// plane — averaging them seeds a phantom plane in between. One noisy
/// surface's own spread stays within about two bands. Unvalidated until
/// device-tested.
const double _histogramOffsetGapBands = 2.0;

/// The histogram's cube-face (u, v) grid is histogramBins divided by this,
/// keeping the cells coarse enough that one noisy surface clears the support
/// threshold in a handful of neighbouring cells (a finer grid splatters a
/// ±7°-jittered face across too many cells to seed). Unvalidated until
/// device-tested.
const int _histogramFaceGridDivisor = 4;

/// Bounded grow → refine → re-grow rounds before the fitter stops waiting
/// for the assignment to stabilise. Unvalidated until device-tested.
const int _maxGrowRefineIterations = 5;

/// Hard cap on histogram seeds per fit. Unvalidated until device-tested.
const int _maxHistogramSeeds = 16;

/// Outline simplification target (vertices). Unvalidated until
/// device-tested.
const int _maxOutlineVertices = 16;

/// Below this bounding-rectangle area (m²) an outline counts as degenerate.
/// Unvalidated until device-tested.
const double _minOutlineRectAreaM2 = 1e-9;

/// Ripple signal is binned along the ripple axis at
/// rippleMinPeriodMeters / this. Unvalidated until device-tested.
const double _rippleBinWidthDivisor = 2.0;

/// Minimum normalized autocorrelation for a ripple to count as measurable.
/// 0.7: a flat wall carrying 1 cm of sensor noise still cleared 0.5 once the
/// fitting band was widened; a true corrugation correlates far higher.
/// Unvalidated until device-tested.
const double _rippleMinCorrelation = 0.7;

/// Share of ripple bins that must contain points, and the fewest points a
/// populated bin needs, before a ripple is searched at all (sampling guard).
/// Unvalidated until device-tested.
const double _rippleMinPopulatedBinFraction = 0.8;
const int _rippleMinBinTally = 3;

/// The smallest lag whose correlation is within this of the best lag wins,
/// so the fundamental period is preferred over its harmonics. Unvalidated
/// until device-tested.
const double _rippleCorrelationTolerance = 0.02;

/// Jacobi eigen-solver cap. Unvalidated until device-tested.
const int _maxJacobiSweeps = 32;

/// Jacobi convergence epsilon. Unvalidated until device-tested.
const double _jacobiEpsilon = 1e-13;

/// Regions whose weighted covariance trace is below this are degenerate
/// (points coincide) and keep their seed plane. Unvalidated until
/// device-tested.
const double _covarianceTraceEpsilon = 1e-12;

/// Hull collinearity epsilon (m²). Unvalidated until device-tested.
const double _hullEpsilon = 1e-12;

/// Seed normal below this length is skipped as degenerate. Unvalidated until
/// device-tested.
const double _seedNormalEpsilon = 1e-9;

// ── residual seeding / weak support / merging / suppression ──────────────────

/// Bounded rounds of residual seeding: after the first fit, the histogram
/// seed finder re-searches every point no surviving object claimed, up to
/// this many rounds, stopping earlier when a round adds no object with at
/// least minRegionPoints. Unvalidated until device-tested.
const int _maxResidualSeedingRounds = 4;

/// A histogram bin over POINT samples (residual rounds, positions-only
/// snapshots) seeds a plane only with at least this many samples on top of
/// the relative floor ([_histogramMinSupportFraction] of the sample count).
/// Unvalidated until device-tested.
const int _histogramMinSupportSamples = 24;

/// A seed whose first region holds fewer than minRegionPoints is re-grown
/// at these multiples of the distance band (in order, then tightened back
/// through the normal grow/refine loop) before the seed is given up on.
/// Unvalidated until device-tested.
const List<double> _weakBandRetryFactors = [2.0, 3.0];

/// Two objects merge when their plane AXES agree within this angle
/// (absolute dot — no global normal orientation) and their aligned offsets
/// differ by less than the distance band. Unvalidated until device-tested.
const double _mergeMaxAngleDeg = 5.0;

/// An object whose confidence is below this AND whose inlier count is below
/// [_noiseInlierFactor] × minRegionPoints is dropped as noise. Unvalidated
/// until device-tested.
const double _minObjectConfidence = 0.05;

/// The inlier-count multiple of minRegionPoints under which the
/// [_minObjectConfidence] floor drops an object. Unvalidated until
/// device-tested.
const double _noiseInlierFactor = 3.0;

/// A sheet-pile candidate below this confidence degrades to
/// unclassifiedPlane — the corrugation gate alone does not make sheet pile.
/// Unvalidated until device-tested.
const double _sheetPileMinConfidence = 0.2;

// ── point-normal estimation (positions-only meshes) ──────────────────────────

/// Point normals are estimated for at most this many points (evenly
/// strided) of a positions-only mesh — the seeding subset. Unvalidated
/// until device-tested.
const int _pointNormalMaxEstimates = 6000;

/// Neighbours per estimated point: the nearest this many points within the
/// 3 × 3 × 3 block of band-sized cells define the local plane. Unvalidated
/// until device-tested.
const int _pointNormalMaxNeighbours = 16;

/// Fewer usable neighbours than this → no normal: the point skips the
/// normal gate and the seeding sample set. Unvalidated until device-tested.
const int _pointNormalMinNeighbours = 3;

// ── public entry point ───────────────────────────────────────────────────────


/// Fit plane objects to [mesh], seeded from [detectedPlanes] (the scan's
/// recorded structural planes) when present, else from a dominant-normal
/// histogram. See the library doc for the pipeline and the guarantees.
///
/// [roadTagIds] is the minimal user-tag hook: decimal strings of detected-
/// plane INDICES (`'2'` = the third detected plane). A region grown from a
/// tagged detected plane is classed road — overriding geometry, since roads
/// lie at ground level and height cannot separate them. Histogram-seeded
/// fits are never tagged.
PlaneFitResult fitPlanes(
  MeshData mesh,
  List<ScanPlaneInfo> detectedPlanes, {
  PlaneFitOptions? options,
  bool provisional = false,
  FitSource sourcePass = FitSource.finalPass,
  FittedMesh fittedMesh = FittedMesh.processed,
  String scanId = '',
  Set<String> roadTagIds = const {},
}) {
  final o = options ?? PlaneFitOptions();
  final pointCount = mesh.vertexCount;
  if (pointCount == 0) {
    return PlaneFitResult(
      objects: const [],
      pointCount: 0,
      unclaimedPointCount: 0,
      voxelSizeMeters: o.voxelSizeMeters,
    );
  }

  final band = math.max(
    o.distanceBandVoxels * o.voxelSizeMeters,
    o.distanceBandMinMeters,
  );
  if (!band.isFinite || band <= 0) {
    return PlaneFitResult(
      objects: const [],
      pointCount: pointCount,
      unclaimedPointCount: pointCount,
      voxelSizeMeters: o.voxelSizeMeters,
    );
  }

  // Vertex normals: the mesh channel when present, else derived from the
  // adjacent triangles — or, on positions-only snapshots (no triangles at
  // all, the live fitter's meshes), estimated from each point's
  // neighbourhood (bounded subset; see [_estimatePointNormals]). Vertices
  // without a usable normal skip the gate.
  final positions = mesh.positions;
  final pointOnly = mesh.triangleCount == 0;
  var normals = mesh.normals;
  if (normals.length < pointCount * 3) {
    normals = pointOnly
        ? _estimatePointNormals(positions, pointCount, band)
        : _triangleVertexNormals(mesh);
  }
  final normalLen = Float64List(pointCount);
  for (var v = 0; v < pointCount; v++) {
    final x = normals[v * 3], y = normals[v * 3 + 1], z = normals[v * 3 + 2];
    normalLen[v] = math.sqrt(x * x + y * y + z * z);
  }

  var seeds = _seedsFromDetected(detectedPlanes);
  if (seeds.isEmpty) seeds = _seedsFromHistogram(mesh, o);
  if (seeds.isEmpty && pointOnly) {
    // Positions-only fallback: seed the dominant planes of the estimated
    // point normals (the triangle histogram above found nothing because
    // there are no triangles).
    seeds = _seedsFromPointSamples(positions, normals, normalLen, band, o);
  }
  if (seeds.isEmpty) {
    return PlaneFitResult(
      objects: const [],
      pointCount: pointCount,
      unclaimedPointCount: pointCount,
      voxelSizeMeters: o.voxelSizeMeters,
    );
  }

  // Points claimed by a SURVIVING region. Residual seeding and the
  // weak-seed retry may only grow into the rest — detected/previous
  // objects keep priority.
  final claimed = Uint8List(pointCount);
  final regions = <_Region>[];

  // Round 0: the initial seed fit — 1. assign → 2. refine → 3. re-grow,
  // iterated (bounded) until the assignment stops changing. One re-grow can
  // stop short when the seed plane was slightly off: the first refinement
  // pulls it onto the surface, and the region only reaches its full extent
  // on the next grow. An iteration that would SHRINK a region is rejected
  // instead (the refinement pulled the plane off part of its own region —
  // e.g. a corrugated surface whose crests and troughs straddle the
  // distance band): the previous assignment and planes are kept and the
  // loop stops (see [_growRefineLoop]).
  var owner = _assignOwner(seeds, positions, normals, normalLen, band, o);
  owner = _growRefineLoop(seeds, owner, positions, normals, normalLen, band, o);

  // Collect final regions; drop the ones below the minimum size — a weak
  // seed gets wider bands (2×, then 3×) before it is given up on.
  final regionVerts = List<List<int>>.generate(seeds.length, (_) => <int>[]);
  for (var v = 0; v < pointCount; v++) {
    final s = owner[v];
    if (s >= 0) regionVerts[s].add(v);
  }
  for (var s = 0; s < seeds.length; s++) {
    var verts = regionVerts[s];
    if (verts.length < o.minRegionPoints) {
      final regrown = _growWeakSeed(
        seed: seeds[s],
        positions: positions,
        normals: normals,
        normalLen: normalLen,
        band: band,
        o: o,
        claimed: claimed,
      );
      if (regrown == null || regrown.length < o.minRegionPoints) continue;
      verts = regrown;
    }
    final r = _buildRegion(
      seedIndex: s,
      detectedIndex: seeds[s].detectedIndex,
      verts: verts,
      positions: positions,
      normal: seeds[s].normal,
      d: seeds[s].d,
      band: band,
    );
    if (r == null) continue;
    regions.add(r);
    for (final v in verts) {
      claimed[v] = 1;
    }
  }

  // Residual seeding: the points no surviving object claimed are searched
  // again with the histogram seed finder — round after round (bounded) so
  // the surfaces the seeds never covered (the corridor's walls and ceiling
  // behind a floor-only seed) still fit. Detected/previous objects keep
  // priority: a residual seed that re-seeds a held plane is skipped.
  for (var round = 0; round < _maxResidualSeedingRounds; round++) {
    final samples = _unclaimedNormalSamples(
      positions,
      normals,
      normalLen,
      claimed,
      regions,
      band,
    );
    if (samples.count == 0) break;
    final minSupport = math.max(
      _histogramMinSupportSamples,
      (_histogramMinSupportFraction * samples.count).ceil(),
    );
    final found = _seedsFromSamples(
      samples,
      minSupport,
      band,
      o,
      // Positions-only samples planify their offsets against the bin mean
      // normals (see [_planifySampleOffsets]); mesh samples keep the
      // triangle/vertex-normal n·p arithmetic.
      sampleOffsets:
          pointOnly ? _planifySampleOffsets(samples, o) : null,
    )
        .where((seed) => !_seedDuplicatesRegion(seed, regions, band))
        .toList();
    if (found.isEmpty) break;
    final baseIndex = seeds.length;
    seeds.addAll(found);
    var residualOwner = _assignOwner(
      found,
      positions,
      normals,
      normalLen,
      band,
      o,
      blocked: claimed,
    );
    residualOwner = _growRefineLoop(
      found,
      residualOwner,
      positions,
      normals,
      normalLen,
      band,
      o,
      blocked: claimed,
    );
    var added = 0;
    for (var k = 0; k < found.length; k++) {
      final verts = <int>[
        for (var v = 0; v < pointCount; v++)
          if (residualOwner[v] == k) v,
      ];
      if (verts.length < o.minRegionPoints) continue;
      final r = _buildRegion(
        seedIndex: baseIndex + k,
        detectedIndex: -1,
        verts: verts,
        positions: positions,
        normal: found[k].normal,
        d: found[k].d,
        band: band,
      );
      if (r == null) continue;
      regions.add(r);
      for (final v in verts) {
        claimed[v] = 1;
      }
      added++;
    }
    if (added == 0) break;
  }

  // Merge coplanar neighbours: a corridor floor reported as six pieces is
  // one floor — union outline, summed inliers, combined RMS.
  _mergeCoplanarRegions(regions, positions, band, o);

  // extentCovered reference density: inliers per m² of the best-covered
  // plane's bounding rectangle. Relative by design — documented in
  // [PrimitiveObject.extentCovered] and below.
  var peakDensity = 0.0;
  for (final r in regions) {
    if (r.rectArea > _minOutlineRectAreaM2) {
      final density = r.verts.length / r.rectArea;
      if (density > peakDensity) peakDensity = density;
    }
  }

  // "Near-horizontal and below the scan's mid-height → ground": mid-height
  // is the midpoint of the mesh's vertical bounds (the brief's wording).
  // A median of vertex heights degenerates to the floor level whenever one
  // low surface dominates the vertex count.
  final (bMin, bMax) = mesh.bounds();
  final midHeight = (bMin.y + bMax.y) / 2;

  final objects = <PrimitiveObject>[];
  for (final r in regions) {
    // inlierRatio denominator: every vertex inside the outline's bounding
    // slab (distance band × outline bounding rectangle), claimed or not.
    var slab = 0;
    for (var v = 0; v < pointCount; v++) {
      final px = positions[v * 3];
      final py = positions[v * 3 + 1];
      final pz = positions[v * 3 + 2];
      final s = r.normal.x * px + r.normal.y * py + r.normal.z * pz - r.d;
      if (s.abs() > band) continue;
      final dx = px - r.centroid.x;
      final dy = py - r.centroid.y;
      final dz = pz - r.centroid.z;
      final u = dx * r.t1.x + dy * r.t1.y + dz * r.t1.z;
      if (u < r.uMin || u > r.uMax) continue;
      final w = dx * r.t2.x + dy * r.t2.y + dz * r.t2.z;
      if (w < r.vMin || w > r.vMax) continue;
      slab++;
    }
    final ratio = slab > 0
        ? (r.verts.length / slab).clamp(0.0, 1.0).toDouble()
        : 0.0;
    final extent = (peakDensity > 0 && r.rectArea > _minOutlineRectAreaM2)
        ? (r.verts.length / (r.rectArea * peakDensity))
            .clamp(0.0, 1.0)
            .toDouble()
        : 0.0;

    // Classing — geometry only, road only by explicit user tag.
    final thetaDeg = _deg(math.asin(r.normal.y.abs().clamp(0.0, 1.0)));
    final isRoad =
        r.detectedIndex >= 0 && roadTagIds.contains('${r.detectedIndex}');
    var cls = VectorClass.unclassifiedPlane;
    ({double period, double amplitude})? ripple;
    if (isRoad) {
      cls = VectorClass.road;
    } else if (thetaDeg >= 90.0 - o.groundMaxTiltDeg &&
        r.centroid.y < midHeight) {
      cls = VectorClass.ground;
    } else if (thetaDeg <= o.wallMaxTiltDeg) {
      final minExtent = math.min(r.uExtent, r.vExtent);
      final maxExtent = math.max(r.uExtent, r.vExtent);
      final aspect =
          minExtent > _minOutlineRectAreaM2 ? maxExtent / minExtent : 0.0;
      // The long in-plane axis is the wall's length; the ripple pattern is
      // searched along the in-plane direction perpendicular to it.
      final tRipple = r.uExtent >= r.vExtent ? r.t2 : r.t1;
      ripple = _measureRipple(
        positions: positions,
        verts: r.verts,
        centroid: r.centroid,
        tRipple: tRipple,
        normal: r.normal,
        d: r.d,
        options: o,
      );
      final isSheetPile =
          aspect >= o.sheetPileMinAspectRatio &&
              r.polygonArea >= o.sheetPileMinAreaM2 &&
              ripple != null;
      cls = isSheetPile ? VectorClass.sheetPile : VectorClass.wall;
    }

    var confidence =
        math.sqrt(ratio * extent).clamp(0.0, 1.0).toDouble();
    if (cls == VectorClass.sheetPile) {
      confidence *= 0.5;
      if (confidence < _sheetPileMinConfidence) {
        // A candidate this weak is not a sheet pile. It still passed the
        // near-vertical test on the way here, so it stays a wall (the
        // halving no longer applies) rather than losing its class.
        cls = thetaDeg <= o.wallMaxTiltDeg
            ? VectorClass.wall
            : VectorClass.unclassifiedPlane;
        confidence = (confidence / 0.5).clamp(0.0, 1.0).toDouble();
      }
    }
    // Noise suppression: a weakly supported AND small region is dropped —
    // a real wall or floor dwarfs minRegionPoints, a spurious "sheet pile"
    // (63 points, confidence 0.01) does not survive both gates.
    if (confidence < _minObjectConfidence &&
        r.verts.length < _noiseInlierFactor * o.minRegionPoints) {
      continue;
    }

    objects.add(
      PrimitiveObject(
        id: '$scanId-p${r.seedIndex}',
        cls: cls,
        kind: PrimitiveKind.plane,
        normal: Vector3.copy(r.normal),
        d: r.d,
        frame: PrimitiveFrame(
          centroid: Vector3.copy(r.centroid),
          basis: [
            Vector3.copy(r.t1),
            Vector3.copy(r.t2),
            Vector3.copy(r.normal),
          ],
        ),
        outline: List.of(r.outline),
        inlierCount: r.verts.length,
        inlierRatio: ratio,
        extentCovered: extent,
        rmsMm: r.rms * 1000.0,
        confidence: confidence,
        provisional: provisional,
        sourcePass: sourcePass,
        fittedMesh: fittedMesh,
        bboxExtent: Vector3(r.uExtent, r.vExtent, r.nExtent),
        ripplePeriod: ripple?.period,
        rippleAmplitude: ripple?.amplitude,
      ),
    );
  }

  // Stable ordering: descending inlier count, then id.
  objects.sort((a, b) {
    final c = b.inlierCount.compareTo(a.inlierCount);
    return c != 0 ? c : a.id.compareTo(b.id);
  });

  var claimedByObjects = 0;
  for (final ob in objects) {
    claimedByObjects += ob.inlierCount;
  }
  return PlaneFitResult(
    objects: objects,
    pointCount: pointCount,
    unclaimedPointCount: pointCount - claimedByObjects,
    voxelSizeMeters: o.voxelSizeMeters,
  );
}

/// Weighted least-squares plane fit over [vertices] (indices into
/// [positions]): plane n·x = d through the weighted centroid, n the
/// eigenvector of the smallest weighted covariance eigenvalue.
///
/// [weights] is the per-vertex confidence hook — the parameter to fill in
/// when a scan carries a confidence channel (MeshData has none today, so
/// fits run uniform). Null, out-of-range or non-positive weights read as
/// uniform 1. A degenerate region (coinciding points) returns a ZERO normal
/// so callers keep their seed plane.
({Vector3 normal, Vector3 centroid}) weightedPlaneFit(
  Float32List positions,
  List<int> vertices, {
  Float32List? weights,
}) {
  if (vertices.isEmpty) {
    return (normal: Vector3.zero(), centroid: Vector3.zero());
  }
  double weightOf(int v) {
    if (weights == null || v < 0 || v >= weights.length) return 1.0;
    final raw = weights[v];
    return raw.isFinite && raw > 0 ? raw : 0.0;
  }

  var wsum = 0.0;
  var cx = 0.0, cy = 0.0, cz = 0.0;
  for (final v in vertices) {
    final w = weightOf(v);
    wsum += w;
    cx += w * positions[v * 3];
    cy += w * positions[v * 3 + 1];
    cz += w * positions[v * 3 + 2];
  }
  if (wsum <= 0) {
    // All-zero confidence: fall back to uniform rather than refusing.
    for (final v in vertices) {
      wsum += 1.0;
      cx += positions[v * 3];
      cy += positions[v * 3 + 1];
      cz += positions[v * 3 + 2];
    }
  }
  cx /= wsum;
  cy /= wsum;
  cz /= wsum;

  var sxx = 0.0, sxy = 0.0, sxz = 0.0;
  var syy = 0.0, syz = 0.0, szz = 0.0;
  for (final v in vertices) {
    final w = weightOf(v);
    final dx = positions[v * 3] - cx;
    final dy = positions[v * 3 + 1] - cy;
    final dz = positions[v * 3 + 2] - cz;
    sxx += w * dx * dx;
    sxy += w * dx * dy;
    sxz += w * dx * dz;
    syy += w * dy * dy;
    syz += w * dy * dz;
    szz += w * dz * dz;
  }
  if (sxx + syy + szz <= _covarianceTraceEpsilon) {
    return (normal: Vector3.zero(), centroid: Vector3(cx, cy, cz));
  }
  final n = _smallestEigenvector(sxx, sxy, sxz, syy, syz, szz);
  return (normal: n, centroid: Vector3(cx, cy, cz));
}

// ── seeds ────────────────────────────────────────────────────────────────────

class _Seed {
  _Seed(this.normal, this.d, this.detectedIndex);

  /// Unit seed normal (replaced by the refined normal after the LSQ pass).
  Vector3 normal;

  /// Plane offset n·x = d (updated by refinement).
  double d;

  /// Index into the detected-plane list, −1 for histogram seeds — the key
  /// for the user road tag.
  final int detectedIndex;
}

/// One seed per recorded plane, in input order; degenerate normals skipped.
List<_Seed> _seedsFromDetected(List<ScanPlaneInfo> planes) {
  final seeds = <_Seed>[];
  for (var i = 0; i < planes.length; i++) {
    final p = planes[i];
    final len = math.sqrt(p.nx * p.nx + p.ny * p.ny + p.nz * p.nz);
    if (!len.isFinite || len <= _seedNormalEpsilon) continue;
    final n = Vector3(p.nx / len, p.ny / len, p.nz / len);
    seeds.add(_Seed(n, n.x * p.cx + n.y * p.cy + n.z * p.cz, i));
  }
  return seeds;
}

/// Dominant-normal histogram fallback over the mesh's TRIANGLE normals:
/// one (position, unit normal) sample per triangle, binned and split by
/// [_seedsFromSamples]. Unchanged behaviour for indexed meshes — triangle
/// order and arithmetic are preserved exactly.
List<_Seed> _seedsFromHistogram(MeshData mesh, PlaneFitOptions o) {
  final triangleCount = mesh.triangleCount;
  if (triangleCount == 0) return const [];
  final band = math.max(
    o.distanceBandVoxels * o.voxelSizeMeters,
    o.distanceBandMinMeters,
  );
  final minCount = math.max(
    _histogramMinSupportTriangles,
    (_histogramMinSupportFraction * triangleCount).ceil(),
  );
  return _seedsFromSamples(_triangleNormalSamples(mesh), minCount, band, o);
}

/// Dominant-normal histogram over a positions-only point cloud: the
/// decimated subset of points that carries an estimated normal
/// ([_estimatePointNormals]) bins exactly like the triangle histogram, with
/// plane offsets planified against the bin mean normals
/// ([_planifySampleOffsets] — why). This is what lets a live snapshot with
/// no ARCore planes and no previous objects seed its first surfaces.
List<_Seed> _seedsFromPointSamples(
  Float32List positions,
  Float32List normals,
  Float64List normalLen,
  double band,
  PlaneFitOptions o,
) {
  final samples = _NormalSamples();
  for (var v = 0; v < normalLen.length; v++) {
    final len = normalLen[v];
    if (!(len > _normalLengthEpsilon)) continue;
    samples.add(
      positions[v * 3],
      positions[v * 3 + 1],
      positions[v * 3 + 2],
      normals[v * 3],
      normals[v * 3 + 1],
      normals[v * 3 + 2],
    );
  }
  if (samples.count == 0) return const [];
  final minCount = math.max(
    _histogramMinSupportSamples,
    (_histogramMinSupportFraction * samples.count).ceil(),
  );
  return _seedsFromSamples(
    samples,
    minCount,
    band,
    o,
    sampleOffsets: _planifySampleOffsets(samples, o),
  );
}

/// Per-sample plane offsets measured against the sample's BIN MEAN normal
/// rather than the sample's own normal.
///
/// Why: a sample's tilt error correlates with its in-plane position. A
/// floor point at x = 20 m whose estimated normal tilts 3° reports
/// n·p ≈ ±1 m — the offsets of ONE flat surface smear over metres and the
/// offset-gap split fuses floor and ceiling into one phantom mid-air
/// plane. The bin mean is a clean axis (the tilts average out), so the
/// offsets read the surfaces' true depths (± noise). The bin assignment
/// here is the same cube map [_seedsFromSamples] bins with, so every
/// offset lands in the bin that will seed it. Deterministic.
Float64List _planifySampleOffsets(_NormalSamples samples, PlaneFitOptions o) {
  var grid = math.max(1, o.histogramBins ~/ _histogramFaceGridDivisor);
  if (grid.isEven) grid -= 1;
  final binCount = 6 * grid * grid;
  final sum = Float64List(binCount * 4);
  final tally = Uint32List(binCount);
  final bins = Int32List(samples.count);
  final pos = samples.positions;
  final nrm = samples.normals;
  for (var t = 0; t < samples.count; t++) {
    final bin = _cubeNormalBin(
      nrm[t * 3],
      nrm[t * 3 + 1],
      nrm[t * 3 + 2],
      grid,
    );
    bins[t] = bin;
    tally[bin]++;
    sum[bin * 4] += nrm[t * 3];
    sum[bin * 4 + 1] += nrm[t * 3 + 1];
    sum[bin * 4 + 2] += nrm[t * 3 + 2];
  }
  final offsets = Float64List(samples.count);
  for (var t = 0; t < samples.count; t++) {
    final count = tally[bins[t]];
    var mx = sum[bins[t] * 4] / count;
    var my = sum[bins[t] * 4 + 1] / count;
    var mz = sum[bins[t] * 4 + 2] / count;
    final len = math.sqrt(mx * mx + my * my + mz * mz);
    if (!len.isFinite || len <= _seedNormalEpsilon) continue;
    mx /= len;
    my /= len;
    mz /= len;
    offsets[t] =
        mx * pos[t * 3] + my * pos[t * 3 + 1] + mz * pos[t * 3 + 2];
  }
  return offsets;
}

/// (position, unit normal) samples for the points no surviving region
/// explains — the residual seeding input. A point is unexplained when no
/// region claimed it AND its distance to every surviving region's plane
/// exceeds the band: points within the band are that region's own
/// gate-failure fringe (noise-jittered vertices of an already-fitted
/// surface), not a new surface — seeding them would grow phantom tilted
/// planes out of garbage normals. Points without a usable normal (the
/// non-estimated bulk of a positions-only cloud) cannot be sampled; mesh
/// channel normals are normalized here on the fly.
_NormalSamples _unclaimedNormalSamples(
  Float32List positions,
  Float32List normals,
  Float64List normalLen,
  Uint8List claimed,
  List<_Region> regions,
  double band,
) {
  final samples = _NormalSamples();
  final planes = [
    for (final r in regions)
      (nx: r.normal.x, ny: r.normal.y, nz: r.normal.z, d: r.d),
  ];
  for (var v = 0; v < normalLen.length; v++) {
    if (claimed[v] != 0) continue;
    final len = normalLen[v];
    if (!(len > _normalLengthEpsilon)) continue;
    final px = positions[v * 3];
    final py = positions[v * 3 + 1];
    final pz = positions[v * 3 + 2];
    var explained = false;
    for (final p in planes) {
      final sd = p.nx * px + p.ny * py + p.nz * pz - p.d;
      if (sd.abs() <= band) {
        explained = true;
        break;
      }
    }
    if (explained) continue;
    samples.add(
      px,
      py,
      pz,
      normals[v * 3] / len,
      normals[v * 3 + 1] / len,
      normals[v * 3 + 2] / len,
    );
  }
  return samples;
}

/// Flat, growable (position, unit normal) sample list.
class _NormalSamples {
  final positions = <double>[];
  final normals = <double>[];

  int get count => positions.length ~/ 3;

  void add(
    double px,
    double py,
    double pz,
    double nx,
    double ny,
    double nz,
  ) {
    positions
      ..add(px)
      ..add(py)
      ..add(pz);
    normals
      ..add(nx)
      ..add(ny)
      ..add(nz);
  }
}

/// One sample per triangle: the triangle's unit normal and centroid, in
/// triangle order (so histogram accumulation matches the previous
/// in-loop arithmetic bit for bit). Degenerate triangles are skipped.
_NormalSamples _triangleNormalSamples(MeshData mesh) {
  final samples = _NormalSamples();
  final pos = mesh.positions;
  final idx = mesh.indices;
  final vc = mesh.vertexCount;
  for (var t = 0; t + 2 < idx.length; t += 3) {
    final a = idx[t], b = idx[t + 1], c = idx[t + 2];
    if (a >= vc || b >= vc || c >= vc) continue;
    final ax = pos[a * 3], ay = pos[a * 3 + 1], az = pos[a * 3 + 2];
    final e1x = pos[b * 3] - ax;
    final e1y = pos[b * 3 + 1] - ay;
    final e1z = pos[b * 3 + 2] - az;
    final e2x = pos[c * 3] - ax;
    final e2y = pos[c * 3 + 1] - ay;
    final e2z = pos[c * 3 + 2] - az;
    var nx = e1y * e2z - e1z * e2y;
    var ny = e1z * e2x - e1x * e2z;
    var nz = e1x * e2y - e1y * e2x;
    final len = math.sqrt(nx * nx + ny * ny + nz * nz);
    if (!len.isFinite || len <= 1e-12) continue;
    nx /= len;
    ny /= len;
    nz /= len;
    final ccx = (ax + pos[b * 3] + pos[c * 3]) / 3;
    final ccy = (ay + pos[b * 3 + 1] + pos[c * 3 + 1]) / 3;
    final ccz = (az + pos[b * 3 + 2] + pos[c * 3 + 2]) / 3;
    samples.add(ccx, ccy, ccz, nx, ny, nz);
  }
  return samples;
}

/// Dominant-normal histogram over (position, unit normal) samples —
/// bins the normals on a unit-cube map — each sample joins the face of its
/// dominant axis, then a coarse (u, v) grid inside that face — seeds the
/// well-supported bins, strongest first, merged within the separation
/// angle, capped. [sampleOffsets], when given, supplies each sample's
/// signed plane offset (the positions-only path passes the points'
/// neighbourhood plane fits); otherwise the offset is n·p, the triangle
/// path's original arithmetic.
///
/// Two properties the classic (theta, phi) grid lacks:
///   • Pole-hugging normals (a floor's or ceiling's ±y) smear across every
///     azimuth bin, so no single bin clears the support threshold; cube
///     faces keep them together.
///   • Each bin's samples are split by SIGNED plane offset: two parallel
///     surfaces (both walls along one axis, floor + ceiling) share an
///     orientation, and their mean offset is a plane that exists nowhere in
///     the mesh. One seed per offset cluster.
List<_Seed> _seedsFromSamples(
  _NormalSamples samples,
  int minCount,
  double band,
  PlaneFitOptions o, {
  Float64List? sampleOffsets,
}) {
  final sampleCount = samples.count;
  if (sampleCount == 0) return const [];
  final gap = _histogramOffsetGapBands * band;
  var grid = math.max(1, o.histogramBins ~/ _histogramFaceGridDivisor);
  // Odd grid: the exact axis normal sits in the middle of the centre cell.
  // An even grid splits a face's near-axis normals across a sign boundary,
  // and each half then seeds the same plane with a tilt-biased offset (the
  // cell conditions the normal noise, which correlates with the in-plane
  // position, shifting the mean offset by noise × extent) — offsets that
  // differ by more than the merge gap on wide surfaces.
  if (grid.isEven) grid -= 1;
  final binCount = 6 * grid * grid;
  final sum = Float64List(binCount * 4); // per bin: nx, ny, nz, offset
  final tally = Uint32List(binCount);
  // Per-bin signed offsets (unit normal · position) for the surface split
  // below.
  final offsets = List<List<double>>.generate(binCount, (_) => <double>[]);
  final pos = samples.positions;
  final nrm = samples.normals;
  for (var t = 0; t < sampleCount; t++) {
    final nx = nrm[t * 3];
    final ny = nrm[t * 3 + 1];
    final nz = nrm[t * 3 + 2];
    final bin = _cubeNormalBin(nx, ny, nz, grid);
    tally[bin]++;
    sum[bin * 4] += nx;
    sum[bin * 4 + 1] += ny;
    sum[bin * 4 + 2] += nz;
    final off = sampleOffsets != null
        ? sampleOffsets[t]
        : nx * pos[t * 3] + ny * pos[t * 3 + 1] + nz * pos[t * 3 + 2];
    sum[bin * 4 + 3] += off;
    offsets[bin].add(off);
  }

  final candidates = <int>[];
  for (var bin = 0; bin < binCount; bin++) {
    if (tally[bin] >= minCount) candidates.add(bin);
  }
  candidates.sort((a, b) {
    final c = tally[b].compareTo(tally[a]);
    return c != 0 ? c : a.compareTo(b);
  });

  final cosSep = math.cos(_histogramMinSeparationRad);
  final kept = <_Seed>[];
  for (final bin in candidates) {
    if (kept.length >= _maxHistogramSeeds) break;
    final count = tally[bin];
    var nx = sum[bin * 4] / count;
    var ny = sum[bin * 4 + 1] / count;
    var nz = sum[bin * 4 + 2] / count;
    final len = math.sqrt(nx * nx + ny * ny + nz * nz);
    if (!len.isFinite || len <= _seedNormalEpsilon) continue;
    nx /= len;
    ny /= len;
    nz /= len;
    // Split the bin's signed offsets into surfaces: one noisy plane's own
    // spread stays within a couple of distance bands, distinct parallel
    // surfaces lie further apart. Ascending scan → deterministic clusters.
    final offs = offsets[bin]..sort();
    var start = 0;
    for (var i = 1; i <= offs.length; i++) {
      if (i < offs.length && offs[i] - offs[i - 1] <= gap) continue;
      final clusterCount = i - start;
      if (clusterCount >= minCount && kept.length < _maxHistogramSeeds) {
        var d = 0.0;
        for (var k = start; k < i; k++) {
          d += offs[k];
        }
        d /= clusterCount;
        var duplicate = false;
        for (final k in kept) {
          final dot = k.normal.x * nx + k.normal.y * ny + k.normal.z * nz;
          if (dot >= cosSep && (k.d - d).abs() <= gap) {
            duplicate = true;
            break;
          }
        }
        if (!duplicate) {
          kept.add(_Seed(Vector3(nx, ny, nz), d, -1));
        }
      }
      start = i;
    }
  }
  return kept;
}

/// Cube-face bin of a (unit) normal on the histogram's map: the face of the
/// dominant axis (ties to the earliest axis — x, y, z — deterministic; the
/// (u, v) minors are the two other components in [−1, 1]), then the coarse
/// (u, v) cell inside that face. Shared by the seeding histogram and the
/// offset planifier so both bin identically.
int _cubeNormalBin(double nx, double ny, double nz, int grid) {
  final absX = nx.abs(), absY = ny.abs(), absZ = nz.abs();
  int face;
  double u, v;
  if (absX >= absY && absX >= absZ) {
    face = nx >= 0 ? 0 : 1;
    u = ny;
    v = nz;
  } else if (absY >= absZ) {
    face = ny >= 0 ? 2 : 3;
    u = nx;
    v = nz;
  } else {
    face = nz >= 0 ? 4 : 5;
    u = nx;
    v = ny;
  }
  var ub = ((u + 1) / 2 * grid).floor();
  if (ub < 0) ub = 0;
  if (ub >= grid) ub = grid - 1;
  var vb = ((v + 1) / 2 * grid).floor();
  if (vb < 0) vb = 0;
  if (vb >= grid) vb = grid - 1;
  return (face * grid + ub) * grid + vb;
}

/// Whether residual [seed] re-seeds a plane a surviving region already
/// holds — axis within the merge angle, plane gap (at the region's
/// centroid, so tilted pieces of one surface compare cleanly) below one
/// band. Earlier (detected/previous) objects keep priority: the residual
/// search exists for the surfaces they never covered.
bool _seedDuplicatesRegion(_Seed seed, List<_Region> regions, double band) {
  final cosMerge = math.cos(_mergeMaxAngleDeg * math.pi / 180.0);
  for (final r in regions) {
    final dot = seed.normal.dot(r.normal);
    if (dot.abs() < cosMerge) continue;
    final c = r.centroid;
    final gap = (seed.normal.x * c.x + seed.normal.y * c.y +
                seed.normal.z * c.z - seed.d) -
        (r.normal.x * c.x + r.normal.y * c.y + r.normal.z * c.z - r.d);
    if (gap.abs() < band) return true;
  }
  return false;
}

// ── assignment / refinement ──────────────────────────────────────────────────

/// Every vertex joins at most one seed: the nearest containing seed (smallest
/// |signed distance| within the band AND passing the normal gate), ties to
/// the earliest seed in input order. Deterministic. When [blocked] is given,
/// its non-zero vertices are skipped (they are claimed by an earlier,
/// higher-priority region).
List<int> _assignOwner(
  List<_Seed> seeds,
  Float32List positions,
  Float32List normals,
  Float64List normalLen,
  double band,
  PlaneFitOptions o, {
  Uint8List? blocked,
}) {
  final vertexCount = normalLen.length;
  final owner = List<int>.filled(vertexCount, -1);
  for (var v = 0; v < vertexCount; v++) {
    if (blocked != null && blocked[v] != 0) continue;
    final px = positions[v * 3];
    final py = positions[v * 3 + 1];
    final pz = positions[v * 3 + 2];
    final vx = normals[v * 3];
    final vy = normals[v * 3 + 1];
    final vz = normals[v * 3 + 2];
    final vl = normalLen[v];
    final testNormal = vl > _normalLengthEpsilon;
    var best = -1;
    var bestAbs = double.infinity;
    for (var s = 0; s < seeds.length; s++) {
      final n = seeds[s].normal;
      final sd = n.x * px + n.y * py + n.z * pz - seeds[s].d;
      final a = sd.abs();
      if (a > band) continue;
      if (testNormal) {
        // Sign-invariant axis agreement: scan meshes carry no global normal
        // orientation (raw per-face winding flows straight through
        // recomputeNormals), so a planar vertex's normal is as often
        // anti-parallel as parallel to the seed. A plane constrains the
        // AXIS, not the direction — compare absolute dots.
        final dot = (vx * n.x + vy * n.y + vz * n.z) / vl;
        if (dot.abs() < o.normalDotThreshold) continue;
      }
      if (a < bestAbs) {
        bestAbs = a;
        best = s;
      }
    }
    owner[v] = best;
  }
  return owner;
}

/// The bounded assign → refine → re-grow loop shared by every fit round
/// (the initial seeds, the weak-seed retries, the residual rounds).
///
/// One re-grow can stop short when the seed plane was slightly off: the
/// first refinement pulls it onto the surface, and the region only reaches
/// its full extent on the next grow. An iteration that would SHRINK a
/// region is rejected instead (the refinement pulled the plane off part of
/// its own region — e.g. a corrugated surface whose crests and troughs
/// straddle the distance band): the previous assignment and planes are
/// kept and the loop stops.
List<int> _growRefineLoop(
  List<_Seed> seeds,
  List<int> owner,
  Float32List positions,
  Float32List normals,
  Float64List normalLen,
  double band,
  PlaneFitOptions o, {
  Uint8List? blocked,
}) {
  for (var i = 0; i < _maxGrowRefineIterations; i++) {
    final planeSnapshot = [
      for (final s in seeds) (normal: Vector3.copy(s.normal), d: s.d),
    ];
    final moved = _refineSeeds(seeds, owner, positions, o);
    final regrown = _assignOwner(
      seeds,
      positions,
      normals,
      normalLen,
      band,
      o,
      blocked: blocked,
    );
    final sizesBefore = _regionSizes(owner, seeds.length);
    final sizesAfter = _regionSizes(regrown, seeds.length);
    var shrank = false;
    for (var s = 0; s < seeds.length; s++) {
      if (sizesAfter[s] < sizesBefore[s]) {
        shrank = true;
        break;
      }
    }
    if (shrank) {
      for (var s = 0; s < seeds.length; s++) {
        seeds[s]
          ..normal = planeSnapshot[s].normal
          ..d = planeSnapshot[s].d;
      }
      break;
    }
    final stable = !moved && _sameOwner(owner, regrown);
    owner = regrown;
    if (stable) break;
  }
  return owner;
}

/// A seed whose first region is too small gets wider bands before it is
/// given up on: grow at 2×, then 3× the distance band (refining between),
/// then tighten back through the normal grow/refine loop at the base band.
/// The widened passes may only claim points no surviving region holds
/// ([claimed]). Returns the tightened region, or null when no attempt
/// clears [PlaneFitOptions.minRegionPoints] — the caller then drops the
/// seed without claiming anything.
List<int>? _growWeakSeed({
  required _Seed seed,
  required Float32List positions,
  required Float32List normals,
  required Float64List normalLen,
  required double band,
  required PlaneFitOptions o,
  required Uint8List claimed,
}) {
  var verts = <int>[];
  for (final factor in _weakBandRetryFactors) {
    final wideBand = band * factor;
    var wide = _assignOwner(
      [seed],
      positions,
      normals,
      normalLen,
      wideBand,
      o,
      blocked: claimed,
    );
    wide = _growRefineLoop(
      [seed],
      wide,
      positions,
      normals,
      normalLen,
      wideBand,
      o,
      blocked: claimed,
    );
    verts = [
      for (var v = 0; v < wide.length; v++)
        if (wide[v] >= 0) v,
    ];
    if (verts.length >= o.minRegionPoints) break;
  }
  if (verts.length < o.minRegionPoints) return null;

  // Tighten: the wide band may have swept up points the base band rejects.
  var tight = _assignOwner(
    [seed],
    positions,
    normals,
    normalLen,
    band,
    o,
    blocked: claimed,
  );
  tight = _growRefineLoop(
    [seed],
    tight,
    positions,
    normals,
    normalLen,
    band,
    o,
    blocked: claimed,
  );
  final tightened = [
    for (var v = 0; v < tight.length; v++)
      if (tight[v] >= 0) v,
  ];
  if (tightened.length < o.minRegionPoints) return null;
  return tightened;
}

/// Weighted least-squares refinement of every seed that has a region; the
/// refined normal keeps the seed's orientation. Returns whether any seed's
/// plane actually changed (the same region refits to the same plane, so a
/// second pass over a stable region reports false) — callers re-grow against
/// the refined planes afterwards.
bool _refineSeeds(
  List<_Seed> seeds,
  List<int> owner,
  Float32List positions,
  PlaneFitOptions o,
) {
  final vertexCount = owner.length;
  final regions = List<List<int>>.generate(seeds.length, (_) => <int>[]);
  for (var v = 0; v < vertexCount; v++) {
    final s = owner[v];
    if (s >= 0) regions[s].add(v);
  }
  var moved = false;
  for (var s = 0; s < seeds.length; s++) {
    final verts = regions[s];
    if (verts.length < 3) continue;
    final (:normal, :centroid) = weightedPlaneFit(positions, verts);
    if (normal.length2 <= 0) continue; // degenerate: keep the seed plane
    final seed = seeds[s];
    final aligned = normal.dot(seed.normal) >= 0
        ? normal
        : Vector3(-normal.x, -normal.y, -normal.z);
    final len = aligned.length;
    if (!len.isFinite || len <= 0) continue;
    aligned.scale(1 / len);
    final d = aligned.dot(centroid);
    if (aligned.x != seed.normal.x ||
        aligned.y != seed.normal.y ||
        aligned.z != seed.normal.z ||
        d != seed.d) {
      seed
        ..normal = aligned
        ..d = d;
      moved = true;
    }
  }
  return moved;
}

/// Element-wise equality of two owner lists (same length by construction).
bool _sameOwner(List<int> a, List<int> b) {
  for (var v = 0; v < a.length; v++) {
    if (a[v] != b[v]) return false;
  }
  return true;
}

/// Vertex count per seed in an owner list (index −1 is unowned and ignored).
List<int> _regionSizes(List<int> owner, int seedCount) {
  final sizes = List<int>.filled(seedCount, 0);
  for (final s in owner) {
    if (s >= 0) sizes[s]++;
  }
  return sizes;
}

// ── region geometry: hull, outline, extents ──────────────────────────────────

class _Region {
  _Region({
    required this.seedIndex,
    required this.detectedIndex,
    required this.verts,
    required this.centroid,
    required this.normal,
    required this.d,
    required this.t1,
    required this.t2,
    required this.outline,
    required this.uMin,
    required this.uMax,
    required this.vMin,
    required this.vMax,
    required this.rectArea,
    required this.polygonArea,
    required this.nExtent,
    required this.rms,
  });

  final int seedIndex;
  final int detectedIndex;
  final List<int> verts;
  final Vector3 centroid;
  final Vector3 normal;
  final double d;
  final Vector3 t1;
  final Vector3 t2;
  final List<Vector3> outline;
  final double uMin, uMax, vMin, vMax;
  final double rectArea;
  final double polygonArea;
  final double nExtent;
  final double rms;

  double get uExtent => uMax - uMin;
  double get vExtent => vMax - vMin;
}

/// Inlier centroid, plane basis, convex-hull outline (simplified to at most
/// 16 vertices), extents, polygon area and RMS residual for one region.
/// Returns null only when the region is too small to measure.
_Region? _buildRegion({
  required int seedIndex,
  required int detectedIndex,
  required List<int> verts,
  required Float32List positions,
  required Vector3 normal,
  required double d,
  required double band,
}) {
  final count = verts.length;
  if (count < 3) return null;

  var cx = 0.0, cy = 0.0, cz = 0.0;
  for (final v in verts) {
    cx += positions[v * 3];
    cy += positions[v * 3 + 1];
    cz += positions[v * 3 + 2];
  }
  cx /= count;
  cy /= count;
  cz /= count;
  final centroid = Vector3(cx, cy, cz);

  final frame = PrimitiveFrame.fromNormal(normal, centroid);
  final t1 = frame.basis[0];
  final t2 = frame.basis[1];

  final us = <double>[];
  final vs = <double>[];
  var uMin = double.infinity, uMax = -double.infinity;
  var vMin = double.infinity, vMax = -double.infinity;
  var sMin = double.infinity, sMax = -double.infinity;
  var sumSq = 0.0;
  for (final v in verts) {
    final dx = positions[v * 3] - cx;
    final dy = positions[v * 3 + 1] - cy;
    final dz = positions[v * 3 + 2] - cz;
    final u = dx * t1.x + dy * t1.y + dz * t1.z;
    final w = dx * t2.x + dy * t2.y + dz * t2.z;
    us.add(u);
    vs.add(w);
    if (u < uMin) uMin = u;
    if (u > uMax) uMax = u;
    if (w < vMin) vMin = w;
    if (w > vMax) vMax = w;
    final s = normal.x * positions[v * 3] +
        normal.y * positions[v * 3 + 1] +
        normal.z * positions[v * 3 + 2] -
        d;
    sumSq += s * s;
    if (s < sMin) sMin = s;
    if (s > sMax) sMax = s;
  }

  var loop = _convexHull(us, vs);
  if (loop.length < 3) {
    // Degenerate (collinear or single-point) region: fall back to the
    // bounding rectangle so the outline still closes with ≥ 3 points.
    us
      ..add(uMin)
      ..add(uMax)
      ..add(uMax)
      ..add(uMin);
    vs
      ..add(vMin)
      ..add(vMin)
      ..add(vMax)
      ..add(vMax);
    loop = [count, count + 1, count + 2, count + 3];
  }
  loop = _simplifyLoop(loop, us, vs, _maxOutlineVertices);

  final outline = <Vector3>[
    for (final k in loop)
      Vector3(
        cx + us[k] * t1.x + vs[k] * t2.x,
        cy + us[k] * t1.y + vs[k] * t2.y,
        cz + us[k] * t1.z + vs[k] * t2.z,
      ),
  ];

  return _Region(
    seedIndex: seedIndex,
    detectedIndex: detectedIndex,
    verts: verts,
    centroid: centroid,
    normal: Vector3.copy(normal),
    d: d,
    t1: Vector3.copy(t1),
    t2: Vector3.copy(t2),
    outline: outline,
    uMin: uMin,
    uMax: uMax,
    vMin: vMin,
    vMax: vMax,
    rectArea: (uMax - uMin) * (vMax - vMin),
    polygonArea: _loopArea(loop, us, vs),
    nExtent: sMax - sMin,
    rms: math.sqrt(sumSq / count),
  );
}

/// Andrew's monotone chain, strictly convex (collinear points dropped):
/// returns the hull indices counter-clockwise in (u, v), i.e. CCW when
/// viewed from the plane-normal side.
List<int> _convexHull(List<double> xs, List<double> ys) {
  final n = xs.length;
  final order = List<int>.generate(n, (i) => i)
    ..sort((a, b) {
      final c = xs[a].compareTo(xs[b]);
      return c != 0 ? c : ys[a].compareTo(ys[b]);
    });
  final lower = <int>[];
  for (final i in order) {
    while (lower.length >= 2 &&
        _hullCross(lower[lower.length - 2], lower.last, i, xs, ys) <=
            _hullEpsilon) {
      lower.removeLast();
    }
    lower.add(i);
  }
  final upper = <int>[];
  for (var k = order.length - 1; k >= 0; k--) {
    final i = order[k];
    while (upper.length >= 2 &&
        _hullCross(upper[upper.length - 2], upper.last, i, xs, ys) <=
            _hullEpsilon) {
      upper.removeLast();
    }
    upper.add(i);
  }
  lower.removeLast();
  upper.removeLast();
  return [...lower, ...upper];
}

double _hullCross(
  int o,
  int a,
  int b,
  List<double> xs,
  List<double> ys,
) =>
    (xs[a] - xs[o]) * (ys[b] - ys[o]) - (ys[a] - ys[o]) * (xs[b] - xs[o]);

/// Shrinks a closed index loop to at most [maxVertices] points by repeatedly
/// removing the vertex that deviates least from its neighbours' segment
/// (deterministic; first minimum wins).
List<int> _simplifyLoop(
  List<int> loop,
  List<double> xs,
  List<double> ys,
  int maxVertices,
) {
  final pts = List<int>.of(loop);
  while (pts.length > maxVertices) {
    final n = pts.length;
    var bestI = -1;
    var bestD = double.infinity;
    for (var i = 0; i < n; i++) {
      final prev = pts[(i + n - 1) % n];
      final b = pts[i];
      final next = pts[(i + 1) % n];
      final dist = _pointSegmentDistance(
        xs[b], ys[b], xs[prev], ys[prev], xs[next], ys[next],
      );
      if (dist < bestD) {
        bestD = dist;
        bestI = i;
      }
    }
    if (bestI < 0) break;
    pts.removeAt(bestI);
  }
  return pts;
}

double _loopArea(List<int> loop, List<double> xs, List<double> ys) {
  var sum = 0.0;
  final n = loop.length;
  for (var i = 0; i < n; i++) {
    final a = loop[i];
    final b = loop[(i + 1) % n];
    sum += xs[a] * ys[b] - xs[b] * ys[a];
  }
  return (sum / 2).abs();
}

double _pointSegmentDistance(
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

// ── merging coplanar neighbours ──────────────────────────────────────────────

/// Merge coplanar neighbouring regions in place until none mergeable is
/// left: two regions merge when their plane axes agree within
/// [_mergeMaxAngleDeg] (absolute dot), the plane gap at the midpoint of
/// their centroids is below the distance band, and their outlines'
/// bounding boxes overlap or touch within one voxel. The merged region
/// refits its plane over the union ([weightedPlaneFit]), so it carries the
/// union outline (recomputed hull), the summed inliers and the combined
/// RMS. The survivor keeps a detected plane's identity — its user road tag
/// rides along — otherwise the larger region's. Deterministic: lowest-index
/// pairs merge first.
void _mergeCoplanarRegions(
  List<_Region> regions,
  Float32List positions,
  double band,
  PlaneFitOptions o,
) {
  if (regions.length < 2) return;
  final cosMerge = math.cos(_mergeMaxAngleDeg * math.pi / 180.0);
  var mergedAny = true;
  while (mergedAny) {
    mergedAny = false;
    for (var i = 0; i < regions.length && !mergedAny; i++) {
      for (var j = i + 1; j < regions.length; j++) {
        if (!_mergeable(regions[i], regions[j], cosMerge, band, o)) continue;
        final a = regions[i];
        final b = regions[j];
        final _Region keep;
        if (a.detectedIndex >= 0 != (b.detectedIndex >= 0)) {
          keep = a.detectedIndex >= 0 ? a : b;
        } else {
          keep = a.verts.length >= b.verts.length ? a : b;
        }
        final union = List<int>.of(a.verts)..addAll(b.verts)..sort();
        final fit = weightedPlaneFit(positions, union);
        Vector3 normal;
        double d;
        if (fit.normal.length2 <= 0) {
          // Degenerate union: keep the survivor's fitted plane.
          normal = keep.normal;
          d = keep.d;
        } else {
          // Keep the survivor's orientation (the road tag and downstream
          // consumers read the sign).
          normal = fit.normal.dot(keep.normal) < 0
              ? -fit.normal
              : fit.normal;
          d = normal.dot(fit.centroid);
        }
        final merged = _buildRegion(
          seedIndex: keep.seedIndex,
          detectedIndex: keep.detectedIndex,
          verts: union,
          positions: positions,
          normal: normal,
          d: d,
          band: band,
        );
        if (merged == null) continue;
        regions[i] = merged;
        regions.removeAt(j);
        mergedAny = true;
        break;
      }
    }
  }
}

/// The coplanar-merge gate: axes within [cosMerge], plane gap below one
/// [band] where the pieces actually are, outlines overlapping or touching
/// within one voxel.
bool _mergeable(
  _Region a,
  _Region b,
  double cosMerge,
  double band,
  PlaneFitOptions o,
) {
  final dot = a.normal.dot(b.normal);
  if (dot.abs() < cosMerge) return false;
  // The gap between the two planes, measured at the midpoint of their
  // centroids. For parallel pieces this IS the raw offset difference; for
  // slightly tilted pieces of one surface it reads the local gap instead
  // of tilt × distance (two ±0.3° strips of one floor sit 3 cm apart in
  // raw d three metres along the corridor, yet are the same plane).
  final mx = (a.centroid.x + b.centroid.x) / 2;
  final my = (a.centroid.y + b.centroid.y) / 2;
  final mz = (a.centroid.z + b.centroid.z) / 2;
  final gap = (a.normal.x * mx + a.normal.y * my + a.normal.z * mz - a.d)
      .abs();
  if (gap >= band) return false;
  return _outlinesTouch(a, b, o.voxelSizeMeters);
}

/// Axis-aligned overlap test with one-voxel tolerance: two regions'
/// outline bounding boxes must overlap or touch when grown by [voxel] on
/// every side. The hull's AABB is the inliers' AABB.
bool _outlinesTouch(_Region a, _Region b, double voxel) {
  var aMinX = double.infinity, aMinY = double.infinity, aMinZ = double.infinity;
  var aMaxX = -double.infinity, aMaxY = -double.infinity, aMaxZ = -double.infinity;
  for (final p in a.outline) {
    if (p.x < aMinX) aMinX = p.x;
    if (p.y < aMinY) aMinY = p.y;
    if (p.z < aMinZ) aMinZ = p.z;
    if (p.x > aMaxX) aMaxX = p.x;
    if (p.y > aMaxY) aMaxY = p.y;
    if (p.z > aMaxZ) aMaxZ = p.z;
  }
  var bMinX = double.infinity, bMinY = double.infinity, bMinZ = double.infinity;
  var bMaxX = -double.infinity, bMaxY = -double.infinity, bMaxZ = -double.infinity;
  for (final p in b.outline) {
    if (p.x < bMinX) bMinX = p.x;
    if (p.y < bMinY) bMinY = p.y;
    if (p.z < bMinZ) bMinZ = p.z;
    if (p.x > bMaxX) bMaxX = p.x;
    if (p.y > bMaxY) bMaxY = p.y;
    if (p.z > bMaxZ) bMaxZ = p.z;
  }
  return aMinX <= bMaxX + voxel &&
      bMinX <= aMaxX + voxel &&
      aMinY <= bMaxY + voxel &&
      bMinY <= aMaxY + voxel &&
      aMinZ <= bMaxZ + voxel &&
      bMinZ <= aMaxZ + voxel;
}

// ── ripple measurement (sheet-pile gate) ─────────────────────────────────────

/// Periodic signed-distance pattern along the in-plane axis perpendicular to
/// the wall's long axis:
///
///   1. amplitude = RMS of the inlier signed distances; below the minimum
///      (flat walls, pure noise) there is no ripple;
///   2. the pattern is binned along the ripple axis at
///      rippleMinPeriodMeters / 2, per-bin mean signed distance;
///   3. normalized autocorrelation of the bin means over lags between the
///      minimum and maximum period; the smallest lag within tolerance of the
///      best correlation wins (fundamental, not harmonic) and must clear the
///      minimum correlation.
///
/// Returns (period, amplitude) or null. Deterministic.
({double period, double amplitude})? _measureRipple({
  required Float32List positions,
  required List<int> verts,
  required Vector3 centroid,
  required Vector3 tRipple,
  required Vector3 normal,
  required double d,
  required PlaneFitOptions options,
}) {
  final minPeriod = options.rippleMinPeriodMeters;
  final maxPeriod = options.rippleMaxPeriodMeters;
  if (!(minPeriod > 0) || !(maxPeriod > minPeriod)) return null;
  final count = verts.length;
  if (count < 3) return null;
  final binWidth = minPeriod / _rippleBinWidthDivisor;

  final qs = Float64List(count);
  final ss = Float64List(count);
  var qMin = double.infinity, qMax = -double.infinity;
  var sumSq = 0.0;
  for (var k = 0; k < count; k++) {
    final i = verts[k] * 3;
    final dx = positions[i] - centroid.x;
    final dy = positions[i + 1] - centroid.y;
    final dz = positions[i + 2] - centroid.z;
    final q = dx * tRipple.x + dy * tRipple.y + dz * tRipple.z;
    final s = normal.x * positions[i] +
        normal.y * positions[i + 1] +
        normal.z * positions[i + 2] -
        d;
    qs[k] = q;
    ss[k] = s;
    sumSq += s * s;
    if (q < qMin) qMin = q;
    if (q > qMax) qMax = q;
  }

  // Amplitude gate: rejects flat walls (RMS 0) and noise floors below the
  // minimum ripple amplitude. NaN-safe via the negated comparison.
  final amplitude = math.sqrt(sumSq / count);
  if (!(amplitude >= options.rippleMinAmplitudeMeters)) return null;
  if (qMax - qMin < binWidth) return null;

  final binCount = ((qMax - qMin) / binWidth).round() + 1;
  final binSum = Float64List(binCount);
  final binTally = Uint32List(binCount);
  for (var k = 0; k < count; k++) {
    // Round (not floor): coordinates jitter a few float32 ulps around exact
    // multiples of the bin width, and floor() would systematically drop the
    // boundary columns into the wrong bin.
    var b = ((qs[k] - qMin) / binWidth).round();
    if (b < 0) b = 0;
    if (b >= binCount) b = binCount - 1;
    binSum[b] += ss[k];
    binTally[b]++;
  }
  final mean = Float64List(binCount);
  var nonEmpty = 0;
  for (var b = 0; b < binCount; b++) {
    if (binTally[b] > 0) {
      mean[b] = binSum[b] / binTally[b];
      nonEmpty++;
    }
  }

  final minLag = math.max(1, (minPeriod / binWidth).floor());
  final maxLag = math.min(binCount - 1, (maxPeriod / binWidth).floor());
  if (nonEmpty < 3 || maxLag < minLag) return null;
  // Sampling guard: when the points are sparser than the bins, empty bins are
  // skipped below and each populated bin ends up compared with itself a few
  // steps along — a perfect correlation that is the sampling grid, not a
  // ripple. A real corrugation is sampled densely; require well-filled bins.
  if (nonEmpty / binCount < _rippleMinPopulatedBinFraction) return null;
  for (var b = 0; b < binCount; b++) {
    if (binTally[b] > 0 && binTally[b] < _rippleMinBinTally) return null;
  }

  final rs = Float64List(maxLag + 1);
  var bestR = -2.0;
  for (var lag = minLag; lag <= maxLag; lag++) {
    var num = 0.0, ea = 0.0, eb = 0.0;
    var pairs = 0;
    for (var b = 0; b + lag < binCount; b++) {
      if (binTally[b] == 0 || binTally[b + lag] == 0) continue;
      final v1 = mean[b], v2 = mean[b + lag];
      num += v1 * v2;
      ea += v1 * v1;
      eb += v2 * v2;
      pairs++;
    }
    if (pairs == 0 || ea <= 0 || eb <= 0) {
      rs[lag] = -1.0;
      continue;
    }
    final r = num / math.sqrt(ea * eb);
    rs[lag] = r;
    if (r > bestR) bestR = r;
  }
  if (bestR < _rippleMinCorrelation) return null;

  var bestLag = -1;
  for (var lag = minLag; lag <= maxLag; lag++) {
    if (rs[lag] >= bestR - _rippleCorrelationTolerance) {
      bestLag = lag;
      break;
    }
  }
  if (bestLag < 0) return null;
  final period = bestLag * binWidth;
  if (period < minPeriod || period >= maxPeriod) return null;
  return (period: period, amplitude: amplitude);
}

// ── numerics ─────────────────────────────────────────────────────────────────

/// Unit eigenvector of the smallest eigenvalue of the symmetric matrix
/// [[sxx, sxy, sxz], [sxy, syy, syz], [sxz, syz, szz]] — cyclic Jacobi,
/// deterministic sweep order. Zero vector when the solve fails.
Vector3 _smallestEigenvector(
  double sxx,
  double sxy,
  double sxz,
  double syy,
  double syz,
  double szz,
) {
  final a = [
    [sxx, sxy, sxz],
    [sxy, syy, syz],
    [sxz, syz, szz],
  ];
  final v = [
    [1.0, 0.0, 0.0],
    [0.0, 1.0, 0.0],
    [0.0, 0.0, 1.0],
  ];
  for (var sweep = 0; sweep < _maxJacobiSweeps; sweep++) {
    final off = math.sqrt(
      a[0][1] * a[0][1] + a[0][2] * a[0][2] + a[1][2] * a[1][2],
    );
    if (!off.isFinite || off <= _jacobiEpsilon) break;
    for (final (p, q) in [(0, 1), (0, 2), (1, 2)]) {
      final apq = a[p][q];
      if (apq.abs() <= _jacobiEpsilon) continue;
      final tau = (a[q][q] - a[p][p]) / (2 * apq);
      final t = _sign(tau) / (tau.abs() + math.sqrt(1 + tau * tau));
      final c = 1 / math.sqrt(1 + t * t);
      final s = t * c;
      for (var k = 0; k < 3; k++) {
        final akp = a[k][p], akq = a[k][q];
        a[k][p] = c * akp - s * akq;
        a[k][q] = s * akp + c * akq;
      }
      for (var k = 0; k < 3; k++) {
        final apk = a[p][k], aqk = a[q][k];
        a[p][k] = c * apk - s * aqk;
        a[q][k] = s * apk + c * aqk;
      }
      for (var k = 0; k < 3; k++) {
        final vkp = v[k][p], vkq = v[k][q];
        v[k][p] = c * vkp - s * vkq;
        v[k][q] = s * vkp + c * vkq;
      }
    }
  }
  var best = 0;
  if (a[1][1] < a[best][best]) best = 1;
  if (a[2][2] < a[best][best]) best = 2;
  final n = Vector3(v[0][best], v[1][best], v[2][best]);
  final len = n.length;
  if (!len.isFinite || len <= 0) return Vector3.zero();
  n.scale(1 / len);
  return n;
}

/// Per-point normals for a positions-only mesh (no triangle indices — the
/// live fitter's snapshots): a spatial-hash grid at the [cellSize] (the
/// distance band); for each point of a decimated subset (at most
/// [_pointNormalMaxEstimates], evenly strided) the up to
/// [_pointNormalMaxNeighbours] nearest points from the 3 × 3 × 3 block of
/// neighbouring cells define a local plane via [weightedPlaneFit] — the
/// plane's normal (smallest covariance eigenvector) is the point's. Fewer
/// than [_pointNormalMinNeighbours] candidates → zero normal: the point
/// skips the normal gate and the seeding sample set. Stored normals are
/// unit and canonically signed (dominant-axis component positive) so the
/// histogram sees one surface in one bin. Deterministic; read-only.
Float32List _estimatePointNormals(
  Float32List positions,
  int pointCount,
  double cellSize,
) {
  final normals = Float32List(pointCount * 3);
  if (pointCount < _pointNormalMinNeighbours ||
      !(cellSize > 0) ||
      !cellSize.isFinite) {
    return normals;
  }

  // Spatial hash: cell key → point indices, appended in index order.
  final grid = <int, List<int>>{};
  for (var v = 0; v < pointCount; v++) {
    final key = _cellKey(
      (positions[v * 3] / cellSize).floor(),
      (positions[v * 3 + 1] / cellSize).floor(),
      (positions[v * 3 + 2] / cellSize).floor(),
    );
    (grid[key] ??= <int>[]).add(v);
  }

  final stride = pointCount <= _pointNormalMaxEstimates
      ? 1
      : (pointCount + _pointNormalMaxEstimates - 1) ~/
          _pointNormalMaxEstimates;
  final candidates = <int>[];
  for (var v = 0; v < pointCount; v += stride) {
    final px = positions[v * 3];
    final py = positions[v * 3 + 1];
    final pz = positions[v * 3 + 2];
    final cx = (px / cellSize).floor();
    final cy = (py / cellSize).floor();
    final cz = (pz / cellSize).floor();
    candidates.clear();
    for (var dx = -1; dx <= 1; dx++) {
      for (var dy = -1; dy <= 1; dy++) {
        for (var dz = -1; dz <= 1; dz++) {
          final bucket = grid[_cellKey(cx + dx, cy + dy, cz + dz)];
          if (bucket != null) candidates.addAll(bucket);
        }
      }
    }
    if (candidates.length < _pointNormalMinNeighbours) continue;
    // Nearest first, ties by index — deterministic.
    candidates.sort((a, b) {
      final da = _dist2(positions, a, px, py, pz);
      final db = _dist2(positions, b, px, py, pz);
      if (da != db) return da < db ? -1 : 1;
      return a.compareTo(b);
    });
    if (candidates.length > _pointNormalMaxNeighbours) {
      candidates.length = _pointNormalMaxNeighbours;
    }
    final fit = weightedPlaneFit(positions, candidates);
    final n = fit.normal;
    if (n.length2 <= 0) continue;
    // Canonical sign: the dominant-axis component points positive, so a
    // planar surface's normals all land in the same histogram face.
    final ax = n.x.abs(), ay = n.y.abs(), az = n.z.abs();
    final positive = (ax >= ay && ax >= az)
        ? n.x >= 0
        : (ay >= az ? n.y >= 0 : n.z >= 0);
    normals[v * 3] = positive ? n.x : -n.x;
    normals[v * 3 + 1] = positive ? n.y : -n.y;
    normals[v * 3 + 2] = positive ? n.z : -n.z;
  }
  return normals;
}

/// 63-bit spatial-hash key for integer cell coordinates: each axis folded
/// into 21 bits above a 2^20 offset. Coordinates beyond ±2^20 cells collide
/// rather than overflow (candidate filtering happens by distance anyway).
int _cellKey(int cx, int cy, int cz) {
  const offset = 1 << 20;
  const mask = (1 << 21) - 1;
  final x = (cx + offset) & mask;
  final y = (cy + offset) & mask;
  final z = (cz + offset) & mask;
  return (x << 42) | (y << 21) | z;
}

double _dist2(Float32List positions, int a, double px, double py, double pz) {
  final dx = positions[a * 3] - px;
  final dy = positions[a * 3 + 1] - py;
  final dz = positions[a * 3 + 2] - pz;
  return dx * dx + dy * dy + dz * dz;
}

/// Vertex normals accumulated from adjacent triangle normals (raw sums; the
/// caller normalizes by length). Vertices without triangles stay zero.
Float32List _triangleVertexNormals(MeshData mesh) {
  final vc = mesh.vertexCount;
  final acc = Float32List(vc * 3);
  final idx = mesh.indices;
  final pos = mesh.positions;
  for (var t = 0; t + 2 < idx.length; t += 3) {
    final a = idx[t], b = idx[t + 1], c = idx[t + 2];
    if (a >= vc || b >= vc || c >= vc) continue;
    final ax = pos[a * 3], ay = pos[a * 3 + 1], az = pos[a * 3 + 2];
    final e1x = pos[b * 3] - ax;
    final e1y = pos[b * 3 + 1] - ay;
    final e1z = pos[b * 3 + 2] - az;
    final e2x = pos[c * 3] - ax;
    final e2y = pos[c * 3 + 1] - ay;
    final e2z = pos[c * 3 + 2] - az;
    var nx = e1y * e2z - e1z * e2y;
    var ny = e1z * e2x - e1x * e2z;
    var nz = e1x * e2y - e1y * e2x;
    final len = math.sqrt(nx * nx + ny * ny + nz * nz);
    if (!len.isFinite || len <= 1e-12) continue;
    nx /= len;
    ny /= len;
    nz /= len;
    acc[a * 3] += nx;
    acc[a * 3 + 1] += ny;
    acc[a * 3 + 2] += nz;
    acc[b * 3] += nx;
    acc[b * 3 + 1] += ny;
    acc[b * 3 + 2] += nz;
    acc[c * 3] += nx;
    acc[c * 3 + 1] += ny;
    acc[c * 3 + 2] += nz;
  }
  return acc;
}

double _sign(double x) => x >= 0 ? 1.0 : -1.0;

double _deg(double rad) => rad * 180.0 / math.pi;
