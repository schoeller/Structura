import 'package:vector_math/vector_math_64.dart';

/// Vectorize object model — the Phase 1 parametric primitives every later
/// phase builds on (docs/VECTORIZE-BRIEF.md, "Object model"). The app
/// integration (scan_processor, storage, report, exports) codes against
/// these types, so the public surface is append-only.
///
/// Pure Dart and isolate-safe: no Flutter imports, no I/O, no clocks, no
/// Random. JSON round trips are version-tolerant by contract — unknown enum
/// names degrade to the neutral member ([VectorClass.unclassifiedPlane] /
/// [PrimitiveKind.plane] / [FitSource.finalPass] / [FittedMesh.processed]),
/// missing numbers read as 0, and no parser ever throws on malformed input
/// (old files, newer files and corrupt files all load as data).

/// Semantic class of a fitted primitive.
///
/// Geometry alone never assigns [VectorClass.road] — roads lie at ground
/// level, so height cannot separate them from ground; road is a user tag at
/// review time until Phase 4 (brief, Phase 1 step 2, decision D2).
/// Append-only: later phases add column, pipeline, trench. `ceiling` was
/// added when a real 6.5 × 7.5 m room scan fitted its ceiling and dropped
/// it into `unclassifiedPlane` — a room's ceiling is a measured surface,
/// not an "other".
enum VectorClass {
  ground,
  road,
  wall,
  sheetPile,
  unclassifiedPlane,
  ceiling,
}

/// Parametric primitive kind. Phase 4 adds cylinder and profile.
enum PrimitiveKind { plane }

/// Which pass produced a fit: the authoritative post-capture pass, or a
/// provisional live pass (Phase 2) that is labelled provisional everywhere.
enum FitSource { finalPass, live }

/// Which mesh a fit was computed on: the scan mesh as it is after the
/// existing processing steps, or the straightened mesh that was snapped to
/// these same fitted planes (fitting IS straightening, brief step 4).
enum FittedMesh { processed, straightened }

/// Pose of an object in the scan's coordinate frame: its centroid plus a
/// 3-vector orthonormal basis. Kept as a separate, swappable field from day
/// one so a later phase can re-anchor objects without touching the fit.
///
/// For plane fits written by `plane_fit.dart`: [basis][0] and [basis][1]
/// span the plane, [basis][2] equals the plane normal, and the triple is
/// right-handed — a counter-clockwise outline in (basis[0], basis[1]) reads
/// counter-clockwise when viewed from the normal side.
class PrimitiveFrame {
  const PrimitiveFrame({required this.centroid, required this.basis})
      : assert(basis.length == 3, 'basis must hold exactly 3 vectors');

  /// Object centroid in the scan frame (metres).
  final Vector3 centroid;

  /// 3 orthonormal vectors (treat as immutable).
  final List<Vector3> basis;

  /// Deterministic frame for a plane through [centroid]: basis[2] = unit
  /// [normal], basis[0] = normal × the world axis least parallel to it,
  /// basis[1] = normal × basis[0]. Zero or non-finite normals produce an
  /// identity basis at [centroid] — never NaN.
  factory PrimitiveFrame.fromNormal(Vector3 normal, Vector3 centroid) {
    final len = normal.length;
    if (!len.isFinite || len <= 1e-12) {
      return PrimitiveFrame(
        centroid: Vector3.copy(centroid),
        basis: [
          Vector3(1, 0, 0),
          Vector3(0, 1, 0),
          Vector3(0, 0, 1),
        ],
      );
    }
    final n = Vector3(normal.x / len, normal.y / len, normal.z / len);
    final (ax, ay, az) = n.x.abs() <= n.y.abs() && n.x.abs() <= n.z.abs()
        ? (1.0, 0.0, 0.0)
        : (n.y.abs() <= n.z.abs() ? (0.0, 1.0, 0.0) : (0.0, 0.0, 1.0));
    var t1 = Vector3(
      n.y * az - n.z * ay,
      n.z * ax - n.x * az,
      n.x * ay - n.y * ax,
    );
    final t1len = t1.length;
    if (!t1len.isFinite || t1len <= 1e-12) {
      t1 = Vector3(1, 0, 0); // unreachable for a unit n; kept for safety
    } else {
      t1.scale(1 / t1len);
    }
    final t2 = Vector3(
      n.y * t1.z - n.z * t1.y,
      n.z * t1.x - n.x * t1.z,
      n.x * t1.y - n.y * t1.x,
    );
    return PrimitiveFrame(
      centroid: Vector3.copy(centroid),
      basis: [t1, t2, n],
    );
  }

