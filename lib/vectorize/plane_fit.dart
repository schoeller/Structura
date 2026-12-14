import 'dart:math' as math;
import 'dart:typed_data';

import 'package:vector_math/vector_math_64.dart';

import '../model/scan.dart';
import 'plane_objects.dart';

/// vectorize/plane_fit — the Phase 1 V1 plane fitter (post-capture, no ML).
///
/// Turns a scan mesh into parametric plane objects ([PrimitiveObject]):
///
///   0. Pre-fit exclusions (mesh points only, before anything seeds):
///      statistical OUTLIER REMOVAL drops scattered noise points whose
///      neighbour distances sit far above the cloud's typical spacing
///      (counted in [PlaneFitResult.removedOutlierCount]), and PIPE
///      DETECTION keeps points on a pipe-like cylinder out of the planes
///      (counted in [PlaneFitResult.pipePointCount]) — a curved pipe run
///      otherwise seeds phantom walls. Both report separately; neither is
///      counted as unclaimed.
///   1. Seeds: the scan's detected [ScanPlaneInfo]s (normal + centre) in
///      input order when present; otherwise a dominant-normal histogram —
///      over mesh triangle normals for indexed meshes, over estimated point
///      normals for positions-only snapshots (the live fitter's meshes) —
///      binned on a unit-cube map and split by signed offset; each offset
///      cluster seeds with its OWN samples' mean normal, so a surface that
///      shares a normal bin with a differently-tilted neighbour (a flat
///      trench floor beside a drift-tilted ground) does not inherit the
///      neighbour's tilt. After the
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
///   4. Regions below [PlaneFitOptions.minRegionPoints] are dropped
///      (feature points, when the caller passes any, count double toward
///      the support but a region still needs minRegionPoints/2 MESH
///      points).
///   5. Merge: coplanar neighbouring regions — axes within
///      [_mergeMaxAngleDeg], plane gap below the distance band at the
///      midpoint of the two regions' centroids, outlines overlapping or
///      touching within one voxel — become ONE object (union outline,
///      summed inliers, combined RMS): a corridor floor reported as six
///      pieces is one floor. Pieces of ONE THICK wall — same axis, gap up
///      to [maxThickWallGapMeters], in-plane outlines overlapping by
///      [thickWallMinOverlapFraction] of the smaller bounding rectangle —
///      merge too, and the merged object reports the extreme member
///      planes' spread as [PrimitiveObject.thicknessMeters]; a real
///      interior wall's surface is ~66 mm thick and once came out as four
///      overlapping wall objects. Pieces of ONE DRIFT-TILTED ceiling —
///      near-horizontal in the upper half of the height range, axes within
///      [PlaneFitOptions.ceilingMaxTiltDeg] of each other, gap up to
///      [maxThickCeilingGapMeters], outlines overlapping — merge the same
///      way: a real scan's single ceiling came out as patches of differing
///      tilt and height (drift while the phone points up).
///   6. Outline: convex hull of the inliers in the plane basis, simplified
///      to at most 16 vertices, written back as scan-frame points.
///   7. Classing (geometry only), against the mesh's HEIGHT RANGE: within
///      [PlaneFitOptions.groundMaxTiltDeg] of horizontal below the scan's
///      mid-height → ground; within [PlaneFitOptions.ceilingMaxTiltDeg] of
///      horizontal at or above mid-height → ceiling (the normal may point
///      either way — winding is arbitrary); within
///      [PlaneFitOptions.wallMaxTiltDeg] of vertical → wall; and, for
///      drift, within [PlaneFitOptions.wallMaxDriftTiltDeg] of vertical
///      with the centroid between the lower and upper quarters of the
///      height range → wall too (a ceiling-pointed scan drifts surfaces
///      off both bands without making them floors or ceilings). THEN, only
///      when every exact tilt rule failed, the HEIGHT BANDS finish what
///      drift started (real ceiling fragments bent 26–36° from
///      horizontal): centroid in the top
///      [PlaneFitOptions.heightBandCeilingFraction] of the range and
///      within [PlaneFitOptions.ceilingMaxBandTiltDeg] of horizontal →
///      ceiling (a ceiling is the room's TOP surface even where it
///      slopes); centroid in the bottom
///      [PlaneFitOptions.heightBandGroundFraction] and within
///      [PlaneFitOptions.groundMaxBandTiltDeg] of horizontal → ground
///      (floors slope less — a steeper low surface is a ramp or pit wall
///      and stays unclassified); centroid in the middle band and within
///      [PlaneFitOptions.wallMaxBandTiltDeg] of vertical → wall (a
///      near-horizontal middle-band surface — a table top — fails every
///      band's position test and stays unclassified). near-vertical +
///      elongated + large enough + a measurable ripple →
///      sheetPile at halved confidence (below [_sheetPileMinConfidence] it
///      degrades back to unclassifiedPlane); everything else →
///      unclassifiedPlane. Road is NEVER assigned by geometry — only via
///      the explicit user tag. Noise objects — confidence below
///      [_minObjectConfidence] AND fewer than [_noiseInlierFactor] ×
///      minRegionPoints inliers — are dropped.
///
/// Feature points ([fitPlanes]' optional [featurePoints]) are sparse,
/// outlier-filtered ARCore tracked points in the scan frame. HIGH-TRUST:
/// they grow at 2× the distance band ([_featureBandFactor]), count double
/// against minRegionPoints ([_featureSupportWeight]) and carry weight 2.0
/// in the refinement ([_featureRefineWeight]); when no detected plane
/// seeds the fit, up to 8 further seeds come from a normal histogram over
/// their local normals ([_seedsFromFeatureNormals]). They steer the fit —
/// they never replace the mesh: a region must still hold
/// minRegionPoints/2 mesh points, and nothing about them is persisted.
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

// ── feature points (ARCore tracked points as fitting input) ──────────────────

/// The distance-band multiple a FEATURE point grows with: tracked points are
/// sparse and outlier-filtered, so they are trusted at twice the mesh's
/// band. Unvalidated until device-tested.
const double _featureBandFactor = 2.0;

/// A feature point's least-squares weight, vs 1.0 for every mesh vertex.
/// Unvalidated until device-tested.
const double _featureRefineWeight = 2.0;

/// A feature point's vote when a region's support is checked against
/// minRegionPoints. Unvalidated until device-tested.
const int _featureSupportWeight = 2;

/// A histogram bin over FEATURE points seeds a plane only with at least
/// this many samples — sparse tracked points cannot clear the mesh
/// thresholds. Unvalidated until device-tested.
const int _featureHistogramMinSamples = 8;

/// Most seeds one feature-normal histogram may add. Unvalidated until
/// device-tested.
const int _maxFeatureHistogramSeeds = 8;

/// A sheet-pile candidate below this confidence degrades to
/// unclassifiedPlane — the corrugation gate alone does not make sheet pile.
/// Unvalidated until device-tested.
const double _sheetPileMinConfidence = 0.2;

// ── thick-wall merge (one physical wall reported as several slabs) ───────────

/// The plane gap up to which two pieces of ONE THICK wall still merge: a
/// real interior wall's surface is ~66 mm thick, and a 6.5 × 7.5 m room scan
/// reported one physical wall as FOUR overlapping wall objects with the same
/// heading (centres within 0.6 m) because the old rule only joined planes
/// whose gap was under the distance band (~6 cm). Beyond the band, pieces
/// merge only when their in-plane outlines overlap (see
/// [thickWallMinOverlapFraction]); perpendicular neighbours fail the angle
/// gate as before. Unvalidated until device-tested.
const double maxThickWallGapMeters = 0.35;

/// The in-plane overlap two thick-wall pieces' outlines need, as a share of
/// the SMALLER outline's bounding rectangle (computed in the plane basis):
/// pieces of one wall nearly coincide; adjacent panels end to end merely
/// touch at an edge (overlap ≈ 0) and stay separate unless they are
/// coplanar within the distance band as before. Unvalidated until
/// device-tested.
const double thickWallMinOverlapFraction = 0.3;

/// The plane gap up to which two pieces of ONE DRIFT-TILTED CEILING still
/// merge — the ceiling counterpart of [maxThickWallGapMeters]. Evidence: a
/// real 3 × 3.1 × 5.4 m room scan, captured with the phone pointed at the
/// ceiling, fitted that one ceiling as several patches with different tilts
/// and heights within ~0.3 m of each other (tracking drift while the phone
/// points up); the coplanar rule kept them separate. Two near-horizontal
/// pieces in the upper half of the height range whose axes differ by up to
/// [PlaneFitOptions.ceilingMaxTiltDeg], whose in-plane outlines overlap by
/// [thickWallMinOverlapFraction] of the smaller bounding rectangle and whose
/// plane gap at the midpoint of their centroids is within this merge into
/// ONE ceiling that reports the member planes' spread as
/// [PrimitiveObject.thicknessMeters]. Unvalidated beyond this recording.
const double maxThickCeilingGapMeters = 0.35;

// ── duplicate-surface merge (one surface reported twice) ─────────────────────

/// The axis angle up to which two regions of the SAME class merge as twins
/// of one surface. Evidence: the real Room_2 iPhone scan fitted ONE wall as
/// TWO planes 8° apart (tracking drift rotated the second fit off the
/// first); the coplanar merge's [_mergeMaxAngleDeg] (5°) passed the pair by,
/// so the wall appeared twice. 12° clears the observed 8° with headroom
/// while staying far below the 25° ceiling drift tolerance — genuinely
/// different surfaces of a room meet at or near 90°, not at 12°. Unvalidated
/// beyond this recording.
const double duplicateMaxAngleDeg = 12.0;

/// The plane gap (at the midpoint of the twins' centroids) up to which two
/// same-class regions still merge as one surface. Twins pass through the
/// SAME measured points — their planes rotate about the shared patch (8°
/// observed) — so at the patch the gap stays a fraction of the drift bend;
/// 0.30 m keeps that case and still refuses a second, deeper parallel
/// surface (a splayed reveal) its own object. Walls only: for HORIZONTAL
/// surfaces a 0.3 m offset is a real second level (a platform), not a twin —
/// those are arbitrated by the surface-level rule instead. Unvalidated
/// beyond this recording.
const double duplicateMaxGapMeters = 0.30;

// ── surface-level consistency (one floor, one ceiling) ───────────────────────

/// The height step within which two surfaces of the same class may still be
/// ONE physical level. One room has one floor and one ceiling; a level
/// change a person walks — a step, a low platform — stays well under 0.5 m,
/// while the real Room_2 scan's phantom grounds lay 0.55 m BELOW and 0.97 m
/// ABOVE the real floor (drift re-fitted the floor twice) and the review's
/// case measured ~1.5 m between lowest and highest. Beyond this step the
/// poorer-measured duplicates are demoted to `unclassifiedPlane` (counted in
/// [PlaneFitResult.inconsistentSurfaces]); the best-measured surface keeps
/// its class. Unvalidated beyond this recording.
const double surfaceLevelStepMeters = 0.5;

/// A same-class surface that lies WITHIN the footprint of the best-measured
/// floor (or ceiling), under one [surfaceLevelStepMeters] from its plane and
/// holding at most this share of its inliers, is not a second level: the
/// real Corridor_2c scan (v0.15.10) kept a 200-point patch tilted 1.9° INSIDE
/// the 11,863-point floor, 0.15 m above it, as a second "ground". A level a
/// person walks on has its own footprint beside or at the edge of the floor
/// (a step, a platform: the surface rule test keeps those); a low object on
/// the floor (a rug, a flat-topped piece of furniture) is not a floor either
/// and reads more honestly as an unclassified plane. A choice of threshold:
/// the measured patch was 1.7% of its floor.
const double surfacePatchMaxInlierShare = 0.05;

/// How much of a small patch's measured points must lie inside the larger
/// surface's rectangle for the patch to count as "within its footprint"
/// (one rectangle cell of tolerance at the edges). A choice of threshold.
const double surfacePatchInsideFraction = 0.9;

/// Largest angle between the patch's normal and the floor's (or ceiling's)
/// for the footprint rule (the measured patch was tilted 1.9°). A choice.
const double surfacePatchMaxAngleDeg = 25.0;

// ── rectilinear wall outline (L / T shaped walls) ────────────────────────────

/// Grid cell (metres) the wall-outline tracer bins the wall's in-plane
/// points into. Coarse enough that a dense 3–5 cm scan fills every surface
/// cell, fine enough to resolve door-width (≥ 0.9 m) notches. Unvalidated
/// until device-tested.
const double wallOutlineCellMeters = 0.12;

/// Occupied grid cells below this count are too small to show a supported
/// L/T step — the convex hull stays. Unvalidated until device-tested.
const int wallOutlineMinCells = 24;

/// The largest connected component must hold at least this share of the
/// occupied cells, else the footprint is fragmented (a patchwork, not one
/// wall with a notch) and the hull stays — a wrong outline is worse than a
/// hull. Unvalidated until device-tested.
const double wallOutlineMajorityFraction = 0.9;

/// The traced outline must cut at least this share of the convex hull's
/// area away, else the footprint is convex enough that the hull is already
/// the tight outline (a rectangle traces to the hull anyway) — replace the
/// hull only when there IS a genuine notch. Unvalidated until device-tested.
const double wallOutlineMinNotchFraction = 0.08;

/// Share of the wall's points allowed outside the final rectilinear outline
/// (beyond one cell's grace) before the trace counts as failed and the hull
/// stays. Unvalidated until device-tested.
const double wallOutlineMaxOutsideFraction = 0.02;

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

// ── pre-fit exclusions (statistical outliers, pipes) ──────────────────────────

/// Statistical outlier removal below this many mesh points is skipped —
/// the fence needs a population to set itself against, and small live
/// snapshots carry nothing worth removing. Unvalidated until
/// device-tested.
const int _outlierRemovalMinPoints = 500;

/// Initial backing length of a [_NormalSamples] array (doubles, not
/// samples — three per sample). Capacity doubling grows past this
/// immediately; it only skips the first couple of reallocations.
const int _normalSamplesInitialCapacity = 256;

/// Cell edge of the pre-fit exclusion grid, in voxels. Three keeps the
/// 27-cell neighbourhood wide enough to hold the neighbour budget on a
/// 400 pts/m² surface (the sparsest measured scene). Unvalidated until
/// device-tested.
const double _exclusionCellVoxels = 3.0;

/// Floor under the exclusion grid's cell edge, metres — a live Object
/// preset's 5 mm voxel would otherwise crowd every cell. Unvalidated
/// until device-tested.
const double _exclusionMinCellMeters = 0.03;

/// The neighbour-grid cell edge shared by the exclusion stages (the
/// statistical fence and the pipe detector grid the same points at the
/// same size, so the build is hoisted and the grid instance shared).
double _exclusionCellSize(PlaneFitOptions o) => math.max(
      o.voxelSizeMeters * _exclusionCellVoxels,
      _exclusionMinCellMeters,
    );

/// Neighbour distance reported for a point whose 27-cell neighbourhood
/// holds no other point — far above any surface spacing. A sentinel is a
/// removal verdict only while isolation stays rare (see
/// [_outlierIsolatedMaskMaxFraction]); the sentinel stays out of the
/// fence's mean, σ and median in every case. Unvalidated until
/// device-tested.
const double _outlierIsolatedDistance = 1.0e6;

/// Sentinel-isolated points are masked only while isolation stays below
/// this share of the cloud. The isolation verdict is grid-relative: the
/// block reaches 2 cells (6·voxel), so a real surface spaced just past
/// that reach reads isolated wholesale (measured: the live fitter's
/// 144-point room floors at 0.18 m spacing against the 0.09 m fence
/// cell) — masking them is what the pre-fix fence's sentinel inflation
/// accidentally prevented, and it starved the live fit of its surfaces.
/// Rare isolation against a well-measured background is genuine junk
/// (the synthetic scenes' scatter sits near 0.2%). Above the share the
/// fence judges only the points it can measure and keeps the rest —
/// fail-safe: kept points seed and claim nothing and land in the
/// unclaimed account either way. Unvalidated until device-tested.
const double _outlierIsolatedMaskMaxFraction = 0.2;

/// The outlier fence's spread term never drops below this fraction of the
/// MEDIAN neighbour distance (see the fence comment in
/// [_statisticalOutlierMask]): a noiseless uniform grid must survive the
/// fence while isolated points — whole multiples of the median away —
/// are still removed. Measured on a plain 61×61 grid: mean 0.0717,
/// σ 0.0038, median 0.0707 — the plain mean+2σ fence trimmed the 240
/// perimeter points, the floored fence (mean + 0.0707) trims none; the
/// isolated scatter of the synthetic scenes sits 3–10× above it and is
/// still removed. Unvalidated until device-tested.
const double _outlierFenceMedianFloorFraction = 1.0;

/// A vertex whose two best seed distances agree closer than this fraction
/// of the distance band is an exact boundary tie (see [_polishTieBoundary]):
/// float32 vertex coordinates leave ~1e-7 m of fit noise between two planes
/// through one point, so the window must sit well above that yet far below
/// any physical offset. At the default band (0.06 m) this is 0.6 mm.
/// Unvalidated until device-tested.
const double _assignTieBandFraction = 0.01;

/// The axis-agreement advantage a competing seed needs before the boundary
/// polish hands a tied vertex over (see [_polishTieBoundary]): below this,
/// the dots differ by float dust only — two coplanar seeds (a mat resting
/// on the floor it belongs to, twin seeds of one noisy plane) agree to
/// ~1e-16 and the incumbent must stand. A shared seam between surfaces
/// that genuinely meet at an angle clears it easily: on the folded-10°
/// wall pair the seam vertex's agreement is 0.996 with the flat half and
/// 1.000 with its own half — a 0.004 advantage, twice this margin.
/// Unvalidated until device-tested.
const double _assignTieAxisMargin = 0.002;

/// A pipe-like cylinder must hold at least this many shell inliers to be
/// accepted (the smallest measured scene pipe holds thousands). Unvalidated
/// until device-tested.
const int _pipeMinInliers = 150;

/// Occupied cells the curved-cell marking evaluates at most — beyond the
/// budget the occupied cells stride, each selected cell is read exactly
/// once with its full 27-cell block. The budget is a CELL count, not a
/// point count: marking, connectivity and trials are all per cell, so the
/// mark's completeness is bounded by the scene's area (≈ 486 m² of surface
/// at the 0.09 m default cell), not by the cloud's point count. The
/// measured scenes top out at 43 205 occupied cells (deep-wide,
/// 349 659 usable points) and mark completely, at the same block-walk cost
/// the previous 40 000-point stride paid — which re-read dense cells'
/// identical blocks many times over and still left a third of deep-wide's
/// cells unevaluated. A scene with more occupied cells than the budget
/// strides and can miss thin structures silently — fail-safe (no false
/// exclusion), and the ceiling is deliberate. Unvalidated until
/// device-tested.
const int _pipeMarkBudget = 60000;

/// A block must hold at least this many points for its cell to be markable
/// — below it the eigenvalues are noise. Unvalidated until device-tested.
const int _pipeMarkMinBlockPoints = 10;

/// The marking ratio: λ2 of the block's position covariance over λ3.
/// Measured on deep-wide (cell 0.09 m, 27-cell blocks): pipe blocks
/// p50 3.15, p90 5.59; floor p50 517, wall p50 638, ground p50 610.
/// 6 keeps 91% of the pipe's blocks and marks floor/wall blocks only at
/// corners and scene edges. The corner cells are filtered by
/// [_pipeCornerSplitDotMin]/[_pipeCornerClusterAngleMinDeg]. Unvalidated
/// until device-tested.
const double _pipeCurvedRatio = 6.0;

/// Corner filter: a marked cell whose channel normals split into two TIGHT
/// clusters (every normal within this |dot| of its cluster's mean) at
/// least [_pipeCornerClusterAngleMinDeg] apart is two planes meeting — a
/// wall/floor corner marks "curved" (both slabs inflate λ3) but must not
/// anchor trials. A pipe's normals sweep continuously and fail the tight
/// test. Value is cos(30°). Unvalidated until device-tested.
const double _pipeCornerSplitDotMin = 0.8660254037844387;

/// Minimum angle between the two cluster means for a corner verdict. See
/// [_pipeCornerSplitDotMin]. Unvalidated until device-tested.
const double _pipeCornerClusterAngleMinDeg = 45;

/// A cell needs at least this many channel normals for the corner filter
/// to judge it; with fewer the mark stands. Unvalidated until
/// device-tested.
const int _pipeCornerMinNormals = 6;

/// Marked-cell components examined as cylinder candidates, largest first.
/// Bounds the cost; real trench sections carry a handful of pipe runs and
/// dozens of blend strips that fail the gates quickly. Unvalidated until
/// device-tested.
const int _pipeMaxComponents = 8;

/// Seed cells tried per component (evenly strided through the cell list):
/// each seed fits the cylinder locally on its 27-cell block, then grows
/// along the annulus through the whole component. More seeds raise the
/// chance one lands on each pipe run in a mixed component; cost grows
/// linearly. Unvalidated until device-tested.
const int _pipeSeedsPerComponent = 10;

/// Growth passes: re-collect the annulus shell around the fitted
/// geometry over the whole component and refit, so one acceptance covers
/// the whole pipe run instead of the seed's fragment. Unvalidated until
/// device-tested.
const int _pipeGrowPasses = 3;

/// Half-width of the radial mode-search window: the fitted radius is the
/// centre of the densest 2 × this-wide slice of radial distances (see the
/// fit comment). Unvalidated until device-tested.
const double _pipeModeWindowMeters = 0.025;

/// When a seed centre is given, the iterated centre is clamped to this
/// distance from it: the seed sits on the pipe surface and the true
/// centre is within the pipe radius, so anything beyond this is a drift
/// onto a competing surface. Unvalidated until device-tested.
const double _pipeCentreClampMeters = 0.12;

/// Centre-refinement passes for the cylinder fit. Unvalidated until
/// device-tested.
const int _pipeCentrePasses = 4;