  Map<String, dynamic> toJson() => {
        'centroid': _v3(centroid),
        'basis': [
          for (final b in basis) _v3(b),
        ],
      };

  /// Tolerant parse: anything malformed yields a best-effort frame (zero
  /// centroid, identity basis fallback). Never throws.
  factory PrimitiveFrame.fromJson(Object? json) {
    var centroid = Vector3.zero();
    final parsed = <Vector3>[];
    if (json is Map) {
      centroid = _vector3(json['centroid']);
      final rawBasis = json['basis'];
      if (rawBasis is List) {
        for (final entry in rawBasis) {
          parsed.add(_vector3(entry));
        }
      }
    }
    Vector3 at(int i, Vector3 fallback) =>
        i < parsed.length ? parsed[i] : fallback;
    return PrimitiveFrame(
      centroid: centroid,
      basis: [
        at(0, Vector3(1, 0, 0)),
        at(1, Vector3(0, 1, 0)),
        at(2, Vector3(0, 0, 1)),
      ],
    );
  }
}

/// One fitted parametric object — the vector form of a recognized surface.
/// All fields are immutable; geometry is expressed in the scan's coordinate
/// frame at fit time.
class PrimitiveObject {
  const PrimitiveObject({
    required this.id,
    required this.cls,
    required this.kind,
    required this.normal,
    required this.d,
    required this.frame,
    required this.outline,
    required this.inlierCount,
    required this.inlierRatio,
    required this.extentCovered,
    required this.rmsMm,
    required this.confidence,
    required this.provisional,
    required this.sourcePass,
    required this.fittedMesh,
    required this.bboxExtent,
    this.ripplePeriod,
    this.rippleAmplitude,
    this.thicknessMeters,
  });

  /// Deterministic id: `'$scanId-p$seedIndex'` for plane fits.
  final String id;

  /// Semantic class. Geometry never assigns [VectorClass.road].
  final VectorClass cls;

  /// The parametric primitive this object is fitted with.
  final PrimitiveKind kind;

  /// Unit plane normal (for [PrimitiveKind.plane]): the plane is n·x = d.
  final Vector3 normal;

  /// Plane offset together with [normal]: n·x = d (metres).
  final double d;

  /// Centroid + basis pose in the scan frame.
  final PrimitiveFrame frame;

  /// Closed outline in the scan frame, ≥ 3 points, ordered counter-clockwise
  /// around [normal]. Treat as immutable.
  final List<Vector3> outline;

  /// Mesh vertices assigned to this plane by the fitter.
  final int inlierCount;

  /// [inlierCount] / vertices inside this outline's bounding slab (the
  /// plane's distance band, bounded laterally by the outline's bounding
  /// rectangle). The honest "how much of what could be this plane is this
  /// plane" number.
  final double inlierRatio;

  /// 0..1 share of the outline's bounding rectangle that has inliers,
  /// measured against the densest fitted plane of the same pass (see
  /// `plane_fit.dart` for the exact definition).
  final double extentCovered;

  /// RMS signed-distance residual of the inliers, millimetres. Honest fit
  /// quality — reported as "fit residual (RMS mm)", never as "accuracy".
  final double rmsMm;

  /// 0..1: sqrt(inlierRatio × extentCovered), halved for sheet-pile
  /// candidates (their corrugation makes every planar metric look worse).
  final double confidence;

  /// True while the fit comes from a pass that is not authoritative yet
  /// (live refits during a scan). Labelled provisional in UI and report.
  final bool provisional;

  /// Which pass produced the fit.
  final FitSource sourcePass;

  /// Which mesh the fit was computed on.
  final FittedMesh fittedMesh;

  /// Inlier extents (metres): x along frame.basis[0], y along
  /// frame.basis[1] — the two in-plane axes — and z along the plane normal
  /// (includes the ripple height for sheet piles).
  final Vector3 bboxExtent;

  /// Sheet piles only: measured ripple period (metres), when measurable.
  final double? ripplePeriod;

  /// Sheet piles only: ripple amplitude, estimated as the RMS of inlier
  /// signed distances (metres), when the ripple is measurable.
  final double? rippleAmplitude;

  /// Walls and ceilings, and only when the merge united pieces of ONE thick
  /// surface: the gap between the extreme member planes (metres). Null for
  /// every single-plane object and for coplanar merges (the pieces' planes
  /// agree, so there is no thickness to report). A real interior wall's two
  /// faces sit ~66 mm apart, and pieces of one drift-tilted ceiling differ
  /// in height by up to ~0.3 m — the distance band alone cannot span either,
  /// which is why the merge carries this field (see `plane_fit.dart`,
  /// `maxThickWallGapMeters` / `maxThickCeilingGapMeters`).
  final double? thicknessMeters;

  Map<String, dynamic> toJson() => {
        'id': id,
        'class': cls.name,
        'kind': kind.name,
        'normal': _v3(normal),
        'd': _finite(d),
        'frame': frame.toJson(),
        'outline': [
          for (final p in outline) ..._v3(p),
        ],
        'inlierCount': inlierCount,
        'inlierRatio': _finite(inlierRatio),
        'extentCovered': _finite(extentCovered),
        'rmsMm': _finite(rmsMm),
        'confidence': _finite(confidence),
        'provisional': provisional,
        'sourcePass': sourcePass.name,
        'fittedMesh': fittedMesh.name,
        'bboxExtent': _v3(bboxExtent),
        if (ripplePeriod != null) 'ripplePeriod': _finite(ripplePeriod!),
        if (rippleAmplitude != null) 'rippleAmplitude': _finite(rippleAmplitude!),
        if (thicknessMeters != null)
          'thicknessMeters': _finite(thicknessMeters!),
      };

  /// Scale-corrected copy: a reference-distance calibration moves this
  /// object with the geometry it was fitted on. Every field expressed in
  /// metres scales by [factor] ABOUT THE ORIGIN — the plane offset `d`
  /// (n·x = d), the frame's centroid, every outline vertex, `bboxExtent`
  /// and the sheet-pile ripple period/amplitude and wall/ceiling
  /// `thicknessMeters` — so the object stays internally consistent and a
  /// claim/export test against scaled points keeps holding. Directions and
  /// fit records do NOT scale: the unit [normal] and the frame's basis are
  /// directions, the counts, ratios, [confidence] and `rmsMm` (a record of
  /// the fit, in mm of residual) describe the fit itself. The id, class,
  /// kind, provenance and flags ride through unchanged.
  ///
  /// The sidecar schema is unchanged (its `version` stays 1): the values
  /// are the scan's. In the style of [ScanPlaneInfo.scaledBy]
  /// (lib/model/scan.dart), which the calibration applies to the structural
  /// planes with the same factor.
  PrimitiveObject scaledBy(double factor) => PrimitiveObject(
        id: id,
        cls: cls,
        kind: kind,
        normal: Vector3.copy(normal),
        d: d * factor,
        frame: PrimitiveFrame(
          centroid: Vector3(
            frame.centroid.x * factor,
            frame.centroid.y * factor,
            frame.centroid.z * factor,
          ),
          basis: [for (final b in frame.basis) Vector3.copy(b)],
        ),
        outline: [
          for (final pt in outline)
            Vector3(pt.x * factor, pt.y * factor, pt.z * factor),
        ],
        inlierCount: inlierCount,
        inlierRatio: inlierRatio,
        extentCovered: extentCovered,
        rmsMm: rmsMm,
        confidence: confidence,
        provisional: provisional,
        sourcePass: sourcePass,
        fittedMesh: fittedMesh,
        bboxExtent: Vector3(
          bboxExtent.x * factor,
          bboxExtent.y * factor,
          bboxExtent.z * factor,
        ),
        ripplePeriod: ripplePeriod == null ? null : ripplePeriod! * factor,
        rippleAmplitude:
            rippleAmplitude == null ? null : rippleAmplitude! * factor,
        thicknessMeters:
            thicknessMeters == null ? null : thicknessMeters! * factor,
      );