/// Centre shift (metres) below which the refinement stops early.
/// Unvalidated until device-tested.
const double _pipeCentreShiftEpsilon = 1e-4;

/// Radially-agreeing points a fit needs before its radius mode reads the
/// AGREEING subset alone (beside the existing 0.25 share gate): a thin
/// pipe's seed block carries too few agreeing points for the old
/// [_pipeMinInliers] floor, so its mode ran over the whole block and the
/// radially denser floor strip won — measured on two-pipes pipe10 (true
/// R 0.040): seed blocks of 34-162 members with 34-65 agreeing points
/// read R 0.050-0.058, and the grown fits drifted to the floor rings
/// (R 0.110-0.139) that the radius window refuses. 24 sits under the
/// smallest measured agreeing population (34) with room for block noise,
/// and over the noise floor of a 10-point markable block. A flat strip's
/// big shells never reach the 0.25 share on their few contact-agreeing
/// points (measured: 60 of 2020 members), so they keep the whole-member
/// mode. Unvalidated until device-tested.
const int _pipeAgreeCoreMinPoints = 24;

/// An accepted cylinder's inliers must OCCUPY the axis's angular circle —
/// the fraction of [_pipeAngularCoverageBins] equal bins around the axis
/// holding at least one inlier reaches this. Measured on deep-wide: a
/// full-ring pipe covers 1.00 while every wall/floor corner-blend
/// "cylinder" (a genuine concave arc with radial normals — indistinguish-
/// able from a pipe by radius or agreement) covers ≤ 0.46. The 0.55
/// sacrifices arcs wrapping less than ~200° (half-visible pipes); device
/// testing must revisit. Unvalidated until device-tested.
const double _pipeMinAngularCoverage = 0.55;

/// Angular bins around the cylinder axis for the coverage gate above.
/// Unvalidated until device-tested.
const int _pipeAngularCoverageBins = 24;

/// The inliers' NORMAL directions projected ⊥ the axis must occupy at
/// least this fraction of the same bins: a pipe's normals sweep with its
/// surface, while a flat seam strip's points spread around the axis
/// (point coverage 0.63-1.00 measured on pipe-free) while its normals sit
/// in one or two constant directions. Measured, deep-wide/pipe-free
/// (24 bins): flat strips 0.04-0.13, the full squashed pipe 0.50 (its
/// normals span only the visible half circle), pipe fragments 0.3-0.5.
/// 0.30 rejects strips with 2× margin and keeps the pipe. Unvalidated
/// until device-tested.
const double _pipeMinNormalCoverage = 0.30;

/// A cluster's inliers within the fitted cylinder's shell must reach this
/// fraction of the cluster, else the cylinder is refused (a straight
/// wall-corner line fails here or on the radius gate). Unvalidated until
/// device-tested.
const double _pipeMinClusterInlierFraction = 0.60;

/// An inlier's normal must agree with the cylinder's radial direction to
/// within this |dot|. Measured on the deep-wide synthetic pipe: its
/// radial normals carry ~35° noise (median |dot| 0.81), so 0.80 would
/// drop half the pipe. Unvalidated until device-tested.
const double _pipeNormalDotMin = 0.75;

/// Minimum SIGNED dot of a point's channel normal with the accepted
/// cylinder's radial direction (outward-facing) for the point to enter
/// the pipe MASK. The fit's internal gates stay orientation-blind (an
/// absolute-value shell is what lets a seed block on a pipe-plus-floor
/// mixture reach a valid fit at all — a signed shell amputates the arc
/// a block-centred candidate misjudges and the pipe dies in its seed;
/// measured on two-pipes, nrm: capture filtering inside the fit cost
/// pipe 7109 → 409 accepted points). The filter acts where the verdict
/// is consumed: the fit is judged on whether a cylinder explains its
/// shell, the mask on whether each point IS pipe surface. The
/// absolute-value agreement gate cannot separate a pipe's underside from
/// the floor strip it rests on — both face along the radial line with
/// opposite signs — and the floor beside a pipe (radial horizontal,
/// normal vertical) passes every annulus tolerance inside the shell.
/// Measured on the accepted masks (frozen-radius fits, fb97a9d marking,
/// channel normals): every accepted truth pipe point sits at signed dot
/// ≥ 0.68 (two-pipes pipe10 p05 0.71, pipe11 0.68, deep-wide pipe10
/// 0.72), every accepted floor/wall point at ≤ 0.07 (p95 0.05-0.07) —
/// 1953 floor and 156 wall points of the two-pipes mask, 1259 floor and
/// 55 wall points of the deep-wide mask, were strip points the annulus
/// tolerance swept in. 0.35 halves the gap to each side. Points without
/// a usable normal are never captured by this filter — a surface's own
/// geometry must carry its verdict there. Unvalidated until
/// device-tested.
const double _pipeCaptureNormalDotMin = 0.35;

/// Share of inliers whose normal agrees with the radial direction — the
/// second cylinder gate (a bent sheet's normals stay parallel to each
/// other, a cylinder's sweep radially). Measured: deep-wide pipe
/// 0.59-0.62, wall/floor corner tangent trial 0.21-0.25. Unvalidated
/// until device-tested.
const double _pipeNormalAgreeFraction = 0.50;