  /// Tolerant parse: unknown enum names degrade to the neutral member,
  /// missing numbers read as 0, missing booleans as false, missing optional
  /// ripple/thickness values as null. Never throws — old files, newer files
  /// (e.g. a future `column` class) and corrupt files all load as data.
  factory PrimitiveObject.fromJson(Object? json) {
    if (json is! Map) return PrimitiveObject._neutral();
    final outline = <Vector3>[];
    final rawOutline = json['outline'];
    if (rawOutline is List) {
      for (var i = 0; i + 2 < rawOutline.length; i += 3) {
        outline.add(
          Vector3(
            _num(rawOutline[i]),
            _num(rawOutline[i + 1]),
            _num(rawOutline[i + 2]),
          ),
        );
      }
    }
    return PrimitiveObject(
      id: _string(json['id']),
      cls: _enumByName(
        VectorClass.values,
        json['class'],
        VectorClass.unclassifiedPlane,
      ),
      kind: _enumByName(
        PrimitiveKind.values,
        json['kind'],
        PrimitiveKind.plane,
      ),
      normal: _vector3(json['normal']),
      d: _num(json['d']),
      frame: PrimitiveFrame.fromJson(json['frame']),
      outline: outline,
      inlierCount: _int(json['inlierCount']),
      inlierRatio: _num(json['inlierRatio']),
      extentCovered: _num(json['extentCovered']),
      rmsMm: _num(json['rmsMm']),
      confidence: _num(json['confidence']),
      provisional: json['provisional'] == true,
      sourcePass: _enumByName(
        FitSource.values,
        json['sourcePass'],
        FitSource.finalPass,
      ),
      fittedMesh: _enumByName(
        FittedMesh.values,
        json['fittedMesh'],
        FittedMesh.processed,
      ),
      bboxExtent: _vector3(json['bboxExtent']),
      ripplePeriod: _numOrNull(json['ripplePeriod']),
      rippleAmplitude: _numOrNull(json['rippleAmplitude']),
      thicknessMeters: _numOrNull(json['thicknessMeters']),
    );
  }

  factory PrimitiveObject._neutral() => PrimitiveObject(
        id: '',
        cls: VectorClass.unclassifiedPlane,
        kind: PrimitiveKind.plane,
        normal: Vector3.zero(),
        d: 0,
        frame: PrimitiveFrame.fromJson(null),
        outline: const [],
        inlierCount: 0,
        inlierRatio: 0,
        extentCovered: 0,
        rmsMm: 0,
        confidence: 0,
        provisional: false,
        sourcePass: FitSource.finalPass,
        fittedMesh: FittedMesh.processed,
        bboxExtent: Vector3.zero(),
      );
}

/// Tuning for the Phase 1 plane fitter. Mutable fields with defaults; every
/// default is a named constant so values stay greppable in one place.
/// NOTHING here is device-validated yet.
class PlaneFitOptions {
  /// Normal similarity for region growing: a vertex joins only when the
  /// ABSOLUTE dot of its own normal with the plane normal reaches this
  /// (0.98 ≈ 11.5°). Absolute: scan meshes carry no global normal
  /// orientation, so anti-parallel is as planar as parallel.
  /// Unvalidated until device-tested.
  static const double defaultNormalDotThreshold = 0.98;

  /// Distance band in voxels: band = max(this × voxelSize, minimum below).
  /// Two voxels: on a real 20 m corridor recording (depth from motion,
  /// 30 mm voxels) a one-voxel band left most wall points unassigned, while
  /// two voxels roughly doubled the points fitted into the wall and floor
  /// planes. Still a single recording: unvalidated beyond it.
  static const double defaultDistanceBandVoxels = 2.0;

  /// Floor for the distance band (metres); a fixed 2 cm band is finer than
  /// the Room preset's 3 cm voxels. Unvalidated until device-tested.
  static const double defaultDistanceBandMinMeters = 0.02;

  /// Voxel size of the scan (metres); callers pass the scan's preset value
  /// when known. Unvalidated until device-tested.
  static const double defaultVoxelSizeMeters = 0.03;

  /// Regions with fewer vertices than this are dropped. Unvalidated until
  /// device-tested.
  static const int defaultMinRegionPoints = 50;