/// Floor under the cylinder shell's inlier tolerance, metres (the
/// distance band on coarse scenes, more than this on fine ones).
/// Unvalidated until device-tested.
const double _pipeMinFitToleranceMeters = 0.04;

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
///
/// [featurePoints] are sparse, outlier-filtered ARCore tracked points (xyz,
/// in the same scan frame) — HIGH-TRUST points: they grow with twice the
/// distance band, count double against minRegionPoints and carry weight 2.0
/// in the least-squares refinement; when no detected plane seeds the fit,
/// up to 8 further seeds come from a normal histogram over the feature
/// points' local normals. They never create an object on their own: a
/// region must still hold at least minRegionPoints/2 MESH points. Nothing
/// is persisted — the caller passes them.
PlaneFitResult fitPlanes(
  MeshData mesh,
  List<ScanPlaneInfo> detectedPlanes, {
  PlaneFitOptions? options,
  bool provisional = false,
  FitSource sourcePass = FitSource.finalPass,
  FittedMesh fittedMesh = FittedMesh.processed,
  String scanId = '',
  Set<String> roadTagIds = const {},
  Float32List? featurePoints,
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

  // The mesh's vertical bounds BEFORE feature points join (they are
  // measurements, not geometry — the ground/ceiling mid-height reads the
  // mesh alone). "Near-horizontal and below the scan's mid-height →
  // ground": mid-height is the midpoint of the mesh's vertical bounds (the
  // brief's wording). A median of vertex heights degenerates to the floor
  // level whenever one low surface dominates the vertex count. The lower
  // and upper QUARTERS of the same range bound the drift-wall band: a
  // plane classed there is neither a floor nor a ceiling candidate.
  //
  // The bounds read FINITE heights only. One ±Inf y (a stray vertex of a
  // bad frame) would otherwise make the range and with it the mid-height
  // infinite: a ceiling then fails "at or above mid-height" and passes
  // "below it", so it classed as ground (and with −∞ the floor as
  // ceiling). Fewer than 3 finite points leave nothing to class by height:
  // no objects, as in the degenerate paths above.
  final (minY, maxY, finiteCount) = _finiteHeightBounds(mesh.positions);
  if (finiteCount < 3) {
    return PlaneFitResult(
      objects: const [],
      pointCount: pointCount,
      unclaimedPointCount: pointCount,
      voxelSizeMeters: o.voxelSizeMeters,
    );
  }
  // The mid-height reference the exact ground/ceiling tilt rules split
  // rooms at: the midpoint of the TRIMMED vertical bounds (the raw bounds
  // sit at single extreme vertices). One localized tall structure — the
  // real corridor scan's stair volume, ≈5% of vertices up to 4.34 m —
  // pushed the raw midpoint to 1.47 m, ABOVE that corridor's 1.14–1.25 m
  // ceiling: both large ceiling surfaces classed ground below it and the
  // one-level rule demoted them as phantom floors. Trimming
  // [PlaneFitOptions.midHeightTrimFraction] per end reads the reference
  // from the mesh's body instead. The height BANDS below and the
  // drift-wall quarters keep the RAW bounds: a thin tail must not shrink
  // the bands a drift-bent ceiling fragment relies on.
  final (trimLo, trimHi) = _trimmedHeightBounds(
    mesh.positions,
    PlaneFitOptions.midHeightTrimFraction,
  );
  final midHeight = trimLo == null || trimHi == null
      ? (minY + maxY) / 2
      : (trimLo + trimHi) / 2;
  final heightRange = maxY - minY;
  final lowerQuarter = minY + heightRange / 4;
  final upperQuarter = maxY - heightRange / 4;
  // The height-band classing boundaries, applied only after every exact
  // tilt rule has failed: the BOTTOM band is the lowest
  // [PlaneFitOptions.heightBandGroundFraction] of the range, the TOP band
  // the highest [PlaneFitOptions.heightBandCeilingFraction], and the
  // MIDDLE band is what remains. Drift bent the real recording's ceiling
  // fragments 26–36° from horizontal — past every tilt tolerance — so
  // position must be allowed to finish the classification tilt alone
  // cannot: a ceiling is the room's TOP surface even where it slopes, a
  // floor its BOTTOM surface.
  final groundBandTopY =
      minY + PlaneFitOptions.heightBandGroundFraction * heightRange;
  final ceilingBandBottomY =
      maxY - PlaneFitOptions.heightBandCeilingFraction * heightRange;

  // Feature points join the working point set as HIGH-TRUST members: they
  // are appended after the mesh vertices and tagged in [featureMask]. Every
  // per-vertex array below runs over mesh + feature points; the mesh-only
  // count stays [pointCount] for the reported point accounting.
  final features = _validFeaturePoints(featurePoints);
  final featureMask =
      features.isEmpty ? null : Uint8List(pointCount + features.length ~/ 3);
  if (featureMask != null) {
    for (var f = 0; f < features.length ~/ 3; f++) {
      featureMask[pointCount + f] = 1;
    }
  }
  final positions = _withFeaturePoints(mesh.positions, pointCount, features);
  final featureBand = band * _featureBandFactor;

  // Vertex normals: the mesh channel when present, else derived from the
  // adjacent triangles — or, on positions-only snapshots (no triangles at
  // all, the live fitter's meshes), estimated from each point's
  // neighbourhood (bounded subset; see [_estimatePointNormals]). Vertices
  // without a usable normal skip the gate. Feature points carry no normals:
  // they always skip the normal gate (a tracked point's trust is its
  // position, not an orientation).
  final totalPoints = pointCount + features.length ~/ 3;
  final pointOnly = mesh.triangleCount == 0;
  var normals = mesh.normals;
  if (normals.length < pointCount * 3) {
    normals = pointOnly
        ? _estimatePointNormals(mesh.positions, pointCount, band)
        : _triangleVertexNormals(mesh);
  }
  // Feature points append ZERO normals: every per-vertex array below runs
  // over mesh + feature points, and a zero length always skips the normal
  // gate (a tracked point's trust is its position, not an orientation).
  if (normals.length < totalPoints * 3) {
    final extended = Float32List(totalPoints * 3);
    extended.setRange(0, normals.length, normals);
    normals = extended;
  }
  final normalLen = Float64List(totalPoints);
  for (var v = 0; v < pointCount; v++) {
    final x = normals[v * 3], y = normals[v * 3 + 1], z = normals[v * 3 + 2];
    normalLen[v] = math.sqrt(x * x + y * y + z * z);
  }

  // Pre-fit exclusions (mesh points only; feature points are already
  // outlier-filtered upstream and always take part):
  //
  // 1. Statistical outlier removal — scattered noise points whose
  //    neighbour distances sit far above the cloud's typical spacing
  //    cannot seed, join or be counted against any plane; the honest
  //    count is reported, never folded into "unclaimed".
  // 2. Pipe detection — points on a pipe-like cylinder are excluded so a
  //    curved run can neither seed nor join a plane (a trench pipe
  //    otherwise comes back as phantom walls); no cylinder object is
  //    fitted yet, the points are simply kept out and counted.
  final exclude = Uint8List(totalPoints);
  var removedOutliers = 0;
  var pipePoints = 0;
  // One neighbour grid shared by the exclusion stages: the statistical
  // fence and the pipe detector grid the same points at the same cell
  // size, and the duplicate build measured a large share of the
  // exclusion stages. The grid is read-only, so sharing the instance
  // changes no enumeration a consumer can observe.
  _PointGrid? exclusionGrid;
  if (o.statisticalOutlierRemoval) {
    // Vertices the mesh's own triangles reference: the mesh vouches for
    // them (see [_statisticalOutlierMask]'s meshConnected doc). Built
    // once, only when triangles exist — the positions-only path has none
    // and passes null.
    Uint8List? meshConnected;
    if (mesh.triangleCount > 0) {
      meshConnected = Uint8List(pointCount);
      for (final t in mesh.indices) {
        if (t < pointCount) meshConnected[t] = 1;
      }
    }
    exclusionGrid ??= _PointGrid(
      mesh.positions,
      pointCount,
      _exclusionCellSize(o),
    );
    final mask = _statisticalOutlierMask(
      mesh.positions,
      pointCount,
      o,
      meshConnected: meshConnected,
      grid: exclusionGrid,
    );
    if (mask != null) {
      for (var v = 0; v < pointCount; v++) {
        if (mask[v] != 0) {
          exclude[v] = 1;
          removedOutliers++;
        }
      }
    }
  }
  if (o.detectPipes && pointCount - removedOutliers >= 2 * _pipeMinInliers) {
    exclusionGrid ??= _PointGrid(
      mesh.positions,
      pointCount,
      _exclusionCellSize(o),
    );
    final mask = _detectPipeMask(
      positions: mesh.positions,
      normals: normals,
      normalLen: normalLen,
      count: pointCount,
      exclude: exclude,
      band: band,
      o: o,
      grid: exclusionGrid,
    );
    if (mask != null) {
      for (var v = 0; v < pointCount; v++) {
        if (mask[v] != 0 && exclude[v] == 0) {
          exclude[v] = 1;
          pipePoints++;
        }
      }
    }
  }
  final hasExcluded = removedOutliers > 0 || pipePoints > 0;

  var seeds = _seedsFromDetected(detectedPlanes);
  final hasDetectedSeeds = seeds.isNotEmpty;
  if (!hasDetectedSeeds) {
    seeds = _seedsFromHistogram(mesh, o, exclude: hasExcluded ? exclude : null);
  }
  if (seeds.isEmpty && pointOnly) {
    // Positions-only fallback: seed the dominant planes of the estimated
    // point normals (the triangle histogram above found nothing because
    // there are no triangles). Reads the merged buffer: feature points
    // carry no estimated normal, so the length gate below skips them.
    seeds = _seedsFromPointSamples(
      positions,
      normals,
      normalLen,
      band,
      o,
      exclude: hasExcluded ? exclude : null,
    );
  }
  if (!hasDetectedSeeds && features.isNotEmpty) {
    // No detected-plane seed: add up to 8 seeds from a normal histogram
    // over the feature points' local normals, deduped against the seeds so
    // far — the surfaces a sparse mesh cannot support on its own are
    // exactly the ones the tracked points see.
    seeds.addAll(
      _seedsFromFeatureNormals(features, featureBand, band, o, existing: seeds),
    );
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
  // objects keep priority. Feature points claim like any point; the
  // reported point accounting stays MESH-only (see the object pass below).
  // Pre-fit exclusions (removed outliers, pipes) block from the start.
  final claimed = Uint8List(totalPoints);
  if (hasExcluded) {
    for (var v = 0; v < pointCount; v++) {
      claimed[v] = exclude[v];
    }
  }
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
  var owner = _assignOwner(
    seeds,
    positions,
    normals,
    normalLen,
    band,
    o,
    // Pre-fit exclusions (removed outliers, detected pipes) block from
    // the start — the same rule the weak-seed and residual rounds apply
    // via [claimed]. Without this the round-0 regions swept excluded
    // points back in (measured on a plain two-grid scene: 354
    // fence-removed boundary points reappeared in object inlier counts
    // and broke the documented point accounting), and on synthetic
    // trench scenes pipe points joined planes the detector had just
    // excluded them from.
    blocked: hasExcluded ? claimed : null,
    featureMask: featureMask,
    featureBand: featureBand,
  );
  owner = _growRefineLoop(
    seeds,
    owner,
    positions,
    normals,
    normalLen,
    band,
    o,
    blocked: hasExcluded ? claimed : null,
    featureMask: featureMask,
    featureBand: featureBand,
  );

  // Collect final regions; drop the ones below the minimum size — a weak
  // seed gets wider bands (2×, then 3×) before it is given up on. A region
  // with feature points clears minRegionPoints at half the vertex count
  // (features count double) but must still hold minRegionPoints/2 MESH
  // points — tracked points steer, mesh geometry proves.
  final regionVerts = List<List<int>>.generate(seeds.length, (_) => <int>[]);
  for (var v = 0; v < totalPoints; v++) {
    final s = owner[v];
    if (s >= 0) regionVerts[s].add(v);
  }
  for (var s = 0; s < seeds.length; s++) {
    var verts = regionVerts[s];
    if (!_regionSupportOk(verts, featureMask, pointCount, o)) {
      final regrown = _growWeakSeed(
        seed: seeds[s],
        positions: positions,
        normals: normals,
        normalLen: normalLen,
        band: band,
        o: o,
        claimed: claimed,
        featureMask: featureMask,
        featureBand: featureBand,
        meshPointCount: pointCount,
      );
      if (regrown == null ||
          !_regionSupportOk(regrown, featureMask, pointCount, o)) {
        continue;
      }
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
      options: o,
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
      exclude: hasExcluded ? exclude : null,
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
      sampleOffsets: pointOnly ? _planifySampleOffsets(samples, o) : null,
    ).where((seed) => !_seedDuplicatesRegion(seed, regions, band)).toList();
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
      featureMask: featureMask,
      featureBand: featureBand,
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
      featureMask: featureMask,
      featureBand: featureBand,
    );
    var added = 0;
    for (var k = 0; k < found.length; k++) {
      final verts = <int>[
        for (var v = 0; v < totalPoints; v++)
          if (residualOwner[v] == k) v,
      ];
      if (!_regionSupportOk(verts, featureMask, pointCount, o)) continue;
      final r = _buildRegion(
        seedIndex: baseIndex + k,
        detectedIndex: -1,
        verts: verts,
        positions: positions,
        normal: found[k].normal,
        d: found[k].d,
        band: band,
        options: o,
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
  // one floor — union outline, summed inliers, combined RMS. Pieces of ONE
  // THICK wall (same heading, overlapping outlines, gap up to
  // [maxThickWallGapMeters]) merge too, and the merged object reports the
  // member planes' spread as its thickness — as do pieces of ONE
  // drift-tilted ceiling (near-horizontal in the upper half, axes within
  // the ceiling tolerance of each other, gap up to
  // [maxThickCeilingGapMeters]; drift-BENT pieces that merely fold along a
  // shared edge merge the same way — see [_mergeRule]).
  _mergeCoplanarRegions(regions, positions, band, o, midHeight, minY, maxY);
  // Merge same-class DUPLICATES the coplanar rule passed by: one wall
  // fitted twice as two planes ~8° apart (drift rotated the second fit off
  // the first on the real Room_2 scan) is ONE wall afterwards.
  _mergeDuplicateWalls(regions, positions, band, o, lowerQuarter, upperQuarter);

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

  // One draft per surviving region: everything the object needs, computed
  // once, so the surface-level consistency pass below can still CHANGE the
  // class before the objects are built (they are immutable).
  final drafts = <_ObjectDraft>[];
  for (final r in regions) {
    // inlierRatio denominator: every point inside the outline's bounding
    // slab (distance band × outline bounding rectangle), claimed or not.
    var slab = 0;
    for (var v = 0; v < totalPoints; v++) {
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
    // The reported inlier count stays MESH-only (feature points are
    // measurements, not geometry — the point accounting subtracts from the
    // mesh's vertex count).
    final meshInliers = _meshPointCount(r.verts, pointCount);
    final ratio =
        slab > 0 ? (meshInliers / slab).clamp(0.0, 1.0).toDouble() : 0.0;
    final extent = (peakDensity > 0 && r.rectArea > _minOutlineRectAreaM2)
        ? (r.verts.length / (r.rectArea * peakDensity))
            .clamp(0.0, 1.0)
            .toDouble()
        : 0.0;

    // Classing — geometry only, road only by explicit user tag (see
    // [_classifyRegion] for the full rule and its reasoning).
    final isRoad =
        r.detectedIndex >= 0 && roadTagIds.contains('${r.detectedIndex}');
    var (:cls, :ripple) = _classifyRegion(
      r,
      positions: positions,
      o: o,
      midHeight: midHeight,
      lowerQuarter: lowerQuarter,
      upperQuarter: upperQuarter,
      groundBandTopY: groundBandTopY,
      ceilingBandBottomY: ceilingBandBottomY,
      isRoad: isRoad,
    );

    var confidence = math.sqrt(ratio * extent).clamp(0.0, 1.0).toDouble();
    if (cls == VectorClass.sheetPile) {
      confidence *= 0.5;
      if (confidence < _sheetPileMinConfidence) {
        // A candidate this weak is not a sheet pile. It still passed the
        // near-vertical test on the way here, so it stays a wall (the
        // halving no longer applies) rather than losing its class.
        final thetaDeg = _deg(math.asin(r.normal.y.abs().clamp(0.0, 1.0)));
        cls = thetaDeg <= o.wallMaxTiltDeg
            ? VectorClass.wall
            : VectorClass.unclassifiedPlane;
        confidence = (confidence / 0.5).clamp(0.0, 1.0).toDouble();
      }
    }
    // Noise suppression: a weakly supported AND small region is dropped —
    // a real wall or floor dwarfs minRegionPoints, a spurious "sheet pile"
    // (63 points, confidence 0.01) does not survive both gates. Mesh-only:
    // tracked points do not rescue a noise object.
    if (confidence < _minObjectConfidence &&
        meshInliers < _noiseInlierFactor * o.minRegionPoints) {
      continue;
    }

    drafts.add(
      _ObjectDraft(
        region: r,
        cls: cls,
        confidence: confidence,
        meshInliers: meshInliers,
        inlierRatio: ratio,
        extentCovered: extent,
        ripple: ripple,
      ),
    );
  }

  // Surface-level consistency: one room has ONE floor and ONE ceiling. When
  // several same-class horizontal surfaces sit more than one step height
  // apart (drift phantom duplicates of the floor), the best-measured one
  // keeps its class and the others are demoted to `unclassifiedPlane` —
  // counted, never deleted (see [_demoteInconsistentSurfaces]). A
  // FINAL-PASS repair only: a live fit is provisional and its warm-start
  // architecture counts on a newly seen parallel plane surviving as its
  // own object (a second floor seeds the next fit — demoting it would
  // lose the surface the snapshot saw).
  final inconsistentSurfaces = sourcePass == FitSource.finalPass
      ? _demoteInconsistentSurfaces(drafts, positions, o.voxelSizeMeters)
      : 0;

  final objects = <PrimitiveObject>[
    for (final d in drafts)
      PrimitiveObject(
        id: '$scanId-p${d.region.seedIndex}',
        cls: d.cls,
        kind: PrimitiveKind.plane,
        normal: Vector3.copy(d.region.normal),
        d: d.region.d,
        frame: PrimitiveFrame(
          centroid: Vector3.copy(d.region.centroid),
          basis: [
            Vector3.copy(d.region.t1),
            Vector3.copy(d.region.t2),
            Vector3.copy(d.region.normal),
          ],
        ),
        outline: List.of(d.region.outline),
        inlierCount: d.meshInliers,
        inlierRatio: d.inlierRatio,
        extentCovered: d.extentCovered,
        rmsMm: d.region.rms * 1000.0,
        confidence: d.confidence,
        provisional: provisional,
        sourcePass: sourcePass,
        fittedMesh: fittedMesh,
        bboxExtent:
            Vector3(d.region.uExtent, d.region.vExtent, d.region.nExtent),
        ripplePeriod: d.ripple?.period,
        rippleAmplitude: d.ripple?.amplitude,
        thicknessMeters: d.region.thickMerge &&
                d.region.thicknessMeters > _minOutlineRectAreaM2
            ? d.region.thicknessMeters
            : null,
      ),
  ];

  // Stable ordering: descending inlier count, then id.
  objects.sort((a, b) {
    final c = b.inlierCount.compareTo(a.inlierCount);
    return c != 0 ? c : a.id.compareTo(b.id);
  });

  var claimedByObjects = 0;
  for (final ob in objects) {
    claimedByObjects += ob.inlierCount;
  }
  var unclaimed = pointCount - claimedByObjects - removedOutliers - pipePoints;
  if (unclaimed < 0) unclaimed = 0;
  return PlaneFitResult(
    objects: objects,
    pointCount: pointCount,
    unclaimedPointCount: unclaimed,
    voxelSizeMeters: o.voxelSizeMeters,
    inconsistentSurfaces: inconsistentSurfaces,
    removedOutlierCount: removedOutliers,
    pipePointCount: pipePoints,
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

// ── pre-fit exclusions ───────────────────────────────────────────────────────

/// Uniform spatial-hash grid over the first [count] points of [positions]
/// (the shared neighbour search behind outlier removal and pipe
/// detection). Cell keys pack 21 bits per axis, offset by 2²⁰ so
/// negative coordinates pack too — grids up to ~2M cells per axis are
/// exact (the same budget the decimation cluster key proved out, R26).
///
/// Storage is flat typed arrays: cells are slots numbered in first-visit
/// order, each slot's points contiguous in ascending index order, and
/// neighbour probes resolve through a dense slot table over the occupied
/// box (a grid whose box cannot fit the cap stays on the key map). The
/// previous per-lookup `Map<int, List<int>>` boxed a fresh heap key for
/// every one of the 27 neighbour probes per point — profiled at 45–70%
/// of the whole fit on the three larger synthetic scenes, in both input
/// modes; 36–37% on very-low-density, 21–39% on the real corridor
/// scan's final fit. Enumerations are unchanged: slots iterate in the
/// map's old insertion order and points in the old append order.
class _PointGrid {
  _PointGrid(this.positions, int count, double cellSize)
      : _inv = 1.0 / cellSize {
    // Slots are assigned in first-visit order — exactly the packed-key
    // map's insertion order the consumers iterate — and each cell's
    // points are laid out in ascending index order by the counting pass,
    // exactly the per-cell append order the consumers walk. Every
    // enumeration a consumer can observe is therefore identical to the
    // map-of-lists layout this replaces.
    final counts = <int>[];
    final bxList = <int>[];
    final byList = <int>[];
    final bzList = <int>[];
    final slotAt = Int32List(count);
    slotAt.fillRange(0, count, -1);
    for (var v = 0; v < count; v++) {
      final x = positions[v * 3];
      final y = positions[v * 3 + 1];
      final z = positions[v * 3 + 2];
      // A non-finite coordinate has no cell: floor(±∞) throws and one
      // poisoned vertex must not crash the whole fit (a ±∞ vertex is
      // expected to simply never join a plane — see the scene h′
      // regression in plane_fit_test.dart).
      if (!(x.isFinite && y.isFinite && z.isFinite)) continue;
      final key = keyOf(x, y, z);
      var slot = _slotMap[key];
      if (slot == null) {
        slot = counts.length;
        _slotMap[key] = slot;
        bxList.add((key >> 42) - _gridOffset);
        byList.add(((key >> 21) & _gridMax) - _gridOffset);
        bzList.add((key & _gridMax) - _gridOffset);
        counts.add(0);
      }
      slotAt[v] = slot;
      counts[slot]++;
    }
    final occupied = counts.length;
    start = Int32List(occupied + 1);
    for (var s = 0; s < occupied; s++) {
      start[s + 1] = start[s] + counts[s];
    }
    pts = Int32List(start[occupied]);
    cbx = Int32List(occupied);
    cby = Int32List(occupied);
    cbz = Int32List(occupied);
    for (var s = 0; s < occupied; s++) {
      cbx[s] = bxList[s];
      cby[s] = byList[s];
      cbz[s] = bzList[s];
    }
    final cursor = Int32List(occupied);
    for (var s = 0; s < occupied; s++) {
      cursor[s] = start[s];
    }
    for (var v = 0; v < count; v++) {
      final s = slotAt[v];
      if (s < 0) continue;
      pts[cursor[s]++] = v;
    }

    // Dense slot table over the occupied box: one Int32List load per
    // neighbour probe instead of a boxed-key hash lookup. A grid whose
    // box cannot fit the cap (a handful of points spread over a huge
    // extent) stays on the key map.
    if (occupied > 0) {
      var minX = cbx[0], maxX = cbx[0];
      var minY = cby[0], maxY = cby[0];
      var minZ = cbz[0], maxZ = cbz[0];
      for (var s = 1; s < occupied; s++) {
        if (cbx[s] < minX) minX = cbx[s];
        if (cbx[s] > maxX) maxX = cbx[s];
        if (cby[s] < minY) minY = cby[s];
        if (cby[s] > maxY) maxY = cby[s];
        if (cbz[s] < minZ) minZ = cbz[s];
        if (cbz[s] > maxZ) maxZ = cbz[s];
      }
      final dimX = maxX - minX + 1;
      final dimY = maxY - minY + 1;
      final dimZ = maxZ - minZ + 1;
      final cap = math.max(count * 8, 1 << 16);
      // Compared without the product: a box at the packed-key cap on all
      // three axes (2^21 cells each) wraps the int64 product to a negative
      // value that would pass `product <= cap`, and the allocation below
      // would throw instead of the grid staying on the key map. Every
      // dimension is at least 1.
      if (dimX <= cap ~/ dimY ~/ dimZ) {
        final product = dimX * dimY * dimZ;
        final dense = Int32List(product);
        dense.fillRange(0, product, -1);
        for (var s = 0; s < occupied; s++) {
          dense[((cbx[s] - minX) * dimY + (cby[s] - minY)) * dimZ +
              (cbz[s] - minZ)] = s;
        }
        _dense = dense;
        _minX = minX;
        _minY = minY;
        _minZ = minZ;
        _dimX = dimX;
        _dimY = dimY;
        _dimZ = dimZ;
      }
    }
  }

  final Float32List positions;
  final double _inv;
  final _slotMap = <int, int>{};

  /// Cell s occupies pts[start[s]..start[s+1]) in ascending point order;
  /// slots are numbered in first-visit order.
  late final Int32List start;
  late final Int32List pts;
  late final Int32List cbx;
  late final Int32List cby;
  late final Int32List cbz;
  Int32List? _dense;
  int _minX = 0, _minY = 0, _minZ = 0;
  int _dimX = 0, _dimY = 0, _dimZ = 0;

  int get occupied => cbx.length;

  /// The slot of the cell containing grid coordinate (bx, by, bz), or
  /// -1 when the cell is empty. Coordinates are clamped into the packed
  /// key space first — a block probe at the grid border lands back on
  /// the border cell, exactly as the packed-key arithmetic did.
  int slotOf(int bx, int by, int bz) {
    var x = bx + _gridOffset;
    var y = by + _gridOffset;
    var z = bz + _gridOffset;
    if (x < 0) {
      x = 0;
    } else if (x > _gridMax) {
      x = _gridMax;
    }
    if (y < 0) {
      y = 0;
    } else if (y > _gridMax) {
      y = _gridMax;
    }
    if (z < 0) {
      z = 0;
    } else if (z > _gridMax) {
      z = _gridMax;
    }
    final dense = _dense;
    if (dense != null) {
      final dx = x - _gridOffset - _minX;
      if (dx < 0 || dx >= _dimX) return -1;
      final dy = y - _gridOffset - _minY;
      if (dy < 0 || dy >= _dimY) return -1;
      final dz = z - _gridOffset - _minZ;
      if (dz < 0 || dz >= _dimZ) return -1;
      return dense[(dx * _dimY + dy) * _dimZ + dz];
    }
    return _slotMap[(x << 42) | (y << 21) | z] ?? -1;
  }

  int keyOf(double x, double y, double z) {
    final bx = ((x * _inv).floor() + _gridOffset).clamp(0, _gridMax).toInt();
    final by = ((y * _inv).floor() + _gridOffset).clamp(0, _gridMax).toInt();
    final bz = ((z * _inv).floor() + _gridOffset).clamp(0, _gridMax).toInt();
    return (bx << 42) | (by << 21) | bz;
  }

  /// The cell coordinates a key packed (for the 27-cell adjacency walk).
  static const int _gridOffset = 1 << 20;
  static const int _gridMax = (1 << 21) - 1;
}

/// Mean distance from each of the first [count] points to its nearest
/// [PlaneFitOptions.outlierRemovalNeighbors] neighbours (within the
/// 27-cell block of the exclusion grid) lies above the cloud's
/// mean + [PlaneFitOptions.outlierRemovalStdFactor]·σ fence → the point
/// is a scattered noise outlier. Classic statistical outlier removal,
/// fence and all; the guard keeps sparse-but-real surfaces (the measured
/// 400–1500 pts/m² range) intact — their neighbour distances ARE the
/// cloud's typical spacing, the outliers sit whole scenes away from
/// anything. Returns null (remove nothing) below
/// [_outlierRemovalMinPoints] or with a degenerate neighbour budget.
Uint8List? _statisticalOutlierMask(
  Float32List positions,
  int count,
  PlaneFitOptions o, {
  /// The neighbour grid shared with the pipe stage when both stages run
  /// (identical points and cell size — see the call site).
  required _PointGrid grid,

  /// Vertices the mesh's own triangles reference. A triangle-connected
  /// vertex is surface BY CONSTRUCTION — the mesh vouches for it — and a
  /// purely positional fence must never thin it: a sparse but real
  /// surface (measured: a 6 pts/m² triangulated wall beside a dense
  /// floor) sits far above any global spacing fence, and removing its
  /// vertices silently kills feature-point steering for exactly the
  /// sparse-mesh walls that steering exists for. Isolated vertices (mesh
  /// junk, scan noise) carry no triangle and stay subject to the fence.
  /// Positions-only clouds (the live fitter's meshes) pass null and get
  /// the full positional test.
  Uint8List? meshConnected,
}) {
  final k = o.outlierRemovalNeighbors < 1 ? 1 : o.outlierRemovalNeighbors;
  if (count < math.max(_outlierRemovalMinPoints, k + 1)) return null;
  final cell = _exclusionCellSize(o);
  final dist = Float64List(count);
  // The k smallest squared neighbour distances, insertion-sorted (k ≤ 16
  // in practice — a fixed small buffer beats any general structure).
  final near = Float64List(k);
  for (var v = 0; v < count; v++) {
    final px = positions[v * 3];
    final py = positions[v * 3 + 1];
    final pz = positions[v * 3 + 2];
    if (!(px.isFinite && py.isFinite && pz.isFinite)) {
      // No cell, no neighbours: judged isolated, which the fence then
      // removes — the honest bucket for a vertex that no plane could
      // hold anyway.
      dist[v] = _outlierIsolatedDistance;
      continue;
    }
    final bx = (px / cell).floor();
    final by = (py / cell).floor();
    final bz = (pz / cell).floor();
    var filled = 0;
    var others = 0;
    // Own cell first, then the 26 neighbours in a rotation of the
    // original dx-slowest cycle: the own cell holds the nearest
    // candidates, so the k-th-smallest threshold tightens before the
    // outer rings are reached and the per-point filter declines the far
    // candidates at one comparison instead of shifting them into the
    // buffer. The accepted distances form the same multiset of k
    // smallest values whatever order the candidates arrive in (ties at
    // the threshold carry equal values, so the sorted buffer and its
    // sum are identical), hence the same dist[v] to the last bit.
    for (var step = 0; step < 27; step++) {
      final int dx;
      final int dy;
      final int dz;
      if (step == 0) {
        dx = 0;
        dy = 0;
        dz = 0;
      } else {
        // Rotation of the original cycle: q = (step + 13) % 27 starts it
        // at the own cell (q = 13) and keeps all 27 offsets distinct —
        // (0,0,0) only at step 0, (1,1,1) at step 13.
        final q = (step + 13) % 27;
        dx = q ~/ 9 - 1;
        dy = (q ~/ 3) % 3 - 1;
        dz = q % 3 - 1;
      }
      // Exact cell skip: once the buffer holds k distances, a neighbour
      // cell can only matter if some point inside it could beat the k-th
      // nearest — impossible when the point-to-cell-box gap alone already
      // reaches near[k-1], because every point u in that cell satisfies
      // d2(u) >= gap2 >= near[k-1] and the per-point filter below would
      // decline each of them (it continues on d2 >= near[k - 1]). The
      // box edges are nudged outward by cell*1e-9 — orders of magnitude
      // above the ulp-scale slack between the build's x*(1/cell) binning
      // and the (n+1)*cell box arithmetic, so every point the build
      // binned into the cell lies inside the nudged box and the gap is
      // a true lower bound. Skipping changes nothing observable: near[]
      // receives exactly the values it would have received, and the
      // isolated verdict cannot flip (skips require filled == k, so
      // others >= k > 0 — it is only ever tested against 0).
      if (filled == k) {
        final lowX = (bx + dx) * cell - cell * 1e-9;
        final highX = (bx + dx + 1) * cell + cell * 1e-9;
        final gx = lowX >= px ? lowX - px : (highX <= px ? px - highX : 0.0);
        final lowY = (by + dy) * cell - cell * 1e-9;
        final highY = (by + dy + 1) * cell + cell * 1e-9;
        final gy = lowY >= py ? lowY - py : (highY <= py ? py - highY : 0.0);
        final lowZ = (bz + dz) * cell - cell * 1e-9;
        final highZ = (bz + dz + 1) * cell + cell * 1e-9;
        final gz = lowZ >= pz ? lowZ - pz : (highZ <= pz ? pz - highZ : 0.0);
        if (gx * gx + gy * gy + gz * gz >= near[k - 1]) continue;
      }
      final s = grid.slotOf(bx + dx, by + dy, bz + dz);
      if (s < 0) continue;
      final end = grid.start[s + 1];
      for (var i = grid.start[s]; i < end; i++) {
        final u = grid.pts[i];
        if (u == v) continue;
        others++;
        final qx = positions[u * 3] - px;
        final qy = positions[u * 3 + 1] - py;
        final qz = positions[u * 3 + 2] - pz;
        final d2 = qx * qx + qy * qy + qz * qz;
        var slot = filled;
        if (filled < k) {
          filled++;
        } else {
          if (d2 >= near[k - 1]) continue;
          slot = k - 1;
        }
        while (slot > 0 && near[slot - 1] > d2) {
          near[slot] = near[slot - 1];
          slot--;
        }
        near[slot] = d2;
      }
    }
    if (others == 0 || filled == 0) {
      dist[v] = _outlierIsolatedDistance;
      continue;
    }
    var sum = 0.0;
    for (var i = 0; i < filled; i++) {
      sum += near[i];
    }
    final dd = math.sqrt(sum / filled);
    dist[v] = dd.isFinite ? dd : _outlierIsolatedDistance;
  }
  // Mean, σ and median run over REAL neighbour distances only — the
  // sentinel [_outlierIsolatedDistance] of an isolated point is a removal
  // verdict, not a sample. Fed into the population, one isolated vertex
  // in 100k drags the fence to kilometres, `outlierRemovalStdFactor`
  // never acts, and a tight noise cluster a few centimetres off a
  // surface survives every fence value.
  var sampled = 0;
  var mean = 0.0;
  for (var v = 0; v < count; v++) {
    final d = dist[v];
    if (d < _outlierIsolatedDistance) {
      mean += d;
      sampled++;
    }
  }
  if (sampled == 0) {
    // No real distance anywhere — every point's 27-cell block holds no
    // other point. The fence is a relative test with no population left
    // to fence against, so it abstains: masking the whole cloud would
    // leave legitimately sparse meshes nothing to fit (the live fitter's
    // positions-only snapshots carry grids spaced several cells apart —
    // one point per cell), and isolated points seed and claim nothing
    // anyway — they land in the unclaimed account either way.
    return null;
  }
  mean /= sampled;
  var variance = 0.0;
  for (var v = 0; v < count; v++) {
    final d = dist[v];
    if (d >= _outlierIsolatedDistance) continue;
    final e = d - mean;
    variance += e * e;
  }
  final std = math.sqrt(variance / sampled);
  if (!std.isFinite || !mean.isFinite) return null;
  // The fence's spread term is floored at a fraction of the MEDIAN
  // neighbour distance: on a noiseless uniform grid (the deterministic
  // unit-test scenes) σ collapses towards zero and the plain mean +
  // factor·σ fence sat BELOW the boundary vertices' slightly larger
  // neighbour distances, trimming every grid's perimeter (measured: the
  // 240 edge points of a plain 61×61 grid). The median anchors the
  // floor to the cloud's actual spacing — uniform sampling can never
  // sit above it, while genuinely isolated points sit whole multiples
  // of the median away and are still caught. Unvalidated until
  // device-tested.
  final spread = Float64List(sampled);
  var w = 0;
  for (var v = 0; v < count; v++) {
    if (dist[v] < _outlierIsolatedDistance) spread[w++] = dist[v];
  }
  spread.sort();
  final median = spread[sampled ~/ 2];
  final fence = mean +
      math.max(
        o.outlierRemovalStdFactor * std,
        _outlierFenceMedianFloorFraction * median,
      );
  // Sentinel points carry no measurable distance, and the isolation
  // verdict is grid-relative: the block reaches only 2 cells (6·voxel),
  // so a real surface spaced just past that reach reports the sentinel
  // for EVERY vertex (measured: the live fitter's 144-point room floors
  // at 0.18 m spacing read isolated wholesale while the 0.09 m wall
  // beside them measures fine). When isolation is WIDESPREAD the grid
  // under-resolves the cloud and the sentinel says nothing about the
  // points — masking them wholesale is exactly what the pre-fix fence's
  // sentinel inflation accidentally prevented, and it starved the live
  // fit of its surfaces. When isolation is RARE (the synthetic scenes'
  // scatter sits near 0.2%), an isolated point is genuinely detached
  // junk against a well-measured background.
  var isolated = 0;
  for (var v = 0; v < count; v++) {
    if (dist[v] >= _outlierIsolatedDistance) isolated++;
  }
  final maskSentinels = isolated / count <= _outlierIsolatedMaskMaxFraction;
  final mask = Uint8List(count);
  for (var v = 0; v < count; v++) {
    if (meshConnected != null && meshConnected[v] != 0) continue;
    final d = dist[v];
    // A sentinel never compares against the fence — a real fence sits
    // orders of magnitude below the sentinel, so the comparison would
    // mask every isolated point regardless of the gate above. Whether
    // isolation is a verdict is [maskSentinels]' call alone.
    if (d >= _outlierIsolatedDistance) {
      if (maskSentinels) mask[v] = 1;
    } else if (d > fence) {
      mask[v] = 1;
    }
  }
  return mask;
}

/// Cell key from already-computed cell coordinates (the negative-offset
/// shift must match [_PointGrid.keyOf]).
/// Points on a pipe-like cylinder, kept out of the planes. The detector
/// marks locally CURVED cells, groups them into connected components and
/// fits each component as a cylinder:
///
///   1. MARK — cells whose 27-cell neighbourhood's position covariance
///      has λ2 ≤ [_pipeCurvedRatio]·λ3 (a rod's circular cross-section;
///      any plane slab is ≥ 10× flatter) and that pass the corner filter
///      ([_isCornerCell]: two tight normal clusters well apart = two
///      planes meeting, not curvature) are marked.
///   2. FIT — the marked cells' 26-connected components, largest first
///      (≤ [_pipeMaxComponents] of them), are fitted directly with
///      [_fitCylinder]: position-PCA axis, median-centred robust radius,
///      gated by the shell share, the radius window
///      ([PlaneFitOptions.pipeRadiusMinMeters,
///      PlaneFitOptions.pipeRadiusMaxMeters]), radial-normal agreement
///      and angular coverage. A first pass on the component's cells may
///      carry attached-plane points; the second pass on the fitted
///      inliers alone reselects the shell before the gates judge it.
///      Accepted inliers are masked and the next components are tried,
///      at most [PlaneFitOptions.pipeMaxCylinders] cylinders.
///
/// Returns the mask (1 = pipe point), or null when nothing qualified.
/// Deterministic; read-only.
Uint8List? _detectPipeMask({
  required Float32List positions,
  required Float32List normals,
  required Float64List normalLen,
  required int count,
  required Uint8List exclude,
  required double band,
  required PlaneFitOptions o,

  /// The neighbour grid shared with the statistical fence when both
  /// stages run (identical points and cell size — see the call site).
  required _PointGrid grid,
}) {
  final cell = _exclusionCellSize(o);

  var usable = 0;
  for (var v = 0; v < count; v++) {
    if (exclude[v] == 0) usable++;
  }
  if (usable < 2 * _pipeMinInliers) return null;

  // Curved-cell marks: a pipe's block has a circular cross-section
  // (λ2 ≈ λ3); every plane, wall corner and L-junction is flat (λ3 is the
  // surface thickness and λ2 the in-plane spread, so their λ2/λ3 lands
  // orders of magnitude above the [_pipeCurvedRatio] gate). Trials anchor
  // only in marked cells, so plane/corner pairs never spawn trials at all.
  //
  // Marks are per CELL — connectivity, seed fits and trials all run per
  // cell — so the budget strides over OCCUPIED CELLS, not points: every
  // selected cell is evaluated exactly once against its full 27-cell
  // block. A per-point stride skips a cell as soon as its population
  // drops under the stride — exactly the sparsely-populated cells a thin
  // pipe run is made of — and silently starves the components above the
  // inlier gate; it also re-evaluates the dense cells' identical blocks
  // many times over.
  final cellStride = (grid.occupied / _pipeMarkBudget).ceil();
  var cellSeen = 0;
  final cellMarked = <int>[];
  for (var s = 0; s < grid.occupied; s++) {
    if (cellSeen++ % cellStride != 0) continue;
    final bx = grid.cbx[s];
    final by = grid.cby[s];
    final bz = grid.cbz[s];
    var mx = 0.0, my = 0.0, mz = 0.0, m = 0;
    var sxx = 0.0, sxy = 0.0, sxz = 0.0;
    var syy = 0.0, syz = 0.0, szz = 0.0;
    for (var dx = -1; dx <= 1; dx++) {
      for (var dy = -1; dy <= 1; dy++) {
        for (var dz = -1; dz <= 1; dz++) {
          final ns = grid.slotOf(bx + dx, by + dy, bz + dz);
          if (ns < 0) continue;
          final end = grid.start[ns + 1];
          for (var i = grid.start[ns]; i < end; i++) {
            final u = grid.pts[i];
            if (exclude[u] != 0) continue;
            final qx = positions[u * 3];
            final qy = positions[u * 3 + 1];
            final qz = positions[u * 3 + 2];
            mx += qx;
            my += qy;
            mz += qz;
            sxx += qx * qx;
            sxy += qx * qy;
            sxz += qx * qz;
            syy += qy * qy;
            syz += qy * qz;
            szz += qz * qz;
            m++;
          }
        }
      }
    }
    if (m < _pipeMarkMinBlockPoints) continue;
    mx /= m;
    my /= m;
    mz /= m;
    final cxx = sxx / m - mx * mx;
    final cxy = sxy / m - mx * my;
    final cxz = sxz / m - mx * mz;
    final cyy = syy / m - my * my;
    final cyz = syz / m - my * mz;
    final czz = szz / m - mz * mz;
    final (l1, l2, l3) = _eigenvaluesSymmetric3(
      cxx,
      cxy,
      cxz,
      cyy,
      cyz,
      czz,
    );
    // Rod: circular cross-section → λ2 ≈ λ3. Plane / L-junction: λ3 is
    // the surface thickness, λ2 the in-plane spread — λ2/λ3 lands orders
    // of magnitude above the gate. λ3 at exactly 0 (a perfect plane)
    // cannot divide → never marks.
    if (!(l3 > 1e-12) || l2 > _pipeCurvedRatio * l3) continue;
    // Corner filter: two tight normal clusters well apart = two planes
    // meeting. Only channel normals judge; without them the mark stands.
    if (_isCornerCell(
      grid,
      positions,
      normals,
      normalLen,
      exclude,
      cell,
      bx,
      by,
      bz,
    )) {
      continue;
    }
    cellMarked.add(s);
  }
  if (cellMarked.isEmpty) return null;
  final mask = Uint8List(count);
  var accepted = 0;

  // Connected components of marked cells (26-neighbourhood): a pipe run
  // is one long component of curved cells, but neighbouring surfaces can
  // bridge components (two pipes resting on the floor merge with the
  // floor strip between them), so a component is SEARCHED, not fitted:
  // strided seed cells each fit the cylinder locally on their 27-cell
  // block (axis = block position PCA or block normal-covariance pole),
  // then the annulus shell grows through the whole component and the
  // gates judge the grown fit. Accepted inliers are masked and the same
  // component is retried on the remainder — measured on two-pipes, where
  // both pipes share one component with the floor.
  final components = <List<int>>[];
  final isMarked = Uint8List(grid.occupied);
  for (final s in cellMarked) {
    isMarked[s] = 1;
  }
  final visited = Uint8List(grid.occupied);
  for (final key in cellMarked) {
    if (visited[key] != 0) continue;
    final comp = <int>[key];
    visited[key] = 1;
    final queue = <int>[key];
    while (queue.isNotEmpty) {
      final k = queue.removeLast();
      final bx = grid.cbx[k];
      final by = grid.cby[k];
      final bz = grid.cbz[k];
      for (var dx = -1; dx <= 1; dx++) {
        for (var dy = -1; dy <= 1; dy++) {
          for (var dz = -1; dz <= 1; dz++) {
            if (dx == 0 && dy == 0 && dz == 0) continue;
            final nk = grid.slotOf(bx + dx, by + dy, bz + dz);
            if (nk < 0 || isMarked[nk] == 0 || visited[nk] != 0) continue;
            visited[nk] = 1;
            comp.add(nk);
            queue.add(nk);
          }
        }
      }
    }
    components.add(comp);
  }
  final sizes = [for (final c in components) c.length];
  final order = [for (var i = 0; i < components.length; i++) i]
    ..sort((a, b) => sizes[b] - sizes[a]);
  final fitTolerance = math.max(band, _pipeMinFitToleranceMeters);
  for (var rank = 0;
      rank < components.length &&
          rank < _pipeMaxComponents &&
          accepted < o.pipeMaxCylinders;
      rank++) {
    final comp = components[order[rank]];
    while (accepted < o.pipeMaxCylinders) {
      final members = <int>[];
      for (final key in comp) {
        final end = grid.start[key + 1];
        for (var i = grid.start[key]; i < end; i++) {
          final u = grid.pts[i];
          if (exclude[u] == 0 && mask[u] == 0) members.add(u);
        }
      }
      if (members.length < _pipeMinInliers) break;
      final seedStride = math.max(1, comp.length ~/ _pipeSeedsPerComponent);
      _CylinderFit? best;
      for (var s = 0; s < comp.length; s += seedStride) {
        final seed = comp[s];
        // Seed block: the 27 cells around the seed cell. Its position
        // PCA gives the local pipe axis (the block is elongated along
        // the run); its channel normals' covariance pole gives the same
        // axis for curved surfaces even where the block carries
        // attached-plane points.
        final bx = grid.cbx[seed];
        final by = grid.cby[seed];
        final bz = grid.cbz[seed];
        final block = <int>[];
        var nrmxx = 0.0, nrmxy = 0.0, nrmxz = 0.0;
        var nrmyy = 0.0, nrmyz = 0.0, nrmzz = 0.0;
        var nNorm = 0;
        var mx = 0.0, my = 0.0, mz = 0.0;
        for (var dx = -1; dx <= 1; dx++) {
          for (var dy = -1; dy <= 1; dy++) {
            for (var dz = -1; dz <= 1; dz++) {
              final ns = grid.slotOf(bx + dx, by + dy, bz + dz);
              if (ns < 0) continue;
              final end = grid.start[ns + 1];
              for (var i = grid.start[ns]; i < end; i++) {
                final u = grid.pts[i];
                if (exclude[u] != 0 || mask[u] != 0) continue;
                block.add(u);
                mx += positions[u * 3];
                my += positions[u * 3 + 1];
                mz += positions[u * 3 + 2];
                final len = normalLen[u];
                if (len > _normalLengthEpsilon) {
                  final nx = normals[u * 3] / len;
                  final ny = normals[u * 3 + 1] / len;
                  final nz = normals[u * 3 + 2] / len;
                  nrmxx += nx * nx;
                  nrmxy += nx * ny;
                  nrmxz += nx * nz;
                  nrmyy += ny * ny;
                  nrmyz += ny * nz;
                  nrmzz += nz * nz;
                  nNorm++;
                }
              }
            }
          }
        }
        if (block.length < _pipeMarkMinBlockPoints) continue;
        mx /= block.length;
        my /= block.length;
        mz /= block.length;
        var pxx = 0.0, pxy = 0.0, pxz = 0.0, pyy = 0.0, pyz = 0.0, pzz = 0.0;
        for (final u in block) {
          final dx = positions[u * 3] - mx;
          final dy = positions[u * 3 + 1] - my;
          final dz = positions[u * 3 + 2] - mz;
          pxx += dx * dx;
          pxy += dx * dy;
          pxz += dx * dz;
          pyy += dy * dy;
          pyz += dy * dz;
          pzz += dz * dz;
        }
        for (final axis in [
          _largestEigenvector(pxx, pxy, pxz, pyy, pyz, pzz),
          if (nNorm >= _pipeCornerMinNormals)
            _smallestEigenvector(
              nrmxx,
              nrmxy,
              nrmxz,
              nrmyy,
              nrmyz,
              nrmzz,
            ),
        ]) {
          if (axis.length2 <= 0) continue;
          // Local fit on the seed block (centroid init — the seed block
          // mean is close to the pipe axis for a block dominated by the
          // pipe), then grow the annulus through the whole component.
          var fit = _fitCylinder(
            positions,
            normals,
            normalLen,
            block,
            fitTolerance,
            o,
            axis: axis,
          );
          for (var grow = 0; grow < _pipeGrowPasses; grow++) {
            final shell = <int>[];
            for (final u in members) {
              final rd = _radialDistance(positions, u, fit.centre, fit.axis);
              if ((rd - fit.radius).abs() <= fitTolerance) shell.add(u);
            }
            if (shell.length <= fit.inliers.length) break;
            final grown = _fitCylinder(
              positions,
              normals,
              normalLen,
              shell,
              fitTolerance,
              o,
              axis: fit.axis,
              // Anchor at the previous centre and radius: the shell was
              // collected around them, and growth refines the CENTRE only
              // (radius frozen at the hint — see the radius comment in
              // [_fitCylinder]): a re-picked annulus walks the radius
              // outward pass by pass into the floor rings of a mixed
              // component (measured on two-pipes: 0.052 → 0.077 → 0.094,
              // the pipe plus its floor seat; measured on deep-wide,
              // pre-freeze c8: 0.17 → 0.20 → 0.24 → 0.27), while the
              // frozen fit can only extend along the run.
              seedCentre: fit.centre,
              radiusHint: fit.radius,
            );
            // Growth may only improve a valid fit: a grown fit that
            // fails the gates never replaces the fit it grew from
            // (measured basic c9: an invalid grown fit discarded a
            // valid seed fit and the pipe was lost entirely).
            if (!grown.valid || grown.inliers.length <= fit.inliers.length) {
              break;
            }
            fit = grown;
          }
          if (fit.valid &&
              fit.inliers.length >= _pipeMinInliers &&
              (best == null || fit.inliers.length > best.inliers.length)) {
            best = fit;
          }
        }
      }
      if (best == null) break;
      for (final u in best.inliers) {
        // Outward-facing capture: the accepted fit's centre passed the
        // agreement gates, so its radial directions are trustworthy; a
        // point whose channel normal faces INTO the axis (the strip the
        // pipe rests on) or ⊥ away from the radial line (the strip
        // beside it) is not pipe surface, however well it sits inside
        // the annulus tolerance (see [_pipeCaptureNormalDotMin]). The
        // point simply stays unmasked: its own surface claims it.
        final dot = _radialNormalDot(
          positions,
          normals,
          normalLen,
          u,
          best.centre,
          best.axis,
        );
        if (dot != null && dot < _pipeCaptureNormalDotMin) continue;
        mask[u] = 1;
      }
      accepted++;
    }
  }
  return accepted > 0 ? mask : null;
}

/// True when the cell at block coordinates (bx, by, bz) holds two tight,
/// well-separated normal clusters — two planes meeting at a corner, not a
/// pipe. The cell's channel normals are split by the sign of their dot
/// with the dominant normal-covariance direction; a corner's two clusters
/// each hug their mean within [_pipeCornerSplitDotMin] and the means sit
/// ≥ [_pipeCornerClusterAngleMinDeg] apart. A pipe's normals sweep
/// continuously, so some normal always sits far from both means. Cells
/// with fewer than [_pipeCornerMinNormals] channel normals are judged
/// only by the curvature mark (the mark stands).
bool _isCornerCell(
  _PointGrid grid,
  Float32List positions,
  Float32List normals,
  Float64List normalLen,
  Uint8List exclude,
  double cell,
  int bx,
  int by,
  int bz,
) {
  final ns = <Vector3>[];
  for (var dx = -1; dx <= 1; dx++) {
    for (var dy = -1; dy <= 1; dy++) {
      for (var dz = -1; dz <= 1; dz++) {
        final s = grid.slotOf(bx + dx, by + dy, bz + dz);
        if (s < 0) continue;
        final end = grid.start[s + 1];
        for (var i = grid.start[s]; i < end; i++) {
          final u = grid.pts[i];
          if (exclude[u] != 0) continue;
          final len = normalLen[u];
          if (!(len > _normalLengthEpsilon)) continue;
          ns.add(
            Vector3(
              normals[u * 3] / len,
              normals[u * 3 + 1] / len,
              normals[u * 3 + 2] / len,
            ),
          );
        }
      }
    }
  }
  if (ns.length < _pipeCornerMinNormals) return false;
  double sxx = 0, sxy = 0, sxz = 0, syy = 0, syz = 0, szz = 0;
  for (final n in ns) {
    sxx += n.x * n.x;
    sxy += n.x * n.y;
    sxz += n.x * n.z;
    syy += n.y * n.y;
    syz += n.y * n.z;
    szz += n.z * n.z;
  }
  final e = _largestEigenvector(sxx, sxy, sxz, syy, syz, szz);
  if (e.length2 <= 0) return false;
  double m1x = 0, m1y = 0, m1z = 0, m2x = 0, m2y = 0, m2z = 0;
  var n1 = 0, n2 = 0;
  for (final n in ns) {
    if (n.dot(e) >= 0) {
      m1x += n.x;
      m1y += n.y;
      m1z += n.z;
      n1++;
    } else {
      m2x += n.x;
      m2y += n.y;
      m2z += n.z;
      n2++;
    }
  }
  if (n1 == 0 || n2 == 0) return false;
  final l1 = math.sqrt(m1x * m1x + m1y * m1y + m1z * m1z);
  final l2 = math.sqrt(m2x * m2x + m2y * m2y + m2z * m2z);
  if (!(l1 > 0) || !(l2 > 0)) return false;
  final c1x = m1x / l1, c1y = m1y / l1, c1z = m1z / l1;
  final c2x = m2x / l2, c2y = m2y / l2, c2z = m2z / l2;
  final sep = c1x * c2x + c1y * c2y + c1z * c2z;
  if (math.acos(sep.clamp(-1.0, 1.0)) <
      _pipeCornerClusterAngleMinDeg * math.pi / 180) {
    return false;
  }
  for (final n in ns) {
    final dot = n.dot(e) >= 0
        ? n.x * c1x + n.y * c1y + n.z * c1z
        : n.x * c2x + n.y * c2y + n.z * c2z;
    if (dot.abs() < _pipeCornerSplitDotMin) return false;
  }
  return true;
}

/// Distance of point [m] from the axis line through [centre] with
/// direction [axis].
double _radialDistance(
  Float32List positions,
  int m,
  Vector3 centre,
  Vector3 axis,
) {
  final dx = positions[m * 3] - centre.x;
  final dy = positions[m * 3 + 1] - centre.y;
  final dz = positions[m * 3 + 2] - centre.z;
  final along = dx * axis.x + dy * axis.y + dz * axis.z;
  final rx = dx - along * axis.x;
  final ry = dy - along * axis.y;
  final rz = dz - along * axis.z;
  return math.sqrt(rx * rx + ry * ry + rz * rz);
}

/// Signed dot of the point's channel normal with the radial direction
/// (point − centre, ⊥ axis, outward = positive): +1 on a cylinder's
/// outward surface, −1 on a flat strip INSIDE the radius, ~0 on a strip
/// beside it. Null when the point carries no usable normal — the caller
/// decides what an unjudged point does (see
/// [_pipeCaptureNormalDotMin]).
double? _radialNormalDot(
  Float32List positions,
  Float32List normals,
  Float64List normalLen,
  int m,
  Vector3 centre,
  Vector3 axis,
) {
  final len = normalLen[m];
  if (!(len > _normalLengthEpsilon)) return null;
  final dx = positions[m * 3] - centre.x;
  final dy = positions[m * 3 + 1] - centre.y;
  final dz = positions[m * 3 + 2] - centre.z;
  final along = dx * axis.x + dy * axis.y + dz * axis.z;
  final rx = dx - along * axis.x;
  final ry = dy - along * axis.y;
  final rz = dz - along * axis.z;
  final rd = math.sqrt(rx * rx + ry * ry + rz * rz);
  if (rd <= 0) return null;
  return (normals[m * 3] * rx +
          normals[m * 3 + 1] * ry +
          normals[m * 3 + 2] * rz) /
      (len * rd);
}

/// The fraction of [_pipeAngularCoverageBins] equal angular bins the
/// [angles] (radians in (−π, π]) occupy — at least one angle per bin.
double _angularBinShare(List<double> angles) {
  final bins = Uint8List(_pipeAngularCoverageBins);
  for (final a in angles) {
    final b =
        (((a + math.pi) / (2 * math.pi)) * _pipeAngularCoverageBins).floor();
    if (b >= 0 && b < _pipeAngularCoverageBins) bins[b] = 1;
  }
  var occupied = 0;
  for (final b in bins) {
    occupied += b;
  }
  return occupied / _pipeAngularCoverageBins;
}

/// The eigenvalues of a symmetric 3 × 3 in descending order — cyclic
/// Jacobi, deterministic sweep order, the same solver
/// [_smallestEigenvector] runs.
(double, double, double) _eigenvaluesSymmetric3(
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
    }
  }
  final e0 = a[0][0], e1 = a[1][1], e2 = a[2][2];
  final maxE = math.max(e0, math.max(e1, e2));
  final minE = math.min(e0, math.min(e1, e2));
  return (maxE, e0 + e1 + e2 - maxE - minE, minE);
}

/// Unit eigenvector of the LARGEST eigenvalue of the symmetric matrix
/// [[sxx, sxy, sxz], [sxy, syy, syz], [sxz, syz, szz]] — cyclic Jacobi,
/// deterministic sweep order. Zero vector when the solve fails.
Vector3 _largestEigenvector(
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
  if (a[1][1] > a[best][best]) best = 1;
  if (a[2][2] > a[best][best]) best = 2;
  final n = Vector3(v[0][best], v[1][best], v[2][best]);
  final len = n.length;
  if (!len.isFinite || len <= 0) return Vector3.zero();
  n.scale(1 / len);
  return n;
}

/// One validated cylinder over [members] (indices into [positions]):
/// axis = largest eigenvector of the members' position covariance, centre
/// and radius from a Kåsa circle fit on the plane ⊥ the axis, inliers =
/// points within [tolerance] of the shell whose normal agrees radially.
/// [valid] is the three-gate verdict (shell share, radius window, normal
/// agreement). Deterministic; read-only.
class _CylinderFit {
  _CylinderFit({
    required this.axis,
    required this.centre,
    required this.radius,
    required this.inliers,
    required this.valid,
  });

  final Vector3 axis;
  final Vector3 centre;
  final double radius;
  final List<int> inliers;
  final bool valid;
}

_CylinderFit _fitCylinder(
  Float32List positions,
  Float32List normals,
  Float64List normalLen,
  List<int> members,
  double tolerance,
  PlaneFitOptions o, {
  Vector3? axis,
  Vector3? seedCentre,
  double? radiusHint,
}) {
  if (members.isEmpty) {
    return _CylinderFit(
      axis: Vector3.zero(),
      centre: Vector3.zero(),
      radius: 0,
      inliers: const [],
      valid: false,
    );
  }
  var cx = 0.0, cy = 0.0, cz = 0.0;
  for (final m in members) {
    cx += positions[m * 3];
    cy += positions[m * 3 + 1];
    cz += positions[m * 3 + 2];
  }
  cx /= members.length;
  cy /= members.length;
  cz /= members.length;
  final Vector3 axisDir;
  if (axis != null) {
    axisDir = axis.normalized();
  } else {
    var sxx = 0.0, sxy = 0.0, sxz = 0.0;
    var syy = 0.0, syz = 0.0, szz = 0.0;
    for (final m in members) {
      final dx = positions[m * 3] - cx;
      final dy = positions[m * 3 + 1] - cy;
      final dz = positions[m * 3 + 2] - cz;
      sxx += dx * dx;
      sxy += dx * dy;
      sxz += dx * dz;
      syy += dy * dy;
      syz += dy * dz;
      szz += dz * dz;
    }
    axisDir = _largestEigenvector(sxx, sxy, sxz, syy, syz, szz);
  }
  if (axisDir.length2 <= 0) {
    return _CylinderFit(
      axis: axisDir,
      centre: Vector3(cx, cy, cz),
      radius: 0,
      inliers: const [],
      valid: false,
    );
  }
  // In-plane basis ⊥ the axis.
  final t1 = Vector3(1.0, 0.0, 0.0);
  if (axisDir.x.abs() > 0.9) {
    t1
      ..x = 0.0
      ..y = 1.0;
  }
  final t2 = axisDir.cross(t1).normalized();
  t1
    ..setFrom(t2.cross(axisDir))
    ..normalize();
  if (t2.length2 <= 0 || t1.length2 <= 0) {
    return _CylinderFit(
      axis: axisDir,
      centre: Vector3(cx, cy, cz),
      radius: 0,
      inliers: const [],
      valid: false,
    );
  }

  // Robust centre + radius: the algebraic Kåsa circle fit is unusable
  // here — on the deep-wide pipe (an annulus whose radial distance varies
  // 0.021 → 0.056 by sector — a squashed pipe) it displaced the centre by
  // 1.7× the true radius and doubled the radius, collapsing the radial-
  // normal gate on PURE pipe points. Instead iterate a median-centred
  // geometric fit from the member centroid (or [seedCentre]): radius =
  // median radial distance, centre shift = mean (radial − R) over shell
  // inliers. The median resists the sector-width spread; the shift is
  // ⊥ the axis.
  final centre = seedCentre == null
      ? Vector3(cx, cy, cz)
      : Vector3(seedCentre.x, seedCentre.y, seedCentre.z);
  final maxCentreShift =
      seedCentre == null ? double.infinity : _pipeCentreClampMeters;
  var radius = 0.0;
  var prevShift = double.infinity;
  for (var pass = 0; pass < _pipeCentrePasses; pass++) {
    final rds = Float64List(members.length);
    final agreeIdx = <int>[];
    for (var i = 0; i < members.length; i++) {
      final m = members[i];
      final dx = positions[m * 3] - centre.x;
      final dy = positions[m * 3 + 1] - centre.y;
      final dz = positions[m * 3 + 2] - centre.z;
      final along = dx * axisDir.x + dy * axisDir.y + dz * axisDir.z;
      final rx = dx - along * axisDir.x;
      final ry = dy - along * axisDir.y;
      final rz = dz - along * axisDir.z;
      final rd = math.sqrt(rx * rx + ry * ry + rz * rz);
      rds[i] = rd;
      final len = normalLen[m];
      if (len > _normalLengthEpsilon && rd > 0) {
        final dot = (normals[m * 3] * rx +
                normals[m * 3 + 1] * ry +
                normals[m * 3 + 2] * rz) /
            (len * rd);
        if (dot.abs() >= _pipeNormalDotMin) agreeIdx.add(i);
      }
    }
    // Radius: on the SEED pass (no [radiusHint]) the densest annulus of
    // the radially-agreeing subset, not the median. The floor strip under
    // a pipe agrees radially where it touches (its normal is vertical, the
    // radial direction straight down) and floor rings are radially denser
    // than a thin pipe annulus — on a mixture (two parallel pipes of
    // different radii + the floor strip under them — measured on
    // two-pipes) the median lands BETWEEN the annuli (R 0.10-0.13, refused
    // by the radius window) while the mode can snap to a floor ring
    // (measured: a thin pipe's seed blocks read R 0.054 against a true
    // R 0.040 — the floor ring out-densifies it when the whole block
    // votes). The agreeing subset concentrates on the annuli — the pipe's
    // arc out-densifies the floor band there.
    //
    // On the GROWTH passes ([radiusHint] given) the radius is FROZEN at
    // the hint: growth must extend the fit ALONG the run, not re-pick an
    // annulus. A hinted search that re-picks walks the radius outward one
    // mode window per pass — measured on two-pipes, nrm, at the stride
    // marking (fb97a9d): a valid pure-pipe seed fit (R 0.052) grew
    // 0.052 → 0.077 → 0.094, each step wrapping the denser floor ring of
    // the merged component into a fit that still passed every gate, and
    // ended masking 488 floor/wall points while the second pipe's
    // candidates walked past the radius cap (R 0.110/0.139, refused) and
    // the pipe was lost entirely. A frozen radius cannot walk: the shell
    // grows along the annulus, the centre keeps refining under the
    // [_pipeCentreClampMeters] clamp, and the grown fit's inliers are the
    // seed's annulus plus its axial extension.
    double med;
    if (radiusHint != null) {
      med = radiusHint;
    } else {
      List<double> modeBase;
      final agreeShareOfMembers = agreeIdx.length / members.length;
      if (agreeIdx.length >= _pipeAgreeCoreMinPoints &&
          agreeShareOfMembers >= 0.25) {
        modeBase = [for (final i in agreeIdx) rds[i]];
      } else {
        modeBase = rds;
      }
      modeBase.sort();
      final sorted = Float64List.fromList(modeBase);
      // Densest annulus window of width 2·[_pipeModeWindowMeters] around
      // each candidate (the window mid lands mid-annulus).
      var lo = 0;
      var modeCount = 0;
      var modeRadius = sorted[sorted.length ~/ 2];
      for (var i = 0; i < sorted.length; i++) {
        if (i > 0 && sorted[i] == sorted[i - 1]) continue;
        final hi = sorted[i] + 2 * _pipeModeWindowMeters;
        var j = lo;
        if (j < i) j = i;
        while (j < sorted.length && sorted[j] <= hi) {
          j++;
        }
        lo = j;
        final cnt = j - i;
        if (cnt > modeCount) {
          modeCount = cnt;
          modeRadius = sorted[i] + _pipeModeWindowMeters;
        }
      }
      med = modeRadius;
    }
    var sx = 0.0, sy = 0.0, sz = 0.0;
    var nIn = 0;
    for (var i = 0; i < members.length; i++) {
      final d = rds[i] - med;
      if (d.abs() > tolerance) continue;
      final m = members[i];
      final dx = positions[m * 3] - centre.x;
      final dy = positions[m * 3 + 1] - centre.y;
      final dz = positions[m * 3 + 2] - centre.z;
      final along = dx * axisDir.x + dy * axisDir.y + dz * axisDir.z;
      final rx = dx - along * axisDir.x;
      final ry = dy - along * axisDir.y;
      final rz = dz - along * axisDir.z;
      final rd = math.sqrt(rx * rx + ry * ry + rz * rz);
      if (rd <= 0) continue;
      final w = d / rd;
      sx += rx * w;
      sy += ry * w;
      sz += rz * w;
      nIn++;
    }
    radius = med;
    if (nIn == 0) break;
    final shift = math.sqrt(sx * sx + sy * sy + sz * sz) / nIn;
    centre
      ..x += sx / nIn
      ..y += sy / nIn
      ..z += sz / nIn;
    if (seedCentre != null) {
      // The centre of a pipe lies within its radius of every surface
      // point, and the seed point sits on the surface: clamp the
      // iterated centre to the seed neighbourhood so the fit cannot
      // wander onto a larger competing annulus (measured on two-pipes:
      // an unconstrained growth refit re-initialised at the mixed
      // centroid, drifted between pipe and floor and converged at
      // R 0.147 — past the radius window — while the anchored fit stays
      // at R ≈ 0.05).
      final dx = centre.x - seedCentre.x;
      final dy = centre.y - seedCentre.y;
      final dz = centre.z - seedCentre.z;
      final d = math.sqrt(dx * dx + dy * dy + dz * dz);
      if (d > maxCentreShift) {
        final f = maxCentreShift / d;
        centre
          ..x = seedCentre.x + dx * f
          ..y = seedCentre.y + dy * f
          ..z = seedCentre.z + dz * f;
      }
    }
    if (shift < _pipeCentreShiftEpsilon || shift > prevShift) break;
    prevShift = shift;
  }

  // Shell inliers + radial-normal agreement.
  final inliers = <int>[];
  var agree = 0;
  final angles = <double>[];
  final normalAngles = <double>[];
  for (var i = 0; i < members.length; i++) {
    final m = members[i];
    final dx = positions[m * 3] - centre.x;
    final dy = positions[m * 3 + 1] - centre.y;
    final dz = positions[m * 3 + 2] - centre.z;
    final along = dx * axisDir.x + dy * axisDir.y + dz * axisDir.z;
    final rx = dx - along * axisDir.x;
    final ry = dy - along * axisDir.y;
    final rz = dz - along * axisDir.z;
    final dist = math.sqrt(rx * rx + ry * ry + rz * rz);
    if ((dist - radius).abs() > tolerance) continue;
    inliers.add(m);
    angles.add(
      math.atan2(
        dx * t2.x + dy * t2.y + dz * t2.z,
        dx * t1.x + dy * t1.y + dz * t1.z,
      ),
    );
    final len = normalLen[m];
    if (len > _normalLengthEpsilon) {
      final nx = normals[m * 3] / len;
      final ny = normals[m * 3 + 1] / len;
      final nz = normals[m * 3 + 2] / len;
      if (dist > 0) {
        final dot = (nx * rx + ny * ry + nz * rz) / dist;
        if (dot.abs() >= _pipeNormalDotMin) agree++;
      }
      // The normal's direction ⊥ the axis: a pipe's normals sweep the
      // same angular arc as its surface, a flat strip's normals sit in
      // one or two constant directions however their POINTS spread
      // around the axis (see [_pipeMinNormalCoverage]).
      final pn = nx * axisDir.x + ny * axisDir.y + nz * axisDir.z;
      final gx = nx - pn * axisDir.x;
      final gy = ny - pn * axisDir.y;
      final gz = nz - pn * axisDir.z;
      final gl = math.sqrt(gx * gx + gy * gy + gz * gz);
      if (gl > 1e-6) {
        normalAngles.add(
          math.atan2(
            gx * t2.x + gy * t2.y + gz * t2.z,
            gx * t1.x + gy * t1.y + gz * t1.z,
          ),
        );
      }
    }
  }
  // Angular coverage of the inliers around the axis: the fraction of
  // [_pipeAngularCoverageBins] equal bins holding at least one inlier. A
  // pipe's arc wraps the axis; a flat strip's shell points spread across
  // the strip's rectangle and can cover most bins (measured pipe-free
  // seam strips: 0.67) — the NORMAL coverage below is what separates
  // them.
  var coverage = 0.0;
  var normalCoverage = 0.0;
  if (angles.length >= 2) {
    coverage = _angularBinShare(angles);
  }
  if (normalAngles.length >= 2) {
    normalCoverage = _angularBinShare(normalAngles);
  }
  if (inliers.isEmpty) {
    return _CylinderFit(
      axis: axisDir,
      centre: centre,
      radius: radius,
      inliers: inliers,
      valid: false,
    );
  }
  final shellShare = inliers.length / members.length;
  final agreeShare = agree / inliers.length;
  // Robust radius for the acceptance window: the algebraic Kåsa radius
  // inflates on partial arcs (a clean 31%-arc pipe shell refits to 2× the
  // true radius), the median radial distance does not. Measured deep-wide:
  // true pipe inlier median ≈ 0.045-0.055, corner-blend cylinders ≥ 0.09.
  final dists = Float64List(inliers.length);
  for (var i = 0; i < inliers.length; i++) {
    final m = inliers[i];
    final dx = positions[m * 3] - centre.x;
    final dy = positions[m * 3 + 1] - centre.y;
    final dz = positions[m * 3 + 2] - centre.z;
    final along = dx * axisDir.x + dy * axisDir.y + dz * axisDir.z;
    dists[i] = math.sqrt(
      (dx - along * axisDir.x) * (dx - along * axisDir.x) +
          (dy - along * axisDir.y) * (dy - along * axisDir.y) +
          (dz - along * axisDir.z) * (dz - along * axisDir.z),
    );
  }
  dists.sort();
  final radiusRobust = dists.isEmpty
      ? radius
      : (dists.length.isOdd
          ? dists[dists.length ~/ 2]
          : (dists[dists.length ~/ 2 - 1] + dists[dists.length ~/ 2]) / 2);
  final valid = shellShare >= _pipeMinClusterInlierFraction &&
      radiusRobust >= o.pipeRadiusMinMeters &&
      radiusRobust <= o.pipeRadiusMaxMeters &&
      agreeShare >= _pipeNormalAgreeFraction &&
      coverage >= _pipeMinAngularCoverage &&
      normalCoverage >= _pipeMinNormalCoverage;
  return _CylinderFit(
    axis: axisDir,
    centre: centre,
    radius: radius,
    inliers: inliers,
    valid: valid,
  );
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
/// [_seedsFromSamples]. Triangles that touch an excluded vertex (removed
/// outliers, detected pipes) contribute no sample — the same exclusion
/// before seeding the positions-only path applies, so a pipe's triangles
/// neither feed the bins nor tilt the bin means their samples share.
List<_Seed> _seedsFromHistogram(
  MeshData mesh,
  PlaneFitOptions o, {
  Uint8List? exclude,
}) {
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
  return _seedsFromSamples(
    _triangleNormalSamples(mesh, exclude: exclude),
    minCount,
    band,
    o,
  );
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
  PlaneFitOptions o, {
  Uint8List? exclude,
}) {
  final samples = _NormalSamples();
  for (var v = 0; v < normalLen.length; v++) {
    final len = normalLen[v];
    if (!(len > _normalLengthEpsilon)) continue;
    if (exclude != null && exclude[v] != 0) continue;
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
    offsets[t] = mx * pos[t * 3] + my * pos[t * 3 + 1] + mz * pos[t * 3 + 2];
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
  double band, {
  Uint8List? exclude,
}) {
  final samples = _NormalSamples();
  final planes = [
    for (final r in regions)
      (nx: r.normal.x, ny: r.normal.y, nz: r.normal.z, d: r.d),
  ];
  for (var v = 0; v < normalLen.length; v++) {
    if (claimed[v] != 0) continue;
    if (exclude != null && exclude[v] != 0) continue;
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
  /// Flat unboxed backing instead of growable [List<double]: each [add]
  /// boxed six doubles into heap boxes — profiled at 12–22% of the whole
  /// fit across the sample-based seeding stages on four synthetic scenes
  /// with channel normals, and under 2% on the same scenes positions-only.
  /// A Float64List holds the identical 64-bit values unboxed, and
  /// capacity doubling preserves the append order, so every indexed read
  /// sees the same sequence of the same values. [positions] and [normals]
  /// expose the live backing for the consumers' indexed walks; no consumer
  /// holds a reference across an [add] (both arrays are only read once
  /// building is done).
  Float64List _positions = Float64List(_normalSamplesInitialCapacity);
  Float64List _normals = Float64List(_normalSamplesInitialCapacity);
  int _n = 0;

  int get count => _n;
  Float64List get positions => _positions;
  Float64List get normals => _normals;

  void add(
    double px,
    double py,
    double pz,
    double nx,
    double ny,
    double nz,
  ) {
    if (_n * 3 + 3 > _positions.length) {
      final p = Float64List(_positions.length * 2);
      p.setRange(0, _positions.length, _positions);
      _positions = p;
      final q = Float64List(_normals.length * 2);
      q.setRange(0, _normals.length, _normals);
      _normals = q;
    }
    final i = _n * 3;
    _positions[i] = px;
    _positions[i + 1] = py;
    _positions[i + 2] = pz;
    _normals[i] = nx;
    _normals[i + 1] = ny;
    _normals[i + 2] = nz;
    _n++;
  }
}

/// One sample per triangle: the triangle's unit normal and centroid, in
/// triangle order (so histogram accumulation matches the previous
/// in-loop arithmetic bit for bit). Degenerate triangles are skipped, and
/// so are triangles that touch a vertex in [exclude] (removed outliers,
/// pipes — the indexed path's exclusion before seeding).
_NormalSamples _triangleNormalSamples(
  MeshData mesh, {
  Uint8List? exclude,
}) {
  final samples = _NormalSamples();
  final pos = mesh.positions;
  final idx = mesh.indices;
  final vc = mesh.vertexCount;
  for (var t = 0; t + 2 < idx.length; t += 3) {
    final a = idx[t], b = idx[t + 1], c = idx[t + 2];
    if (a >= vc || b >= vc || c >= vc) continue;
    if (exclude != null &&
        (exclude[a] != 0 || exclude[b] != 0 || exclude[c] != 0)) {
      continue;
    }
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
  // Per-sample signed offset (unit normal · position) and sample index per
  // bin, so each cluster can re-derive its OWN axis afterwards.
  final offsets = Float64List(sampleCount);
  final members = List<List<int>>.generate(binCount, (_) => <int>[]);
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
    offsets[t] = off;
    members[bin].add(t);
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
    // Bin-mean normal — the axis the offsets were planified against and
    // the fallback when a cluster is too small to carry its own.
    var bx = sum[bin * 4] / count;
    var by = sum[bin * 4 + 1] / count;
    var bz = sum[bin * 4 + 2] / count;
    final len = math.sqrt(bx * bx + by * by + bz * bz);
    if (!len.isFinite || len <= _seedNormalEpsilon) continue;
    bx /= len;
    by /= len;
    bz /= len;
    // Split the bin's signed offsets into surfaces: one noisy plane's own
    // spread stays within a couple of distance bands, distinct parallel
    // surfaces lie further apart. Ascending scan → deterministic clusters.
    final order = members[bin]
      ..sort((a, b) {
        final c = offsets[a].compareTo(offsets[b]);
        return c != 0 ? c : a.compareTo(b);
      });
    var start = 0;
    for (var i = 1; i <= order.length; i++) {
      if (i < order.length &&
          offsets[order[i]] - offsets[order[i - 1]] <= gap) {
        continue;
      }
      final clusterCount = i - start;
      if (clusterCount >= minCount && kept.length < _maxHistogramSeeds) {
        // Seed from the CLUSTER's own samples, not the bin mean: a bin
        // gathers every similarly-tilted surface, and a flat floor that
        // shares its bin with a drift-tilted ground inherited the ground's
        // tilt (1.6° on the measured deep-wide scene) — over a 22 m floor
        // that tilts the seed's offsets by ±0.31 m and the band keeps only
        // the central stripe (28% coverage). The cluster's mean normal is
        // the surface's own axis, its offsets measured against it read the
        // surface's true plane.
        var cx = 0.0, cy = 0.0, cz = 0.0;
        for (var k = start; k < i; k++) {
          final t = order[k];
          cx += nrm[t * 3];
          cy += nrm[t * 3 + 1];
          cz += nrm[t * 3 + 2];
        }
        var nx = bx, ny = by, nz = bz;
        final clen = math.sqrt(cx * cx + cy * cy + cz * cz);
        if (clen.isFinite && clen > _seedNormalEpsilon) {
          nx = cx / clen;
          ny = cy / clen;
          nz = cz / clen;
        }
        var d = 0.0;
        for (var k = start; k < i; k++) {
          final t = order[k];
          d += nx * pos[t * 3] + ny * pos[t * 3 + 1] + nz * pos[t * 3 + 2];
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
    final gap = (seed.normal.x * c.x +
            seed.normal.y * c.y +
            seed.normal.z * c.z -
            seed.d) -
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
///
/// Feature points ([featureMask] != null, [featureBand] > 0) grow with the
/// WIDER [featureBand] — tracked points are sparse and outlier-filtered, so
/// they are trusted at twice the mesh's band — and always skip the normal
/// gate (their normals are unknown by construction).
List<int> _assignOwner(
  List<_Seed> seeds,
  Float32List positions,
  Float32List normals,
  Float64List normalLen,
  double band,
  PlaneFitOptions o, {
  Uint8List? blocked,
  Uint8List? featureMask,
  double featureBand = 0,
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
    final isFeature =
        featureMask != null && featureBand > 0 && featureMask[v] != 0;
    final vBand = isFeature ? featureBand : band;
    // Feature points carry no normal — the gate cannot apply to them.
    final testNormal = !isFeature && vl > _normalLengthEpsilon;
    var best = -1;
    var bestAbs = double.infinity;
    for (var s = 0; s < seeds.length; s++) {
      final n = seeds[s].normal;
      final sd = n.x * px + n.y * py + n.z * pz - seeds[s].d;
      final a = sd.abs();
      if (a > vBand) continue;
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
  Uint8List? featureMask,
  double featureBand = 0,
}) {
  for (var i = 0; i < _maxGrowRefineIterations; i++) {
    final planeSnapshot = [
      for (final s in seeds) (normal: Vector3.copy(s.normal), d: s.d),
    ];
    final moved = _refineSeeds(
      seeds,
      owner,
      positions,
      o,
      featureMask: featureMask,
    );
    final regrown = _assignOwner(
      seeds,
      positions,
      normals,
      normalLen,
      band,
      o,
      blocked: blocked,
      featureMask: featureMask,
      featureBand: featureBand,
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
  // Boundary polish: the nearest-seed rule hands a vertex that lies on
  // TWO seed planes (the shared edge of two meeting surfaces) to whichever
  // seed is nearer by float noise, and the loop above must not re-open
  // that choice — moving it would shrink one region and trip the
  // anti-shrink guard, freezing a boundary that runs one column INSIDE
  // the neighbour surface (measured on the folded-10° wall pair: the
  // shared column joined the flat wall, the drifted wall's outline began
  // 0.05 m in, and the duplicate-wall merge's outline-AABB gate failed by
  // one grid step). One deterministic pass after the loop settles: a
  // vertex whose two best seed distances agree within
  // [_assignTieBandFraction] of the band joins the seed whose axis its
  // own normal agrees with — the surface it actually lies on. Feature
  // points and normal-less vertices keep the nearest rule; blocked
  // vertices are never touched.
  return _polishTieBoundary(
    owner,
    seeds,
    positions,
    normals,
    normalLen,
    band,
    o,
    blocked: blocked,
    featureMask: featureMask,
    featureBand: featureBand,
  );
}

/// The one-pass boundary tie resolution behind [_growRefineLoop]'s final
/// polish: for each assignable vertex, among the seeds that pass the band
/// and normal gates, those within `band · [_assignTieBandFraction]` of the
/// nearest are one tie; the vertex joins the tie member with the highest
/// sign-invariant axis agreement. With a single candidate the vertex keeps
/// the plain nearest-seed result, so the pass only ever moves shared-edge
/// vertices — never bulk-reattaches a region.
List<int> _polishTieBoundary(
  List<int> owner,
  List<_Seed> seeds,
  Float32List positions,
  Float32List normals,
  Float64List normalLen,
  double band,
  PlaneFitOptions o, {
  Uint8List? blocked,
  Uint8List? featureMask,
  double featureBand = 0,
}) {
  if (seeds.length < 2) return owner;
  final tie = band * _assignTieBandFraction;
  final vertexCount = normalLen.length;
  for (var v = 0; v < vertexCount; v++) {
    if (blocked != null && blocked[v] != 0) continue;
    // Polish belongs to REGION MEMBERS only: an unassigned vertex (owner
    // −1) sits outside every band by decision of the nearest-seed rule,
    // and assigning it here would silently bulk-attach strays to
    // whichever seed sorts first (measured on the patch-on-floor scene:
    // 169 band-less vertices joined the floor region this way, dissolved
    // the duplicate level, and the demotion rule had nothing left to
    // demote).
    final current = owner[v];
    if (current < 0 || current >= seeds.length) continue;
    final isFeature =
        featureMask != null && featureBand > 0 && featureMask[v] != 0;
    final vl = normalLen[v];
    if (isFeature || vl <= _normalLengthEpsilon) continue;
    final px = positions[v * 3];
    final py = positions[v * 3 + 1];
    final pz = positions[v * 3 + 2];
    final vx = normals[v * 3];
    final vy = normals[v * 3 + 1];
    final vz = normals[v * 3 + 2];
    var nearest = double.infinity;
    for (var s = 0; s < seeds.length; s++) {
      final n = seeds[s].normal;
      final a = (n.x * px + n.y * py + n.z * pz - seeds[s].d).abs();
      if (a > band) continue;
      final dot = ((vx * n.x + vy * n.y + vz * n.z) / vl).abs();
      if (dot < o.normalDotThreshold) continue;
      if (a < nearest) nearest = a;
    }
    // No candidate reached: keep the assignment untouched.
    if (nearest.isInfinite) continue;
    // The incumbent seed wins every tie it can still reach: only a tie
    // member with a STRICTLY higher axis agreement takes the vertex. Two
    // coplanar seeds — a small patch resting on a floor, or the twin
    // seeds a noisy plane refines into — tie at dot ≈ 1 everywhere, and
    // float dust must not arbitrate between them.
    var bestSeed = current;
    var bestDot = -1.0;
    final ownN = seeds[current].normal;
    final ownA =
        (ownN.x * px + ownN.y * py + ownN.z * pz - seeds[current].d).abs();
    if (ownA <= nearest + tie) {
      bestDot = ((vx * ownN.x + vy * ownN.y + vz * ownN.z) / vl).abs();
    } else {
      bestSeed = -1;
    }
    for (var s = 0; s < seeds.length; s++) {
      if (s == bestSeed) continue;
      final n = seeds[s].normal;
      final a = (n.x * px + n.y * py + n.z * pz - seeds[s].d).abs();
      // The tie window never widens the band: with the nearest candidate
      // close to the band's edge, nearest + tie can exceed the band by up
      // to `tie` — a seed outside every seed's reach must not take the
      // vertex through the tie window.
      if (a > nearest + tie || a > band) continue;
      final dot = ((vx * n.x + vy * n.y + vz * n.z) / vl).abs();
      if (dot < o.normalDotThreshold) continue;
      if (dot > bestDot + _assignTieAxisMargin) {
        bestDot = dot;
        bestSeed = s;
      }
    }
    if (bestSeed >= 0 && bestSeed != owner[v]) owner[v] = bestSeed;
  }
  return owner;
}

/// A seed whose first region is too small gets wider bands before it is
/// given up on: grow at 2×, then 3× the distance band (refining between),
/// then tighten back through the normal grow/refine loop at the base band.
/// The widened passes may only claim points no surviving region holds
/// ([claimed]). Returns the tightened region, or null when no attempt
/// clears the region support ([_regionSupportOk] — feature points count
/// double but the region must still hold mesh points) — the caller then
/// drops the seed without claiming anything.
List<int>? _growWeakSeed({
  required _Seed seed,
  required Float32List positions,
  required Float32List normals,
  required Float64List normalLen,
  required double band,
  required PlaneFitOptions o,
  required Uint8List claimed,
  Uint8List? featureMask,
  double featureBand = 0,
  int meshPointCount = 0,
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
      featureMask: featureMask,
      featureBand: featureBand,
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
      featureMask: featureMask,
      featureBand: featureBand,
    );
    verts = [
      for (var v = 0; v < wide.length; v++)
        if (wide[v] >= 0) v,
    ];
    if (_regionSupportOk(verts, featureMask, meshPointCount, o)) break;
  }
  if (!_regionSupportOk(verts, featureMask, meshPointCount, o)) return null;

  // Tighten: the wide band may have swept up points the base band rejects.
  var tight = _assignOwner(
    [seed],
    positions,
    normals,
    normalLen,
    band,
    o,
    blocked: claimed,
    featureMask: featureMask,
    featureBand: featureBand,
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
    featureMask: featureMask,
    featureBand: featureBand,
  );
  final tightened = [
    for (var v = 0; v < tight.length; v++)
      if (tight[v] >= 0) v,
  ];
  if (!_regionSupportOk(tightened, featureMask, meshPointCount, o)) return null;
  return tightened;
}

/// Weighted least-squares refinement of every seed that has a region; the
/// refined normal keeps the seed's orientation. Returns whether any seed's
/// plane actually changed (the same region refits to the same plane, so a
/// second pass over a stable region reports false) — callers re-grow against
/// the refined planes afterwards. Feature points ([featureMask]) carry
/// weight [_featureRefineWeight]; every mesh vertex stays at 1.
bool _refineSeeds(
  List<_Seed> seeds,
  List<int> owner,
  Float32List positions,
  PlaneFitOptions o, {
  Uint8List? featureMask,
}) {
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
    Float32List? weights;
    if (featureMask != null) {
      weights = Float32List(vertexCount);
      for (var v = 0; v < vertexCount; v++) {
        weights[v] = featureMask[v] != 0 ? _featureRefineWeight : 1.0;
      }
    }
    final (:normal, :centroid) =
        weightedPlaneFit(positions, verts, weights: weights);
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

/// One surviving region's object data, held mutable long enough for the
/// surface-level consistency pass to change its class before the immutable
/// [PrimitiveObject]s are built.
class _ObjectDraft {
  _ObjectDraft({
    required this.region,
    required this.cls,
    required this.confidence,
    required this.meshInliers,
    required this.inlierRatio,
    required this.extentCovered,
    required this.ripple,
  });

  final _Region region;
  VectorClass cls;
  double confidence;
  final int meshInliers;
  final double inlierRatio;
  final double extentCovered;
  final ({double period, double amplitude})? ripple;
}

/// The classing rule, extracted verbatim from the object loop so callers
/// (the loop and the merge-time gates) read one definition. Geometry only,
/// road only by explicit user tag. Tilt is measured against the mesh's
/// height range: a near-horizontal plane is GROUND below the mesh's
/// mid-height and CEILING at or above it (the normal may point either way —
/// the axis test already accepts both signs). Ground and ceiling carry
/// their own drift tolerances — the real ceiling-pointed room scan tilted
/// its ceiling up to ~20° off horizontal. Beyond those, a plane within
/// [PlaneFitOptions.wallMaxTiltDeg] of vertical is a wall (sheet-pile gate
/// inside), and a plane within [PlaneFitOptions.wallMaxDriftTiltDeg] of
/// vertical whose centroid lies between the lower and upper quarters of the
/// height range — neither a floor nor a ceiling candidate — is drift-tilted
/// wall. THEN, only when every exact tilt rule failed, the HEIGHT BANDS
/// finish what drift started (the real recording's ceiling fragments bent
/// 26–36° from horizontal): top band → ceiling, bottom band → ground,
/// middle band → wall within the band tilt tolerances. Anything still
/// unclassed — a near-horizontal middle-band surface (a table top: it
/// fails every band's position test) or a plane steeper than every band's
/// tilt gate — stays unclassified.
({VectorClass cls, ({double period, double amplitude})? ripple})
    _classifyRegion(
  _Region r, {
  required Float32List positions,
  required PlaneFitOptions o,
  required double midHeight,
  required double lowerQuarter,
  required double upperQuarter,
  required double groundBandTopY,
  required double ceilingBandBottomY,
  required bool isRoad,
  bool skipRipple = false,
}) {
  final thetaDeg = _deg(math.asin(r.normal.y.abs().clamp(0.0, 1.0)));
  if (isRoad) {
    return (cls: VectorClass.road, ripple: null);
  } else if (thetaDeg >= 90.0 - o.groundMaxTiltDeg &&
      r.centroid.y < midHeight) {
    return (cls: VectorClass.ground, ripple: null);
  } else if (thetaDeg >= 90.0 - o.ceilingMaxTiltDeg &&
      r.centroid.y >= midHeight) {
    return (cls: VectorClass.ceiling, ripple: null);
  } else if (thetaDeg <= o.wallMaxTiltDeg) {
    final minExtent = math.min(r.uExtent, r.vExtent);
    final maxExtent = math.max(r.uExtent, r.vExtent);
    final aspect =
        minExtent > _minOutlineRectAreaM2 ? maxExtent / minExtent : 0.0;
    // The long in-plane axis is the wall's length; the ripple pattern is
    // searched along the in-plane direction perpendicular to it.
    final tRipple = r.uExtent >= r.vExtent ? r.t2 : r.t1;
    final ripple = skipRipple
        ? null
        : _measureRipple(
            positions: positions,
            verts: r.verts,
            centroid: r.centroid,
            tRipple: tRipple,
            normal: r.normal,
            d: r.d,
            options: o,
          );
    final isSheetPile = aspect >= o.sheetPileMinAspectRatio &&
        r.polygonArea >= o.sheetPileMinAreaM2 &&
        ripple != null;
    return (
      cls: isSheetPile ? VectorClass.sheetPile : VectorClass.wall,
      ripple: ripple,
    );
  } else if (thetaDeg <= o.wallMaxDriftTiltDeg &&
      r.centroid.y >= lowerQuarter &&
      r.centroid.y <= upperQuarter) {
    // Drift-tilted wall: off the strict vertical band, but the centroid
    // sits between the height range's lower and upper quarters — neither
    // a floor nor a ceiling candidate can land there. No ripple search:
    // this is a classing tolerance, not a corrugation measurement.
    return (cls: VectorClass.wall, ripple: null);
  } else if (r.centroid.y >= ceilingBandBottomY &&
      thetaDeg >= 90.0 - PlaneFitOptions.ceilingMaxBandTiltDeg) {
    // Height-band ceiling: the exact tilt rules passed this fragment by
    // (drift bent the real recording's ceiling 26–36° from horizontal),
    // but the centroid sits in the top band of the mesh's height range
    // and the plane is still within
    // [PlaneFitOptions.ceilingMaxBandTiltDeg] of horizontal — a ceiling
    // is the room's TOP surface even where it slopes (sloped ceilings,
    // vaults). No ripple search: a classing tolerance, not a corrugation
    // measurement.
    return (cls: VectorClass.ceiling, ripple: null);
  } else if (r.centroid.y <= groundBandTopY &&
      thetaDeg >= 90.0 - PlaneFitOptions.groundMaxBandTiltDeg) {
    // Height-band ground: the mirror rule — the room's BOTTOM surface,
    // even where it slopes. Deliberately tighter tilt than the ceiling
    // band: floors slope less, and a steeper low surface is a ramp or
    // pit wall, which stays unclassified unless the wall band takes it.
    return (cls: VectorClass.ground, ripple: null);
  } else if (r.centroid.y > groundBandTopY &&
      r.centroid.y < ceilingBandBottomY &&
      thetaDeg <= PlaneFitOptions.wallMaxBandTiltDeg) {
    // Height-band wall: a centroid in the MIDDLE band — above the ground
    // band, below the ceiling band — cannot be a floor or a ceiling (a
    // near-horizontal surface there, e.g. a table top, fails both bands'
    // position tests and stays unclassified); within
    // [PlaneFitOptions.wallMaxBandTiltDeg] of vertical it is a drift-
    // bent wall.
    return (cls: VectorClass.wall, ripple: null);
  }
  return (cls: VectorClass.unclassifiedPlane, ripple: null);
}

/// Whether [r] classes wall by the EXACT tilt rules — the cheap
/// ripple-free check the duplicate-wall merge gates on (a sheet-pile
/// candidate is a wall for merging purposes; the confidence degrade does
/// not apply pre-object).
bool _isWallCandidateForMerge(
  _Region r,
  PlaneFitOptions o,
  double lowerQuarter,
  double upperQuarter,
) {
  final thetaDeg = _deg(math.asin(r.normal.y.abs().clamp(0.0, 1.0)));
  if (thetaDeg <= o.wallMaxTiltDeg) return true;
  return thetaDeg <= o.wallMaxDriftTiltDeg &&
      r.centroid.y >= lowerQuarter &&
      r.centroid.y <= upperQuarter;
}

/// Surface-level consistency: one room has ONE floor and ONE ceiling. When
/// several same-class surfaces sit more than [surfaceLevelStepMeters] apart
/// in height, they cannot be one walking surface — on the real Room_2 scan
/// drift re-fitted the floor twice (one phantom 0.55 m BELOW the real
/// floor, one 0.97 m above it). The BEST-MEASURED member (most inliers;
/// ties to the lowest ground / highest ceiling centroid) keeps its class —
/// NOT simply the lowest/highest: on Room_2 the literal lowest "ground" was
/// an 866-point phantom and the literal keep would have demoted the real
/// 6,494-point floor. The others are demoted to `unclassifiedPlane` — kept
/// on the map, never deleted — and the count is reported as
/// [PlaneFitResult.inconsistentSurfaces]. Returns how many were demoted.
///
/// A second, narrower rule for the case the step above cannot see: a small
/// same-class surface lying INSIDE the keeper's footprint, under one step
/// from the keeper's plane ([surfacePatchMaxInlierShare] of its inliers or
/// fewer) is a patch on the floor, not a level beside it, and is demoted the
/// same way. The points are read from [positions]; [voxel] is the edge
/// tolerance of the footprint test.
int _demoteInconsistentSurfaces(
  List<_ObjectDraft> drafts,
  Float32List positions,
  double voxel,
) {
  var demoted = 0;
  void demoteToUnclassified(_ObjectDraft d) {
    d.cls = VectorClass.unclassifiedPlane;
    demoted++;
  }

  void arbitrate(VectorClass cls, bool keepHighest) {
    final members = [
      for (final d in drafts)
        if (d.cls == cls) d,
    ];
    if (members.length < 2) return;
    var keeper = members[0];
    for (final m in members.skip(1)) {
      if (m.meshInliers != keeper.meshInliers) {
        if (m.meshInliers > keeper.meshInliers) keeper = m;
      } else if (keepHighest
          ? m.region.centroid.y > keeper.region.centroid.y
          : m.region.centroid.y < keeper.region.centroid.y) {
        keeper = m;
      }
    }
    for (final m in members) {
      if (identical(m, keeper)) continue;
      if ((m.region.centroid.y - keeper.region.centroid.y).abs() >
          surfaceLevelStepMeters) {
        demoteToUnclassified(m);
        continue;
      }
      // Under the step: a level of its own unless it is a small patch on
      // the keeper's surface. Its plane must be near the keeper's plane
      // (angle and distance; a tilted patch rides one edge on the floor)
      // and its points must lie within the keeper's footprint.
      if (m.meshInliers > keeper.meshInliers * surfacePatchMaxInlierShare) {
        continue;
      }
      final planeGap = _planeDistanceOf(keeper.region, m.region.centroid);
      if (planeGap >= surfaceLevelStepMeters) continue;
      final cosPatch = math.cos(surfacePatchMaxAngleDeg * math.pi / 180.0);
      if (m.region.normal.dot(keeper.region.normal).abs() < cosPatch) {
        continue;
      }
      if (!_liesWithinFootprint(m.region, keeper.region, positions, voxel)) {
        continue;
      }
      demoteToUnclassified(m);
    }
  }

  arbitrate(VectorClass.ground, false);
  arbitrate(VectorClass.ceiling, true);
  return demoted;
}

/// Distance of [p] from the plane of [r] (the file-wide n·p − d convention).
double _planeDistanceOf(_Region r, Vector3 p) =>
    (r.normal.x * p.x + r.normal.y * p.y + r.normal.z * p.z - r.d).abs();

/// Whether at least [surfacePatchInsideFraction] of [patch]'s points lie
/// inside the rectangle of [surface]'s outline in [surface]'s own plane
/// axes, each edge widened by [voxel]. Falls back to the outline vertices
/// when the patch carries no vertex list. Reads only geometry: the patch's
/// rectangle in its own tilted axes is not used (a tilted patch measures
/// larger than its true footprint).
bool _liesWithinFootprint(
  _Region patch,
  _Region surface,
  Float32List positions,
  double voxel,
) {
  final ids = patch.verts.isNotEmpty ? patch.verts : const <int>[];
  if (ids.isEmpty && patch.outline.isEmpty) return false;
  var inside = 0;
  var total = 0;
  final uMin = surface.uMin - voxel,
      uMax = surface.uMax + voxel,
      vMin = surface.vMin - voxel,
      vMax = surface.vMax + voxel;
  final t1 = surface.t1, t2 = surface.t2, c = surface.centroid;
  void count(double x, double y, double z) {
    final dx = x - c.x, dy = y - c.y, dz = z - c.z;
    final u = dx * t1.x + dy * t1.y + dz * t1.z;
    final v = dx * t2.x + dy * t2.y + dz * t2.z;
    total++;
    if (u >= uMin && u <= uMax && v >= vMin && v <= vMax) inside++;
  }

  for (final i in ids) {
    final k = i * 3;
    if (k + 2 >= positions.length) return false;
    count(positions[k], positions[k + 1], positions[k + 2]);
  }
  if (total == 0) {
    for (final p in patch.outline) {
      count(p.x, p.y, p.z);
    }
  }
  return total > 0 && inside / total >= surfacePatchInsideFraction;
}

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
    this.offsetLo = 0,
    this.offsetHi = 0,
    this.thickMerge = false,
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

  /// Extreme MEMBER-plane offsets along [normal], relative to [d]: 0, 0 for
  /// a single-plane region; after a thick-wall merge the extreme planes of
  /// BOTH members, re-projected onto the merged plane's normal. A single
  /// merged object reporting [PrimitiveObject.thicknessMeters] reads its
  /// thickness from this span.
  final double offsetLo;
  final double offsetHi;

  /// True when this region was united with a member through the THICK-WALL
  /// rule (directly, or a later merge inherited it) — the gate for
  /// reporting [PrimitiveObject.thicknessMeters], so a coplanar merge's
  /// tilt spread is never reported as a wall's thickness.
  final bool thickMerge;

  double get thicknessMeters => offsetHi - offsetLo;

  double get uExtent => uMax - uMin;
  double get vExtent => vMax - vMin;
}

/// Inlier centroid, plane basis, convex-hull outline (simplified to at most
/// 16 vertices), extents, polygon area and RMS residual for one region.
/// Returns null only when the region is too small to measure.
/// [offsetLo]/[offsetHi] carry a merge's extreme member-plane offsets (see
/// [_Region]); fresh regions start with none.
_Region? _buildRegion({
  required int seedIndex,
  required int detectedIndex,
  required List<int> verts,
  required Float32List positions,
  required Vector3 normal,
  required double d,
  required double band,
  PlaneFitOptions? options,
  double offsetLo = 0,
  double offsetHi = 0,
  bool thickMerge = false,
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

  // Rectilinear wall outline: for a near-vertical wall the convex hull
  // cuts an L/T-shaped footprint's notch diagonally (the hull claims
  // empty space). Try the orthogonal-step trace first; keep the hull
  // whenever the trace is not clearly supported (the criterion is stated
  // on [_rectilinearWallOutline]) — a wrong outline is worse than a hull.
  final thetaDeg = _deg(math.asin(normal.y.abs().clamp(0.0, 1.0)));
  List<(double, double)>? rect;
  if (options != null &&
      thetaDeg <= options.wallMaxDriftTiltDeg &&
      count >= 3 * wallOutlineMinCells) {
    rect = _rectilinearWallOutline(
      us: us,
      vs: vs,
      uMin: uMin,
      uMax: uMax,
      vMin: vMin,
      vMax: vMax,
      hullArea: _loopArea(loop, us, vs),
    );
  }
  final List<Vector3> outline;
  final double polygonArea;
  if (rect != null) {
    outline = <Vector3>[
      for (final (u, v) in rect)
        Vector3(
          cx + u * t1.x + v * t2.x,
          cy + u * t1.y + v * t2.y,
          cz + u * t1.z + v * t2.z,
        ),
    ];
    polygonArea = _polyAreaUV(rect);
  } else {
    outline = <Vector3>[
      for (final k in loop)
        Vector3(
          cx + us[k] * t1.x + vs[k] * t2.x,
          cy + us[k] * t1.y + vs[k] * t2.y,
          cz + us[k] * t1.z + vs[k] * t2.z,
        ),
    ];
    polygonArea = _loopArea(loop, us, vs);
  }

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
    polygonArea: polygonArea,
    nExtent: sMax - sMin,
    rms: math.sqrt(sumSq / count),
    offsetLo: offsetLo,
    offsetHi: offsetHi,
    thickMerge: thickMerge,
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
        xs[b],
        ys[b],
        xs[prev],
        ys[prev],
        xs[next],
        ys[next],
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

// ── rectilinear wall outline ─────────────────────────────────────────────────

/// An orthogonal-step (rectilinear) outline for a wall's inlier footprint,
/// or null when the step shape is NOT clearly supported and the convex
/// hull must stay — a wrong outline is worse than a hull.
///
/// The algorithm bins the wall-plane points (u, v) into a grid of
/// [wallOutlineCellMeters] cells, marks occupied cells, drops isolated
/// cells (single-cell noise spurs), fills ENCLOSED holes (a doorway fully
/// inside the footprint cannot be cut keyhole-style; the hull covers it
/// the same way, so no worse — a doorway that opens through the boundary
/// stays a notch), keeps the largest 4-connected component, traces the
/// component's boundary as an axis-aligned polygon (crack following,
/// interior on the left → counter-clockwise), and simplifies it by merging
/// collinear runs and straightening jogs of up to one cell (endpoints snap
/// onto the longer neighbouring edge's line, so every edge stays
/// axis-aligned).
///
/// The trace REPLACES the hull only when all of these hold (the criterion):
///   • the footprint is not fragmented — one component holds at least
///     [wallOutlineMajorityFraction] of the occupied cells and at least
///     [wallOutlineMinCells] of them (a patchwork has no single step
///     shape);
///   • the simplified polygon keeps at most [_maxOutlineVertices] vertices
///     (a diagonal wall renders as an unresolvable staircase — hull);
///   • the polygon cuts at least [wallOutlineMinNotchFraction] of the
///     hull's area away — otherwise the footprint is convex enough that
///     the hull IS the tight outline (a rectangle traces to the hull);
///   • the polygon's area stays within 10% above the hull's (sanity — the
///     trace may not claim materially more than the hull);
///   • all but [wallOutlineMaxOutsideFraction] of the points lie inside
///     the polygon or within 1.5 cells of it (the trace must not abandon
///     the points it outlines).
/// Any failure → null → the caller keeps the hull.

List<(double, double)>? _rectilinearWallOutline({
  required List<double> us,
  required List<double> vs,
  required double uMin,
  required double uMax,
  required double vMin,
  required double vMax,
  required double hullArea,
}) {
  final uExtent = uMax - uMin;
  final vExtent = vMax - vMin;
  if (!(uExtent > 0) || !(vExtent > 0)) return null;
  var cols = (uExtent / wallOutlineCellMeters).round();
  var rows = (vExtent / wallOutlineCellMeters).round();
  if (cols < 1) cols = 1;
  if (cols > 400) cols = 400;
  if (rows < 1) rows = 1;
  if (rows > 400) rows = 400;
  if (cols * rows < wallOutlineMinCells) return null;
  final cellU = uExtent / cols;
  final cellV = vExtent / rows;

  // Occupancy: the grid spans the points' bounds exactly, so the traced
  // min/max sides land on the measured extents.
  final occupied = List<bool>.filled(cols * rows, false);
  for (var k = 0; k < us.length; k++) {
    var i = ((us[k] - uMin) / cellU).floor();
    var j = ((vs[k] - vMin) / cellV).floor();
    if (i < 0) i = 0;
    if (i >= cols) i = cols - 1;
    if (j < 0) j = 0;
    if (j >= rows) j = rows - 1;
    occupied[j * cols + i] = true;
  }
  var total = 0;
  for (final o in occupied) {
    if (o) total++;
  }
  if (total < wallOutlineMinCells) {
    return null;
  }

  // Drop isolated cells: a single occupied cell with no occupied
  // 4-neighbour is a noise spur, not wall surface.
  final cleaned = List<bool>.filled(cols * rows, false);
  for (var j = 0; j < rows; j++) {
    for (var i = 0; i < cols; i++) {
      final k = j * cols + i;
      if (!occupied[k]) continue;
      final anyNeighbour = (i > 0 && occupied[k - 1]) ||
          (i + 1 < cols && occupied[k + 1]) ||
          (j > 0 && occupied[k - cols]) ||
          (j + 1 < rows && occupied[k + cols]);
      if (anyNeighbour) cleaned[k] = true;
    }
  }

  // Fill ENCLOSED holes: flood-fill the empty cells from the grid border;
  // unreachable empties are holes inside the footprint and are covered.
  final outside = List<bool>.filled(cols * rows, false);
  final stack = <int>[];
  void seedEmpty(int i, int j) {
    final k = j * cols + i;
    if (!cleaned[k] && !outside[k]) {
      outside[k] = true;
      stack.add(k);
    }
  }

  for (var i = 0; i < cols; i++) {
    seedEmpty(i, 0);
    seedEmpty(i, rows - 1);
  }
  for (var j = 0; j < rows; j++) {
    seedEmpty(0, j);
    seedEmpty(cols - 1, j);
  }
  while (stack.isNotEmpty) {
    final k = stack.removeLast();
    final i = k % cols;
    final j = k ~/ cols;
    if (i > 0) seedEmpty(i - 1, j);
    if (i + 1 < cols) seedEmpty(i + 1, j);
    if (j > 0) seedEmpty(i, j - 1);
    if (j + 1 < rows) seedEmpty(i, j + 1);
  }
  final mask = List<bool>.filled(cols * rows, false);
  var filled = 0;
  for (var k = 0; k < mask.length; k++) {
    if (cleaned[k] || !outside[k]) {
      mask[k] = true;
      filled++;
    }
  }
  if (filled < wallOutlineMinCells) {
    return null;
  }

  // Largest 4-connected component; a fragmented remainder means the
  // footprint has no single supported step shape → hull.
  final comp = List<int>.filled(cols * rows, -1);
  var best = -1;
  var bestSize = 0;
  var compCount = 0;
  for (var k0 = 0; k0 < mask.length; k0++) {
    if (!mask[k0] || comp[k0] >= 0) continue;
    final id = compCount++;
    var size = 0;
    final queue = <int>[k0];
    comp[k0] = id;
    while (queue.isNotEmpty) {
      final k = queue.removeLast();
      size++;
      final i = k % cols;
      final j = k ~/ cols;
      void visit(int ni, int nj) {
        if (ni < 0 || ni >= cols || nj < 0 || nj >= rows) return;
        final nk = nj * cols + ni;
        if (mask[nk] && comp[nk] < 0) {
          comp[nk] = id;
          queue.add(nk);
        }
      }

      visit(i - 1, j);
      visit(i + 1, j);
      visit(i, j - 1);
      visit(i, j + 1);
    }
    if (size > bestSize) {
      bestSize = size;
      best = id;
    }
  }
  if (best < 0 || bestSize < wallOutlineMinCells) {
    return null;
  }
  if (bestSize < wallOutlineMajorityFraction * filled) {
    return null;
  }
  final inBest = List<bool>.filled(cols * rows, false);
  for (var k = 0; k < mask.length; k++) {
    if (mask[k] && comp[k] == best) inBest[k] = true;
  }

  // Directed boundary edges of the component: interior on the LEFT of
  // travel, so the traced loop is counter-clockwise in (u, v).
  final edges = <int, List<int>>{}; // corner key → leaving directions
  // Direction code: (di + 1) * 3 + (dj + 1) — multiplier 3 because each
  // axis spans three values; a multiplier of 2 made codes collide and the
  // walk step diagonally off the grid.
  void addEdge(int ci, int cj, int di, int dj) {
    final key = ci * (rows + 1) + cj;
    final dk = (di + 1) * 3 + (dj + 1);
    final bucket = edges.putIfAbsent(key, () => <int>[]);
    if (!bucket.contains(dk)) bucket.add(dk);
  }

  for (var j = 0; j < rows; j++) {
    for (var i = 0; i < cols; i++) {
      if (!inBest[j * cols + i]) continue;
      final up = j + 1 >= rows || !inBest[(j + 1) * cols + i];
      final down = j - 1 < 0 || !inBest[(j - 1) * cols + i];
      final left = i - 1 < 0 || !inBest[j * cols + i - 1];
      final right = i + 1 >= cols || !inBest[j * cols + i + 1];
      if (up) addEdge(i + 1, j + 1, -1, 0); // top side: travel −u
      if (down) addEdge(i, j, 1, 0); // bottom side: travel +u
      if (right) addEdge(i + 1, j, 0, 1); // right side: travel +v
      if (left) addEdge(i, j + 1, 0, -1); // left side: travel −v
    }
  }
  if (edges.isEmpty) {
    return null;
  }

  // Walk the boundary loop, preferring the RIGHT turn — with the interior
  // on the left this hugs the boundary consistently (also across a pinch
  // vertex, where the footprint diagonal-touches itself).
  final startCorner = edges.keys.reduce((a, b) => a < b ? a : b);
  final startDirs = edges[startCorner]!..sort();
  var d = startDirs.first;
  final startDir = d;
  var ci = startCorner ~/ (rows + 1);
  var cj = startCorner % (rows + 1);
  final visited = <(int, int, int)>[]; // (cornerI, cornerJ, leavingDir)
  var closed = false;
  var guard = 4 * cols * rows + 8;
  while (guard-- > 0) {
    visited.add((ci, cj, d));
    final key = ci * (rows + 1) + cj;
    final bucket = edges[key]!;
    bucket.remove(d);
    if (bucket.isEmpty) edges.remove(key);
    final di = d ~/ 3 - 1;
    final dj = d % 3 - 1;
    ci += di;
    cj += dj;
    final backAtStart = ci * (rows + 1) + cj == startCorner;
    int? next;
    for (final cand in [(dj, -di), (di, dj), (-dj, di)]) {
      final nk = (cand.$1 + 1) * 3 + (cand.$2 + 1);
      final b = edges[ci * (rows + 1) + cj];
      if (b != null && b.contains(nk)) {
        next = nk;
        break;
      }
    }
    if (next == null && backAtStart) {
      // The starting edge was consumed on departure, so the map lookup
      // above cannot see it — the loop closes when the walk is back at
      // the start corner and the start direction is a legal continuation
      // (right, straight or left turn) of the arrival direction.
      for (final cand in [(dj, -di), (di, dj), (-dj, di)]) {
        if ((cand.$1 + 1) * 3 + (cand.$2 + 1) == startDir) {
          next = startDir;
          break;
        }
      }
    }
    if (next == null) break;
    if (backAtStart && next == startDir) {
      closed = true;
      break;
    }
    d = next;
  }
  if (!closed || guard <= 0) {
    return null;
  }

  // Turning points only: a vertex stays where the direction changes.
  final poly = <(double, double)>[];
  final n = visited.length;
  for (var i = 0; i < n; i++) {
    final cur = visited[i];
    final prevD = visited[(i + n - 1) % n].$3;
    if (prevD == cur.$3) continue; // straight through
    poly.add((uMin + cur.$1 * cellU, vMin + cur.$2 * cellV));
  }
  if (poly.length < 4) {
    return null;
  }

  // Simplify: straighten jogs of up to one cell while keeping every edge
  // axis-aligned.
  final simplified = _simplifyRectilinear(poly, math.max(cellU, cellV));
  if (simplified == null || simplified.length < 4) {
    return null;
  }
  if (simplified.length > _maxOutlineVertices) {
    return null;
  }

  // Validation: the trace must be clearly supported, never worse.
  final area = _polyAreaUV(simplified);
  if (area <= _minOutlineRectAreaM2) {
    return null;
  }
  if (area > hullArea * 1.10) {
    return null;
  } // sanity: not beyond the hull
  if (area > hullArea * (1.0 - wallOutlineMinNotchFraction)) {
    {
      return null;
    } // no genuine notch: the hull is already the tight outline
  }
  var outsidePoints = 0;
  final grace = 1.5 * math.max(cellU, cellV);
  for (var k = 0; k < us.length; k++) {
    if (_insideOrNearPolygon(simplified, us[k], vs[k], grace)) continue;
    outsidePoints++;
  }
  if (outsidePoints > wallOutlineMaxOutsideFraction * us.length) {
    return null;
  }
  return simplified;
}

/// Unit axis direction of the step [a]→[b]: (±1, 0) / (0, ±1), or null when
/// the step is not axis-aligned (within 1e-6) or has zero length.
(int, int)? _axisDir((double, double) a, (double, double) b) {
  final du = a.$1 - b.$1;
  final dv = a.$2 - b.$2;
  const eps = 1e-6;
  if (du.abs() <= eps && dv.abs() <= eps) return null; // zero length
  if (du.abs() <= eps) return (0, dv > 0 ? 1 : -1);
  if (dv.abs() <= eps) return (du > 0 ? 1 : -1, 0);
  return null; // diagonal edge — not a rectilinear polygon
}

/// Whether the direction changes at [cur] between [prev]→[cur] and
/// [cur]→[next] (both must be axis-aligned).
bool _turns(
  (double, double) prev,
  (double, double) cur,
  (double, double) next,
) {
  final dIn = _axisDir(cur, prev);
  final dOut = _axisDir(next, cur);
  if (dIn == null || dOut == null) return true;
  return dIn != dOut;
}

/// Straighten a rectilinear polygon: merge collinear runs, then repeatedly
/// remove a jog (a perpendicular edge of at most [snap] between two
/// parallel edges) by snapping the endpoint of the SHORTER parallel edge
/// onto the longer one's line — the polygon stays rectilinear and moves at
/// most one cell off the boundary. Returns null when the loop does not
/// stabilise, falls below 4 vertices, or an edge is not axis-aligned.
List<(double, double)>? _simplifyRectilinear(
  List<(double, double)> src,
  double snap,
) {
  var pts = List<(double, double)>.of(src);
  var changed = true;
  var guard = 32 + pts.length * pts.length;
  while (changed && guard-- > 0) {
    changed = false;
    // Merge collinear runs (keep ≥ 4 vertices).
    final n0 = pts.length;
    final merged = <(double, double)>[];
    for (var i = 0; i < n0; i++) {
      final prev = pts[(i + n0 - 1) % n0];
      final cur = pts[i];
      final next = pts[(i + 1) % n0];
      if (!_turns(prev, cur, next) && n0 - merged.length > 4) {
        changed = true;
        continue;
      }
      merged.add(cur);
    }
    pts = merged;
    if (pts.length < 4) return null;
    // Remove one jog per pass: edges a→b, b→c, c→d with e1 = a→b ∥ e3 = c→d
    // and the jog e2 = b→c perpendicular and shorter than [snap].
    final m = pts.length;
    for (var i = 0; i < m && !changed; i++) {
      final a = pts[(i + m - 1) % m];
      final b = pts[i];
      final c = pts[(i + 1) % m];
      final dP = pts[(i + 2) % m];
      final e1 = _axisDir(a, b);
      final e2 = _axisDir(b, c);
      final e3 = _axisDir(c, dP);
      if (e1 == null || e2 == null || e3 == null) return null;
      if (!(e1.$1 == e3.$1 && e1.$2 == e3.$2)) continue; // ends not parallel
      if (e1.$1 == e2.$1 && e1.$2 == e2.$2) continue; // jog not perpendicular
      final jogLen = e2.$1 != 0 ? (c.$1 - b.$1).abs() : (c.$2 - b.$2).abs();
      if (jogLen > snap) continue;
      if (m - 2 < 4) continue;
      final len1 = e1.$1 != 0 ? (b.$1 - a.$1).abs() : (b.$2 - a.$2).abs();
      final len3 = e3.$1 != 0 ? (dP.$1 - c.$1).abs() : (dP.$2 - c.$2).abs();
      // Snap the shorter parallel edge's far endpoint onto the longer
      // edge's line: keepFirstLine → dP moves onto a's line; else a moves
      // onto dP's line. Both moves run along the jog axis, so every edge
      // stays axis-aligned.
      final keepFirstLine = len1 >= len3;
      final out = <(double, double)>[];
      for (var k = 0; k < m; k++) {
        if (k == i || k == (i + 1) % m) continue; // drop b and c
        var p = pts[k];
        if (k == (i + 2) % m && keepFirstLine) p = (a.$1, dP.$2);
        if (k == (i + m - 1) % m && !keepFirstLine) p = (dP.$1, a.$2);
        out.add(p);
      }
      pts = out;
      changed = true;
    }
  }
  if (guard <= 0 || pts.length < 4) return null;
  for (var i = 0; i < pts.length; i++) {
    if (_axisDir(pts[i], pts[(i + 1) % pts.length]) == null) return null;
  }
  return pts;
}

/// Point-in-polygon (ray cast) with a grace distance: true when the point
/// lies inside [poly] or within [grace] of any edge.
bool _insideOrNearPolygon(
  List<(double, double)> poly,
  double px,
  double py,
  double grace,
) {
  var inside = false;
  final n = poly.length;
  for (var i = 0, j = n - 1; i < n; j = i++) {
    final (xi, yi) = poly[i];
    final (xj, yj) = poly[j];
    if (((yi > py) != (yj > py)) &&
        (px < (xj - xi) * (py - yi) / (yj - yi) + xi)) {
      inside = !inside;
    }
    if (_pointSegmentDistance(px, py, xi, yi, xj, yj) <= grace) return true;
  }
  return inside;
}

/// Shoelace area of an explicit (u, v) polygon.
double _polyAreaUV(List<(double, double)> poly) {
  var sum = 0.0;
  final n = poly.length;
  for (var i = 0; i < n; i++) {
    final a = poly[i];
    final b = poly[(i + 1) % n];
    sum += a.$1 * b.$2 - b.$1 * a.$2;
  }
  return (sum / 2).abs();
}

// ── merging coplanar neighbours ──────────────────────────────────────────────

/// Merge coplanar neighbouring regions in place until none mergeable is
/// left. Two regions merge when
///
///   • their plane axes agree within [_mergeMaxAngleDeg] (absolute dot), and
///   • either their plane gap at the midpoint of their centroids is below
///     the distance band AND their outlines overlap or touch within one
///     voxel (the coplanar rule — a corridor floor reported as six pieces
///     is one floor), or the gap reaches the thick-surface gate AND their
///     in-plane outlines overlap by [thickWallMinOverlapFraction] of the
///     smaller outline's bounding rectangle (the thick rule — pieces of ONE
///     physical surface whose planes sit further apart than the band,
///     nearly the same footprint).
///
/// The thick gate's numbers depend on what the pair is: two WALLS use
/// [maxThickWallGapMeters] on the strict [_mergeMaxAngleDeg] axis gate; two
/// pieces of one DRIFT-TILTED CEILING — both near-horizontal within
/// [PlaneFitOptions.ceilingMaxTiltDeg] and both in the upper half of the
/// height range (above [midHeight]) — use [maxThickCeilingGapMeters] and
/// accept axes up to the ceiling tolerance apart (drift tilts pieces of one
/// ceiling differently). Perpendicular neighbours never pass any angle gate.
///
/// The merged region refits its plane over the union ([weightedPlaneFit] —
/// the MID-PLANE of a thick surface, whose RMS is measured against it), so
/// it carries the union outline (recomputed hull), the summed inliers and
/// the member planes' spread as its thickness ([_Region.offsetLo]/
/// [offsetHi]) — reported on the object only when a THICK merge happened
/// (the plane spread of a coplanar merge is tilt, not wall thickness). The
/// survivor keeps a detected plane's identity — its user road tag rides
/// along — otherwise the larger region's. Deterministic: lowest-index pairs
/// merge first.
void _mergeCoplanarRegions(
  List<_Region> regions,
  Float32List positions,
  double band,
  PlaneFitOptions o,
  double midHeight,
  double minY,
  double maxY,
) {
  if (regions.length < 2) return;
  final cosMerge = math.cos(_mergeMaxAngleDeg * math.pi / 180.0);
  final cosCeiling = math.cos(o.ceilingMaxTiltDeg * math.pi / 180.0);
  // The height-BAND ceiling candidates (drift-bent pieces the exact tilt
  // rule passed by — see [_isBandCeilingCandidate]) merge at the band's
  // wider tilt, so a ceiling of several differently tilted pieces is ONE
  // object before it is judged firm or doubtful.
  final cosBandCeiling =
      math.cos(PlaneFitOptions.ceilingMaxBandTiltDeg * math.pi / 180.0);
  final ceilingBandBottomY =
      maxY - PlaneFitOptions.heightBandCeilingFraction * (maxY - minY);
  var mergedAny = true;
  while (mergedAny) {
    mergedAny = false;
    for (var i = 0; i < regions.length && !mergedAny; i++) {
      for (var j = i + 1; j < regions.length; j++) {
        final thick = _mergeRule(
          regions[i],
          regions[j],
          cosMerge,
          cosCeiling,
          cosBandCeiling,
          band,
          o,
          midHeight,
          ceilingBandBottomY,
        );
        if (thick == null) continue;
        final merged = _uniteRegions(
          regions[i],
          regions[j],
          thick,
          positions,
          band,
          o,
          // The honesty cap on every union (D13): a coplanar union's
          // spread is its sub-band gap, trivially under; a THICK union's
          // spread is what the object would report as thickness — the
          // chained 84 cm "wall" scandal must stay impossible here too.
          maxSpreadMeters: maxMergedThicknessMeters,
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

/// Merge same-class DUPLICATES: two WALL regions whose planes disagree more
/// than the coplanar gate allows but still describe ONE physical surface —
/// the real Room_2 scan fitted one wall twice, 8° apart (drift rotated the
/// second fit off the first). The pair merges when both are wall
/// candidates, their axes agree within [duplicateMaxAngleDeg], the plane
/// gap at the midpoint of their centroids stays below
/// [duplicateMaxGapMeters], their outlines overlap or touch, and the
/// UNION's re-projected plane spread stays under [maxMergedThicknessMeters]
/// (measured on the refit plane inside [_uniteRegions] — the binding gate:
/// the real corridor fixture's two ~12°-apart wall patches pass the
/// centroid-midpoint gap yet sit 0.64 m apart at the union's centre, where
/// merging them would triple the reported RMS). Walls only: twins of a
/// HORIZONTAL surface at different heights are levels, not duplicates —
/// the surface-level rule arbitrates those. The merged object keeps the
/// union of the points and the survivor's identity; its outline is rebuilt
/// from the union (the larger one wins). Deterministic: lowest-index pairs
/// merge first.
void _mergeDuplicateWalls(
  List<_Region> regions,
  Float32List positions,
  double band,
  PlaneFitOptions o,
  double lowerQuarter,
  double upperQuarter,
) {
  if (regions.length < 2) return;
  final cosDup = math.cos(duplicateMaxAngleDeg * math.pi / 180.0);
  var mergedAny = true;
  while (mergedAny) {
    mergedAny = false;
    for (var i = 0; i < regions.length && !mergedAny; i++) {
      if (!_isWallCandidateForMerge(
        regions[i],
        o,
        lowerQuarter,
        upperQuarter,
      )) {
        continue;
      }
      for (var j = i + 1; j < regions.length; j++) {
        if (!_isWallCandidateForMerge(
          regions[j],
          o,
          lowerQuarter,
          upperQuarter,
        )) {
          continue;
        }
        final a = regions[i];
        final b = regions[j];
        if (a.normal.dot(b.normal).abs() < cosDup) continue;
        final mx = (a.centroid.x + b.centroid.x) / 2;
        final my = (a.centroid.y + b.centroid.y) / 2;
        final mz = (a.centroid.z + b.centroid.z) / 2;
        final gap =
            (a.normal.x * mx + a.normal.y * my + a.normal.z * mz - a.d).abs();
        if (gap >= duplicateMaxGapMeters) continue;
        final overlaps = _outlinesTouch(a, b, o.voxelSizeMeters) ||
            _inPlaneOverlapFraction(a, b) >= thickWallMinOverlapFraction;
        if (!overlaps) continue;
        // Cheap pre-filter on the pair alone (the binding gate is the
        // union's spread, measured on the refit plane below): a chain of
        // merges must not stack up beyond the shared thickness cap.
        final bOffset = a.normal.x * b.centroid.x +
            a.normal.y * b.centroid.y +
            a.normal.z * b.centroid.z -
            a.d;
        final spread =
            math.max(a.offsetHi, bOffset) - math.min(a.offsetLo, bOffset);
        if (spread > maxMergedThicknessMeters) continue;
        // thick = false: the twins' plane spread is drift rotation, not a
        // physical wall thickness — never reported as one.
        final merged = _uniteRegions(
          a,
          b,
          false,
          positions,
          band,
          o,
          maxSpreadMeters: maxMergedThicknessMeters,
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

/// The union of two mergeable regions: survivor keeps the identity (a
/// detected plane's — its user road tag rides along — else the larger
/// region's), the plane refits over the union ([weightedPlaneFit] — the
/// MID-PLANE of a thick surface, whose RMS is measured against it), the
/// outline rebuilds from the union points (the larger one wins), and the
/// member planes' spread is re-projected onto the merged normal as
/// [(_Region.offsetLo)]/[(offsetHi)] — reported as thickness only for a
/// THICK merge ([thick]). When [maxSpreadMeters] is given, a union whose
/// re-projected plane spread exceeds it returns null — the two members'
/// planes are separated surfaces at the union's centre, not twins of one
/// plane (their fitted planes cross near the shared patch only when the
/// patches really are the same points seen twice).
_Region? _uniteRegions(
  _Region a,
  _Region b,
  bool thick,
  Float32List positions,
  double band,
  PlaneFitOptions o, {
  double? maxSpreadMeters,
}) {
  final _Region keep;
  if (a.detectedIndex >= 0 != (b.detectedIndex >= 0)) {
    keep = a.detectedIndex >= 0 ? a : b;
  } else {
    keep = a.verts.length >= b.verts.length ? a : b;
  }
  final union = List<int>.of(a.verts)
    ..addAll(b.verts)
    ..sort();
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
    normal = fit.normal.dot(keep.normal) < 0 ? -fit.normal : fit.normal;
    d = normal.dot(fit.centroid);
  }
  // Re-project BOTH members' extreme planes onto the merged normal:
  // the thickness is the spread of the extreme member planes, not of
  // the inliers (noise would inflate it).
  var lo = 0.0, hi = 0.0;
  void include(_Region m) {
    final dot = m.normal.dot(normal);
    if (dot.abs() < 1e-9) return; // unreachable: the angle gate held
    final scale = 1.0 / dot;
    var l = (m.d + (dot > 0 ? m.offsetLo : m.offsetHi)) * scale - d;
    var h = (m.d + (dot > 0 ? m.offsetHi : m.offsetLo)) * scale - d;
    if (l > h) {
      final t = l;
      l = h;
      h = t;
    }
    if (l < lo) lo = l;
    if (h > hi) hi = h;
  }

  include(a);
  include(b);
  if (maxSpreadMeters != null && hi - lo > maxSpreadMeters) {
    // The members' planes are separated surfaces at the union's centre —
    // a union fit here would split its RMS across both (the corridor
    // fixture pair: 0.64 m apart, RMS 3× the members'). Keep them apart.
    return null;
  }
  return _buildRegion(
    seedIndex: keep.seedIndex,
    detectedIndex: keep.detectedIndex,
    verts: union,
    positions: positions,
    normal: normal,
    d: d,
    band: band,
    options: o,
    offsetLo: lo,
    offsetHi: hi,
    thickMerge: thick || a.thickMerge || b.thickMerge,
  );
}

/// The merge gate. Returns null when the pair must stay separate, false
/// when the COPLANAR rule matched (gap below one [band] where the pieces
/// actually are, outlines overlapping or touching within one voxel), true
/// when the THICK rule matched (gap up to the pair's thick-surface gate —
/// [maxThickWallGapMeters] for walls on the strict axis gate, and for two
/// ceiling candidates [maxThickCeilingGapMeters]: near-horizontal pieces
/// within the ceiling tolerance of each other ([cosCeiling]), or drift-BENT
/// band pieces within [cosBandCeiling] — see
/// [_isBandCeilingCandidate] — whose outlines overlap by
/// [thickWallMinOverlapFraction] of the smaller bounding rectangle OR
/// merely touch along a fold, with the fold gap (the closest approach of
/// either piece to the other's plane) within the gate. Perpendicular
/// neighbours never pass the angle gate.
bool? _mergeRule(
  _Region a,
  _Region b,
  double cosMerge,
  double cosCeiling,
  double cosBandCeiling,
  double band,
  PlaneFitOptions o,
  double midHeight,
  double ceilingBandBottomY,
) {
  // Ceiling pair, two tiers chosen by the pair's RELATIVE angle:
  // (1) strict — both pieces near-horizontal within the ceiling tolerance
  // of horizontal AND of each other, in the upper half of the height range
  // — drift-tilted pieces of one flat ceiling; (2) band — both pieces in
  // the top band within [PlaneFitOptions.ceilingMaxBandTiltDeg] of
  // horizontal and of each other — drift-BENT pieces whose fold the strict
  // 25° pair gate refuses (two ±20° panels are 40° apart yet one ceiling;
  // the real recording's fragments bent 26–36° and each stayed its own
  // doubtful object).
  final dot = a.normal.dot(b.normal);
  final bothCeiling = _isCeilingCandidate(a, cosCeiling, midHeight) &&
      _isCeilingCandidate(b, cosCeiling, midHeight);
  final bothBand =
      _isBandCeilingCandidate(a, cosBandCeiling, ceilingBandBottomY) &&
          _isBandCeilingCandidate(b, cosBandCeiling, ceilingBandBottomY);
  final ceilingPair = (bothCeiling && dot.abs() >= cosCeiling) ||
      (bothBand && dot.abs() >= cosBandCeiling);
  // A WIDER angle gate is a SMALLER cosine floor: a ceiling pair has
  // already passed its tier's relative-angle floor (25° strict, 45° band)
  // above; walls must stay within [_mergeMaxAngleDeg]. Never stricter than
  // the base rule.
  if (!ceilingPair && dot.abs() < cosMerge) return null;
  // The gap between the two planes, measured at the midpoint of their
  // centroids. For parallel pieces this IS the raw offset difference; for
  // slightly tilted pieces of one surface it reads the local gap instead
  // of tilt × distance (two ±0.3° strips of one floor sit 3 cm apart in
  // raw d three metres along the corridor, yet are the same plane).
  final mx = (a.centroid.x + b.centroid.x) / 2;
  final my = (a.centroid.y + b.centroid.y) / 2;
  final mz = (a.centroid.z + b.centroid.z) / 2;
  final gap = (a.normal.x * mx + a.normal.y * my + a.normal.z * mz - a.d).abs();
  if (gap < band) {
    return _outlinesTouch(a, b, o.voxelSizeMeters) ? false : null;
  }
  // Ceiling pieces: drift BENDS the surface, so pieces fold along a shared
  // edge and the midpoint-of-centroids gap grows with the FOLD DEPTH
  // (piece size × sine of the relative tilt) — the wrong measure here. One
  // ceiling is one object when the pieces MEET: the fold gap (closest
  // approach of either piece to the other's plane) is within the thick
  // ceiling gate, and the outlines overlap or touch. Parallel offset twins
  // read their offset here as before.
  if (ceilingPair) {
    final foldGap = math.min(_foldGap(a, b), _foldGap(b, a));
    if (foldGap >= maxThickCeilingGapMeters) return null;
    return _outlinesTouch(a, b, o.voxelSizeMeters) ||
            _inPlaneOverlapFraction(a, b) >= thickWallMinOverlapFraction
        ? true
        : null;
  }
  // Thick surface: one physical wall's two faces (or a scan that saw both
  // faces and each rebar plane) sit further apart than the distance band.
  // They merge only when the pieces cover the SAME patch — their in-plane
  // outlines overlap — so end-to-end panels (touching at an edge, overlap
  // ≈ 0) stay separate unless they are coplanar within the band.
  if (gap >= maxThickWallGapMeters) {
    return null;
  }
  if (_inPlaneOverlapFraction(a, b) < thickWallMinOverlapFraction) {
    return null;
  }
  // Chain cap: each pair may lie within the thick-surface gap, but a chain of
  // merges can stack up to far more (a real 20 m corridor produced an 84 cm
  // "wall" out of successive 0.3 m merges). Refuse a merge whose resulting
  // spread exceeds the cap.
  final bOffset = a.normal.x * b.centroid.x +
      a.normal.y * b.centroid.y +
      a.normal.z * b.centroid.z -
      a.d;
  final spread = math.max(a.offsetHi, bOffset) - math.min(a.offsetLo, bOffset);
  if (spread > maxMergedThicknessMeters) return null;
  return true;
}

/// Largest spread a merged surface may have, measured along the merged
/// normal. Evidence: a real corridor scan chained overlapping pieces into an
/// 84 cm thick "wall". Unvalidated beyond that recording.
const double maxMergedThicknessMeters = 0.50;

/// Whether [r] is a ceiling candidate under the merge-time geometry rule:
/// near-horizontal within [cosCeiling] of the horizontal axis (the cosine
/// of [PlaneFitOptions.ceilingMaxTiltDeg]) and its centroid in the upper
/// half of the mesh's height range. Pre-classing, so the drift-tilted
/// ceiling merge can recognise its pairs.
bool _isCeilingCandidate(_Region r, double cosCeiling, double midHeight) {
  final axisDot = r.normal.y.abs();
  return axisDot >= cosCeiling && r.centroid.y >= midHeight;
}

/// The drift-BENT band tier of the ceiling merge: within
/// [PlaneFitOptions.ceilingMaxBandTiltDeg] of horizontal with the centroid
/// in the top band of the height range — the same geometry the height-band
/// CLASSING accepts (the real recording's fragments bent 26–36°), so the
/// merge recognises them before they are judged.
bool _isBandCeilingCandidate(
  _Region r,
  double cosBandCeiling,
  double ceilingBandBottomY,
) {
  return r.normal.y.abs() >= cosBandCeiling &&
      r.centroid.y >= ceilingBandBottomY;
}

/// The closest approach of [b]'s outline to [a]'s plane. For a FOLDED
/// ceiling pair this is ~0 at the shared edge no matter how deep the fold
/// runs; for parallel offset twins it reads the offset.
double _foldGap(_Region a, _Region b) {
  var minAbs = double.infinity;
  for (final p in b.outline) {
    final sd =
        (a.normal.x * p.x + a.normal.y * p.y + a.normal.z * p.z - a.d).abs();
    if (sd < minAbs) minAbs = sd;
  }
  return minAbs;
}

/// The overlap of the two regions' outline bounding rectangles in [a]'s
/// plane basis, as a share of the SMALLER rectangle — the thick-wall
/// overlap test. Both regions are near-parallel here (the angle gate held),
/// so one basis measures both.
double _inPlaneOverlapFraction(_Region a, _Region b) {
  var buMin = double.infinity, buMax = -double.infinity;
  var bvMin = double.infinity, bvMax = -double.infinity;
  for (final p in b.outline) {
    final dx = p.x - a.centroid.x;
    final dy = p.y - a.centroid.y;
    final dz = p.z - a.centroid.z;
    final u = dx * a.t1.x + dy * a.t1.y + dz * a.t1.z;
    final w = dx * a.t2.x + dy * a.t2.y + dz * a.t2.z;
    if (u < buMin) buMin = u;
    if (u > buMax) buMax = u;
    if (w < bvMin) bvMin = w;
    if (w > bvMax) bvMax = w;
  }
  final overlapU = math.min(a.uMax, buMax) - math.max(a.uMin, buMin);
  final overlapV = math.min(a.vMax, bvMax) - math.max(a.vMin, bvMin);
  if (overlapU <= 0 || overlapV <= 0) return 0.0;
  final areaA = (a.uMax - a.uMin) * (a.vMax - a.vMin);
  final areaB = (buMax - buMin) * (bvMax - bvMin);
  final smaller = math.min(areaA, areaB);
  if (smaller <= _minOutlineRectAreaM2) return 0.0;
  return (overlapU * overlapV) / smaller;
}

/// Axis-aligned overlap test with one-voxel tolerance: two regions'
/// outline bounding boxes must overlap or touch when grown by [voxel] on
/// every side. The hull's AABB is the inliers' AABB.
bool _outlinesTouch(_Region a, _Region b, double voxel) {
  var aMinX = double.infinity, aMinY = double.infinity, aMinZ = double.infinity;
  var aMaxX = -double.infinity,
      aMaxY = -double.infinity,
      aMaxZ = -double.infinity;
  for (final p in a.outline) {
    if (p.x < aMinX) aMinX = p.x;
    if (p.y < aMinY) aMinY = p.y;
    if (p.z < aMinZ) aMinZ = p.z;
    if (p.x > aMaxX) aMaxX = p.x;
    if (p.y > aMaxY) aMaxY = p.y;
    if (p.z > aMaxZ) aMaxZ = p.z;
  }
  var bMinX = double.infinity, bMinY = double.infinity, bMinZ = double.infinity;
  var bMaxX = -double.infinity,
      bMaxY = -double.infinity,
      bMaxZ = -double.infinity;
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

// ── feature-point helpers ────────────────────────────────────────────────────

/// The mesh's vertical bounds over FINITE heights only: `(minY, maxY,
/// count)` where [count] is how many vertices have a finite y. A vertex
/// whose y is ±Inf or NaN takes no part in the bounds; without this, one
/// such vertex makes the height range infinite or NaN, and the mid-height
/// with it, so near-horizontal planes class by the wrong half (a ceiling
/// as ground).
/// With no finite vertex the bounds are `(0, 0, 0)`.
(double, double, int) _finiteHeightBounds(Float32List positions) {
  var minY = double.infinity;
  var maxY = double.negativeInfinity;
  var count = 0;
  final n = positions.length ~/ 3;
  for (var v = 0; v < n; v++) {
    final y = positions[v * 3 + 1];
    if (!y.isFinite) continue;
    count++;
    if (y < minY) minY = y;
    if (y > maxY) maxY = y;
  }
  if (count == 0) return (0, 0, 0);
  return (minY, maxY, count);
}

/// The vertical bounds with [fraction] of the finite heights trimmed from
/// EACH end — the robust reference the mid-height midpoint reads (see
/// [PlaneFitOptions.midHeightTrimFraction]). `(null, null)` when fewer
/// than three finite heights remain to trim within (the caller's raw
/// bounds then stand in). The sort is O(n log n) over the mesh's vertices
/// once per fit.
(double?, double?) _trimmedHeightBounds(
  Float32List positions,
  double fraction,
) {
  final ys = <double>[];
  final n = positions.length ~/ 3;
  for (var v = 0; v < n; v++) {
    final y = positions[v * 3 + 1];
    if (y.isFinite) ys.add(y);
  }
  if (ys.length < 3) return (null, null);
  ys.sort();
  final lo = ys[((ys.length - 1) * fraction).floor()];
  final hi = ys[((ys.length - 1) * (1.0 - fraction)).floor()];
  if (!(lo < hi)) return (null, null);
  return (lo, hi);
}

/// Sanitised feature points: finite xyz triples only; a truncated tail and
/// any non-finite coordinate drop the point. Empty when [raw] is null.
/// Deterministic, input order preserved.
Float32List _validFeaturePoints(Float32List? raw) {
  if (raw == null || raw.isEmpty) return Float32List(0);
  final out = <double>[];
  final n = raw.length ~/ 3;
  for (var i = 0; i < n; i++) {
    final x = raw[i * 3], y = raw[i * 3 + 1], z = raw[i * 3 + 2];
    if (x.isFinite && y.isFinite && z.isFinite) {
      out
        ..add(x)
        ..add(y)
        ..add(z);
    }
  }
  return Float32List.fromList(out);
}

/// The working positions buffer: the mesh's vertices first, then the
/// feature points (indices ≥ [meshPointCount] are features). Without
/// features the mesh's own buffer is reused — no copy, byte-identical
/// behaviour.
Float32List _withFeaturePoints(
  Float32List meshPositions,
  int meshPointCount,
  Float32List features,
) {
  if (features.isEmpty) return meshPositions;
  final out = Float32List(meshPointCount * 3 + features.length);
  out.setRange(0, meshPointCount * 3, meshPositions);
  out.setRange(meshPointCount * 3, out.length, features);
  return out;
}

/// Whether a region's support clears [PlaneFitOptions.minRegionPoints]:
/// vertex count as before, except feature points ([featureMask]) count
/// double — AND a region must hold at least minRegionPoints/2 MESH points
/// so tracked points can never conjure an object out of thin air.
bool _regionSupportOk(
  List<int> verts,
  Uint8List? featureMask,
  int meshPointCount,
  PlaneFitOptions o,
) {
  if (featureMask == null) return verts.length >= o.minRegionPoints;
  var support = 0;
  var mesh = 0;
  for (final v in verts) {
    if (v < meshPointCount) {
      mesh++;
      support++;
    } else {
      support += _featureSupportWeight;
    }
  }
  return support >= o.minRegionPoints && mesh >= o.minRegionPoints ~/ 2;
}

/// Mesh vertices among [verts] (indices below [meshPointCount]) — the
/// reported inlier count stays geometry-only even when feature points
/// joined the region.
int _meshPointCount(List<int> verts, int meshPointCount) {
  var n = 0;
  for (final v in verts) {
    if (v < meshPointCount) n++;
  }
  return n;
}

/// Up to [_maxFeatureHistogramSeeds] seeds from a normal histogram over the
/// FEATURE points' local normals: the tracked points' own neighbourhoods
/// are planified with the same [_estimatePointNormals] estimator the
/// positions-only mesh path uses (at the wider [cellSize], so the sparse
/// points' 3 × 3 × 3 blocks still populate), then binned by the same
/// dominant-normal histogram with a sparse-sample support floor. Seeds that
/// duplicate one of [existing] — axis within the separation angle AND plane
/// offset within one [band] gap — are skipped, and the ADDED count is
/// capped, so feature seeds can neither displace the mesh's own nor flood
/// the fit.
List<_Seed> _seedsFromFeatureNormals(
  Float32List features,
  double cellSize,
  double band,
  PlaneFitOptions o, {
  required List<_Seed> existing,
}) {
  final count = features.length ~/ 3;
  if (count < _pointNormalMinNeighbours) return const [];
  final normals = _estimatePointNormals(features, count, cellSize);
  final samples = _NormalSamples();
  for (var v = 0; v < count; v++) {
    final nx = normals[v * 3];
    final ny = normals[v * 3 + 1];
    final nz = normals[v * 3 + 2];
    if (nx * nx + ny * ny + nz * nz <=
        _normalLengthEpsilon * _normalLengthEpsilon) {
      continue;
    }
    samples.add(
      features[v * 3],
      features[v * 3 + 1],
      features[v * 3 + 2],
      nx,
      ny,
      nz,
    );
  }
  if (samples.count == 0) return const [];
  final minCount = math.max(
    _featureHistogramMinSamples,
    (_histogramMinSupportFraction * samples.count).ceil(),
  );
  final found = _seedsFromSamples(
    samples,
    minCount,
    cellSize,
    o,
    // The same planification the positions-only mesh path needs: a sparse
    // tracked point's normal tilt correlates with its in-plane position.
    sampleOffsets: _planifySampleOffsets(samples, o),
  );
  final cosSep = math.cos(_histogramMinSeparationRad);
  final gap = _histogramOffsetGapBands * band;
  final kept = <_Seed>[];
  for (final seed in found) {
    if (kept.length >= _maxFeatureHistogramSeeds) break;
    var duplicate = false;
    for (final k in [...existing, ...kept]) {
      final dot = k.normal.x * seed.normal.x +
          k.normal.y * seed.normal.y +
          k.normal.z * seed.normal.z;
      if (dot >= cosSep && (k.d - seed.d).abs() <= gap) {
        duplicate = true;
        break;
      }
    }
    if (!duplicate) kept.add(seed);
  }
  return kept;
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
      : (pointCount + _pointNormalMaxEstimates - 1) ~/ _pointNormalMaxEstimates;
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
    final positive =
        (ax >= ay && ax >= az) ? n.x >= 0 : (ay >= az ? n.y >= 0 : n.z >= 0);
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