  /// A plane is "near-horizontal" (ground candidate) when its tilt from
  /// vertical is within this of 90° AND its centroid sits in the lower half
  /// of the mesh's height range. 25°: a real 3 × 3.1 × 5.4 m room scan,
  /// captured with the phone pointed at the ceiling, fitted its ceiling as
  /// patches tilted up to ~20° from horizontal — tracking drift while the
  /// phone points up — and the previous 15° left nearly all of them
  /// `unclassifiedPlane`. Unvalidated beyond this recording.
  static const double defaultGroundMaxTiltDeg = 25.0;

  /// A plane is a ceiling candidate when its tilt from vertical is within
  /// this of 90° AND its centroid sits in the upper half of the mesh's
  /// height range (above mid-height). Same evidence as
  /// [defaultGroundMaxTiltDeg]: the drift-tilted real ceiling reached ~20°
  /// from horizontal. Unvalidated beyond this recording.
  static const double defaultCeilingMaxTiltDeg = 25.0;

  /// Share of the mesh's vertices trimmed from EACH end of its finite
  /// heights before the mid-height reference (the midpoint the exact
  /// ground/ceiling tilt rules split rooms at) is taken. The raw bounds
  /// read single extreme vertices, and one LOCALIZED tall structure — a
  /// stairwell or shaft seen through an opening, a mis-reconstructed
  /// streak — drags the top bound (and with it the mid-height) far above
  /// the room's ceiling: on a real iPhone corridor scan whose mesh also
  /// holds a stair volume up to 4.34 m (≈5% of vertices, footprint
  /// ≈1.5 × 1 m), the raw mid-height 1.47 m sat ABOVE the corridor's real
  /// 1.14–1.25 m ceiling, classed both of its large down-facing surfaces
  /// ground, and the one-level rule then demoted both to
  /// `unclassifiedPlane` as phantom floors. Trimming 1% per end reads the
  /// mid-height from the mesh's body: on the corridor the reference moves
  /// to 0.97 m and both surfaces class ceiling (and unite into one); on
  /// the ceiling-pointed room scan (test/fixtures/ceiling_scan_points.f32)
  /// the reference moves 0.23 → 0.25 m and every class is unchanged.
  /// A percentile, not a meters gate, so it scales with any room. The
  /// height BANDS keep the raw bounds: a thin tail must not shrink the
  /// top/bottom bands a drift-bent ceiling fragment relies on.
  /// Unvalidated beyond these two recordings.
  static const double midHeightTrimFraction = 0.01;

  /// A plane is "near-vertical" (wall candidate) when its tilt from vertical
  /// is at most this. Kept at 15° — drift-tilted surfaces beyond this are
  /// still walls when [defaultWallMaxDriftTiltDeg] accepts them.
  /// Unvalidated until device-tested.
  static const double defaultWallMaxTiltDeg = 15.0;

  /// A plane tilted up to this from vertical ALSO classes wall when its
  /// centroid lies between the lower and upper quarters of the mesh's
  /// height range (so it is neither a floor nor a ceiling candidate).
  /// 25°: the same ceiling-pointed room scan's drift tilted surfaces off
  /// the strict 15° wall band without making them floors or ceilings.
  /// Unvalidated beyond this recording.
  static const double defaultWallMaxDriftTiltDeg = 25.0;

  // ── height-band classing (applied only after every exact tilt rule
  //    above failed) ────────────────────────────────────────────────────────

  /// The mesh's y-range share above which a centroid counts as the room's
  /// TOP band: a plane whose centroid sits at or above
  /// `maxY − fraction × heightRange` classes ceiling when every exact tilt
  /// rule passed it by, provided it is within [ceilingMaxBandTiltDeg] of
  /// horizontal. Evidence: on the real ceiling-pointed room scan
  /// (test/fixtures/ceiling_scan_points.f32) tracking drift bent the
  /// largest ceiling fragments 26–36° from horizontal, so tilt-only
  /// classing left four of them `unclassifiedPlane` — a ceiling is the
  /// room's TOP surface even where it slopes (sloped ceilings, vaults).
  /// 0.30 keeps a clear middle band (with [heightBandGroundFraction]'s
  /// 0.25) where a near-horizontal surface is furniture, not the room.
  /// Unvalidated beyond this recording.
  static const double heightBandCeilingFraction = 0.30;

  /// The mesh's y-range share below which a centroid counts as the room's
  /// BOTTOM band: a plane whose centroid sits at or below
  /// `minY + fraction × heightRange` classes ground when every exact tilt
  /// rule passed it by, provided it is within [groundMaxBandTiltDeg] of
  /// horizontal — a floor is the room's BOTTOM surface even where it
  /// slopes (ramps). Same recording as [heightBandCeilingFraction].
  /// Unvalidated beyond this recording.
  static const double heightBandGroundFraction = 0.25;

  /// Tilt from HORIZONTAL tolerated by the ceiling height-band rule — the
  /// drift-bent fragments measured 26–36° (see
  /// [heightBandCeilingFraction]); 45° leaves headroom above that while
  /// still refusing to call a genuinely steep surface "the room's top".
  /// Unvalidated beyond this recording.
  static const double ceilingMaxBandTiltDeg = 45.0;

  /// Tilt from HORIZONTAL tolerated by the ground height-band rule —
  /// deliberately tighter than the ceiling band's
  /// [ceilingMaxBandTiltDeg]: floors slope less; a steeper low surface is
  /// a ramp or pit wall and stays unclassified (the wall band below may
  /// still take it). Unvalidated beyond this recording.
  static const double groundMaxBandTiltDeg = 30.0;

  /// Tilt from VERTICAL tolerated by the wall height-band rule: a plane
  /// whose centroid sits in the MIDDLE band (above the ground band, below
  /// the ceiling band) classes wall when every exact rule passed it by. A
  /// mid-band centroid already argues "wall or furniture"; up to 40° of
  /// vertical drift keeps the wall reading (the same recording's drift
  /// wall measured ≈22°), while beyond it — and for any near-horizontal
  /// middle-band surface such as a table top, which fails every band's
  /// position test — the object stays `unclassifiedPlane`. Unvalidated
  /// beyond this recording.
  static const double wallMaxBandTiltDeg = 40.0;

  /// Minimum in-plane long/short extent ratio for a sheet-pile candidate.
  /// Unvalidated until device-tested.
  static const double defaultSheetPileMinAspectRatio = 3.0;

  /// Minimum outline polygon area (m²) for a sheet-pile candidate.
  /// Unvalidated until device-tested.
  static const double defaultSheetPileMinAreaM2 = 1.0;

  /// A ripple is only reported when its amplitude estimate reaches this
  /// (metres). 1.5 cm: with a 1 cm minimum, a flat wall carrying 1 cm of
  /// sensor noise produced a spurious ripple once the fitting band was
  /// widened to two voxels. Unvalidated until device-tested.
  static const double defaultRippleMinAmplitudeMeters = 0.015;

  /// Ripple periods below this are not searched (metres). 10 cm: real
  /// sheet-pile corrugation is coarser (roughly 20-50 cm), while the spacing
  /// of scan points (3-5 cm) can otherwise read as a ripple of its own.
  /// Unvalidated until device-tested.
  static const double defaultRippleMinPeriodMeters = 0.10;

  /// Ripple periods at or above this are not reported (metres). Unvalidated
  /// until device-tested.
  static const double defaultRippleMaxPeriodMeters = 1.0;

  /// Grid-resolution budget for the dominant-normal histogram fallback
  /// seeding: each unit-cube face gets a (bins ÷ 4) × (bins ÷ 4) (u, v)
  /// grid of normal bins. Unvalidated until device-tested.
  static const int defaultHistogramBins = 24;

  /// Statistical outlier removal runs before any fitting: a point whose
  /// mean distance to its nearest neighbours sits above the cloud's
  /// mean + [defaultOutlierRemovalStdFactor] standard deviations is
  /// excluded from seeding, assignment and the unclaimed accounting
  /// ([PlaneFitResult.removedOutlierCount] reports the count). Off would
  /// leave scattered noise points to seed phantom surfaces. Unvalidated
  /// until device-tested.
  static const bool defaultStatisticalOutlierRemoval = true;

  /// Neighbours per point in the outlier statistic. Ten balances the
  /// fence height on 400–1500 pts/m² surfaces against the cost of the
  /// neighbourhood walk. Unvalidated until device-tested.
  static const int defaultOutlierRemovalNeighbors = 10;

  /// The outlier fence in standard deviations above the mean neighbour
  /// distance. Two kept every measured synthetic surface (400–1500
  /// pts/m²) intact while removing the scattered noise points.
  /// Unvalidated until device-tested.
  static const double defaultOutlierRemovalStdFactor = 2.0;

  /// Pipe-like cylinders are detected before seeding and kept out of the
  /// planes ([PlaneFitResult.pipePointCount] reports the count) — a
  /// trench pipe's curved run otherwise seeds phantom walls. Unvalidated
  /// until device-tested.
  static const bool defaultDetectPipes = true;

  /// Accepted cylinder radii, metres. Below the minimum the "cylinder" is
  /// a rough surface patch; above the maximum it is drift-bent sheet.
  /// The 0.10 maximum is measured: on the deep-wide synthetic it must
  /// admit the true pipe (R mean 0.040, p95 0.063) while rejecting the
  /// wall/floor corner-blend strips whose best-fit cylinders sit at
  /// R ≥ 0.115 — every false acceptance in tuning was at R ≥ 0.115.
  /// Unvalidated until device-tested.
  static const double defaultPipeRadiusMinMeters = 0.02;
  static const double defaultPipeRadiusMaxMeters = 0.10;

  /// Cylinders accepted per fit. A trench section may carry several
  /// pipes; the cap bounds the cost of the search. Unvalidated until
  /// device-tested.
  static const int defaultPipeMaxCylinders = 4;

  double normalDotThreshold = defaultNormalDotThreshold;
  double distanceBandVoxels = defaultDistanceBandVoxels;
  double distanceBandMinMeters = defaultDistanceBandMinMeters;
  double voxelSizeMeters = defaultVoxelSizeMeters;
  int minRegionPoints = defaultMinRegionPoints;
  double groundMaxTiltDeg = defaultGroundMaxTiltDeg;
  double ceilingMaxTiltDeg = defaultCeilingMaxTiltDeg;
  double wallMaxTiltDeg = defaultWallMaxTiltDeg;
  double wallMaxDriftTiltDeg = defaultWallMaxDriftTiltDeg;
  double sheetPileMinAspectRatio = defaultSheetPileMinAspectRatio;
  double sheetPileMinAreaM2 = defaultSheetPileMinAreaM2;
  double rippleMinAmplitudeMeters = defaultRippleMinAmplitudeMeters;
  double rippleMinPeriodMeters = defaultRippleMinPeriodMeters;
  double rippleMaxPeriodMeters = defaultRippleMaxPeriodMeters;
  int histogramBins = defaultHistogramBins;
  bool statisticalOutlierRemoval = defaultStatisticalOutlierRemoval;
  int outlierRemovalNeighbors = defaultOutlierRemovalNeighbors;
  double outlierRemovalStdFactor = defaultOutlierRemovalStdFactor;
  bool detectPipes = defaultDetectPipes;
  double pipeRadiusMinMeters = defaultPipeRadiusMinMeters;
  double pipeRadiusMaxMeters = defaultPipeRadiusMaxMeters;
  int pipeMaxCylinders = defaultPipeMaxCylinders;
}

/// The output of one plane-fitting pass over a scan mesh.
class PlaneFitResult {
  const PlaneFitResult({
    required this.objects,
    required this.pointCount,
    required this.unclaimedPointCount,
    required this.voxelSizeMeters,
    this.inconsistentSurfaces = 0,
    this.removedOutlierCount = 0,
    this.pipePointCount = 0,
  });

  /// Fitted objects, ordered by descending inlier count then id.
  final List<PrimitiveObject> objects;

  /// Mesh vertices the fit ran over (the mesh's vertex count).
  final int pointCount;

  /// Vertices claimed by NO surviving object — including those whose regions
  /// fell below the minimum region size and were dropped. Points excluded
  /// BEFORE the fit (statistically removed outliers, detected pipe points)
  /// are NOT counted here: they never took part, and their counts are
  /// reported beside this one. The honest identity is
  /// pointCount = claimed + unclaimedPointCount + removedOutlierCount +
  /// pipePointCount.
  final int unclaimedPointCount;

  /// The effective voxel size the distance band was derived from (metres).
  final double voxelSizeMeters;

  /// How many fitted objects the surface-level consistency rule (see
  /// `plane_fit.dart`) demoted from ground/ceiling to `unclassifiedPlane`
  /// because a same-class surface sat more than one step height from the
  /// class's best-measured level — one room has one floor and one ceiling,
  /// and drift phantom duplicates at other heights are not extra surfaces.
  /// A report may state the count; the demoted objects stay in [objects].
  final int inconsistentSurfaces;

  /// Mesh vertices the statistical outlier removal excluded before the
  /// fit (scattered noise points whose neighbour distances sit far above
  /// the cloud's typical spacing). Reported separately so the unclaimed
  /// accounting stays honest: these points never took part in the fit.
  final int removedOutlierCount;

  /// Mesh vertices the pipe detector excluded before the fit — points on
  /// a pipe-like cylinder that must not seed or join planes. No cylinder
  /// object is fitted for them yet (the points are kept out, not
  /// modelled); they are reported here and stay out of the unclaimed
  /// count.
  final int pipePointCount;

  /// `schemaVersion` 1: objects may gain classes/kinds/fields in later
  /// versions; parsers tolerate unknowns and never throw.
  Map<String, dynamic> toJson() => {
        'schemaVersion': 1,
        'pointCount': pointCount,
        'unclaimedPointCount': unclaimedPointCount,
        'voxelSizeMeters': _finite(voxelSizeMeters),
        if (inconsistentSurfaces > 0)
          'inconsistentSurfaces': inconsistentSurfaces,
        if (removedOutlierCount > 0)
          'removedOutlierCount': removedOutlierCount,
        if (pipePointCount > 0) 'pipePointCount': pipePointCount,
        'objects': [
          for (final o in objects) o.toJson(),
        ],
      };

  /// Tolerant parse: unknown or newer schema versions still load best-effort;
  /// anything malformed loads as "no objects". Never throws.
  factory PlaneFitResult.fromJson(Object? json) {
    if (json is! Map) {
      return const PlaneFitResult(
        objects: [],
        pointCount: 0,
        unclaimedPointCount: 0,
        voxelSizeMeters: 0,
      );
    }
    final objects = <PrimitiveObject>[];
    final raw = json['objects'];
    if (raw is List) {
      for (final entry in raw) {
        objects.add(PrimitiveObject.fromJson(entry));
      }
    }
    return PlaneFitResult(
      objects: objects,
      pointCount: _int(json['pointCount']),
      unclaimedPointCount: _int(json['unclaimedPointCount']),
      voxelSizeMeters: _num(json['voxelSizeMeters']),
      inconsistentSurfaces: _int(json['inconsistentSurfaces']),
      removedOutlierCount: _int(json['removedOutlierCount']),
      pipePointCount: _int(json['pipePointCount']),
    );
  }
}

// ── shared tolerant-parsing helpers ──────────────────────────────────────────

T _enumByName<T extends Enum>(List<T> values, Object? name, T fallback) {
  if (name is String) {
    for (final value in values) {
      if (value.name == name) return value;
    }
  }
  return fallback;
}

String _string(Object? v) => v is String ? v : '';

double _num(Object? v) => v is num ? v.toDouble() : 0.0;

double? _numOrNull(Object? v) => v is num ? v.toDouble() : null;

int _int(Object? v) => v is int ? v : (v is num ? v.toInt() : 0);

/// Non-finite doubles would make jsonEncode throw; write 0 instead.
double _finite(double v) => v.isFinite ? v : 0.0;

List<double> _v3(Vector3 v) => [
      _finite(v.x),
      _finite(v.y),
      _finite(v.z),
    ];

Vector3 _vector3(Object? raw) {
  if (raw is List) {
    return Vector3(
      raw.isNotEmpty && raw[0] is num ? (raw[0] as num).toDouble() : 0.0,
      raw.length > 1 && raw[1] is num ? (raw[1] as num).toDouble() : 0.0,
      raw.length > 2 && raw[2] is num ? (raw[2] as num).toDouble() : 0.0,
    );
  }
  return Vector3.zero();
}
