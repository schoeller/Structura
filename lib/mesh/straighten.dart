import 'dart:convert';

import '../model/scan.dart';
import 'regularize.dart';
import 'scan_processor.dart' show cloudFromMesh;

/// straighten — the viewer's explicit, reversible "Straighten walls" action.
///
/// [regularizeRoom] does the geometry (see regularize.dart); this module owns
/// the SCAN-level policy:
///
///   • [straightenDisabledReason] decides whether a scan qualifies at all —
///     a Room capture (or an unlabelled one) with ≥3 structural planes and a
///     mesh, and gravity-aligned so "vertical" means something.
///   • [straightenRoom] applies the pass and returns a NEW [Scan]: the
///     straightened mesh (indices/colours preserved), the adjusted planes
///     (so the report's measurements describe the mesh that ships), a
///     re-derived point cloud — except on a `fused-voxels` scan, whose
///     plugin points ARE the scan's geometry (CONTRACT v2 section 1): they
///     follow the snap through the SAME per-position rule as the mesh's
///     vertices and keep every per-point array and their origin — and
///     the straighten metrics merged into [Scan.processMetricsJson] (`straightened`, `straightenedVertices`,
///     `straightenedMaxDisplacementMeters`) next to the original processing
///     counts. Every other field — loop, calibration, diagnostics, the raw
///     provenance — is carried through untouched.
///
/// Reversibility is the caller's job (see ScanStore.saveStraightenBackup):
/// this function is pure and non-destructive — the input scan is only read.
///
/// The keys [straightenRoom] writes into processMetricsJson.
const String straightenedKey = 'straightened';
const String straightenedVerticesKey = 'straightenedVertices';
const String straightenedMaxDisplacementKey =
    'straightenedMaxDisplacementMeters';

/// Which snap targets the straighten pass used, written into
/// processMetricsJson next to the other straighten metrics: `'fitted'` when
/// the scan's fitted vector objects drove the pass (owner decision D4), or
/// `'detected'` for the recorded structural planes (the historical source).
const String straightenedPlaneSourceKey = 'straightenedPlaneSource';

/// Plane-source value written when the scan carries fitted objects.
const String planeSourceFitted = 'fitted';

/// Plane-source value written when the detected planes drove the pass.
const String planeSourceDetected = 'detected';

/// Written ONLY for a `fused-voxels` scan (CONTRACT v2 section 1): how many
/// of the scan's own plugin points the snap moved, and how far the worst one
/// moved (metres). Every other scan re-derives its cloud from the
/// straightened mesh — its cloud positions ARE mesh vertices, already
/// counted in `straightenedVertices` — and carries NO such keys. The key
/// below is #57's obsolete predecessor ("the points were left as captured"):
/// no longer written by any pass, but every pass REMOVES it from the metrics
/// it merges, so a re-straightened scan cannot keep advertising behaviour
/// that no longer exists.
const String straightenedPointsKey = 'straightenedPoints';
const String straightenedPointsMaxDisplacementKey =
    'straightenedPointsMaxDisplacement';
const String straightenedPointsUnchangedKey = 'straightenedPointsUnchanged';

/// Why "Straighten walls" is unavailable for [scan], or null when the scan
/// qualifies. The viewer surfaces the reason verbatim as the disabled
/// button's tooltip — it must stay honest and specific.
String? straightenDisabledReason(Scan scan) {
  if (scan.mesh.isEmpty) return 'Needs a mesh';
  if (!scan.gravityAligned) return 'Needs gravity-aligned scan';
  if (scan.planes.length < 3) return 'Needs at least 3 structural planes';
  final preset = scan.preset;
  if (preset != null && preset != ScanPreset.room) return 'Room scans only';
  return null;
}

/// Straighten a qualifying room scan: the mesh is snapped onto its
/// straightened structural planes and the planes themselves are replaced by
/// [RegularizeResult.adjustedPlanes]. Non-qualifying scans (see
/// [straightenDisabledReason]) are returned UNCHANGED — the same instance.
///
/// Plane source (owner decision D4): when the scan carries fitted vector
/// objects ([Scan.primitives]), the mesh snaps to THOSE planes and the
/// recorded (detected) planes are left untouched — the fitted planes are the
/// ones the objects and the straightened mesh share. Otherwise exactly
/// today's behaviour: the detected planes drive the pass and are replaced by
/// the adjusted ones. The source is recorded in the straighten metrics.
///
/// Point-cloud policy: the snap is a NON-RIGID, per-position rewrite, so
/// there is no single transform a cloud could follow — instead both of a
/// scan's geometry products go through the same rule. A `fused-voxels`
/// scan (CONTRACT v2 section 1, "points are the scan") puts its plugin
/// points through the snap itself: [regularizeRoom]'s `extraPositions` —
/// the same rule, the same straightened planes as the mesh's vertices —
/// and the returned cloud carries the snapped positions with the SAME
/// colours, confidence, sample counts, classes and `fused-voxels` origin
/// (never rebuilt from the mesh). Every other scan's cloud is re-derived
/// from the straightened mesh exactly as today — its cloud positions ARE
/// the mesh's vertices, already counted in the vertex metrics.
///
/// Pure: reads [scan], builds a new one. The effective options are [o] with
/// `gravityAligned` forced to the scan's own flag — making walls vertical
/// must never assume a gravity-aligned frame the scan does not have.
Scan straightenRoom(Scan scan, RegularizeOptions o) {
  if (straightenDisabledReason(scan) != null) return scan;
  final fitted = scan.primitives;
  final useFitted = fitted != null && fitted.isNotEmpty;
  final pointsAreTheScan =
      scan.pointCloudOrigin == PointCloudOrigin.fusedVoxels;
  final r = regularizeRoom(
    scan.mesh,
    scan.planes,
    _withGravity(o, scan.gravityAligned),
    fittedObjects: useFitted ? fitted : null,
    extraPositions: pointsAreTheScan ? scan.pointCloud?.positions : null,
  );
  return Scan(
    id: scan.id,
    createdAt: scan.createdAt,
    quality: scan.quality,
    preset: scan.preset,
    name: scan.name,
    gravityAligned: scan.gravityAligned,
    pointCloud: pointsAreTheScan
        ? scan.pointCloud?.copyWith(positions: r.extraPositions)
        : cloudFromMesh(r.mesh),
    // Same honesty as ScanProcessor.process: the cloud that ships with a
    // straightened scan is the (straightened) mesh's vertices — unless the
    // scan's points are the scan itself (`fused-voxels`), which travel
    // through the snap with their origin statement and per-point arrays.
    pointCloudOrigin: pointsAreTheScan
        ? PointCloudOrigin.fusedVoxels
        : PointCloudOrigin.processedMesh,
    planes: useFitted ? scan.planes : r.adjustedPlanes,
    loop: scan.loop,
    geo: scan.geo,
    calibration: scan.calibration,
    diagnosticsJson: scan.diagnosticsJson,
    recordingPath: scan.recordingPath,
    mesh: r.mesh,
    processMetricsJson: jsonEncode(
      _mergeMetrics(
        scan.processMetricsJson,
        r,
        useFitted ? planeSourceFitted : planeSourceDetected,
        pointsAreTheScan: pointsAreTheScan,
      ),
    ),
    // The fitted objects and the straightened mesh agree by construction —
    // the same planes drive both. The objects themselves are unchanged; the
    // `primitives.json` sidecar is re-saved with fittedMesh=straightened.
    primitives: scan.primitives,
  );
}

/// The straighten record carried in a straightened scan's
/// [Scan.processMetricsJson] — what the result snackbar and the audit trail
/// report: how many vertices moved, how far the worst one moved, and which
/// plane source drove the pass ([planeSourceFitted] / [planeSourceDetected]).
class StraightenMetrics {
  const StraightenMetrics({
    required this.movedVertices,
    required this.maxDisplacementMeters,
    required this.planeSource,
    this.straightenedPoints,
    this.straightenedPointsMaxDisplacementMeters,
  });

  /// Vertices snapped onto a straightened plane ([RegularizeVerb.snap]).
  final int movedVertices;

  /// Largest Euclidean displacement of any moved vertex (metres).
  final double maxDisplacementMeters;

  /// Which planes the mesh snapped to: the scan's fitted vector objects
  /// ([planeSourceFitted]) or the recorded structural planes
  /// ([planeSourceDetected]).
  final String planeSource;

  /// A `fused-voxels` scan only (CONTRACT v2 section 1): how many of the
  /// scan's own plugin points the snap moved, and the largest point
  /// displacement (metres). Null for every other scan — their clouds are
  /// re-derived from the straightened mesh, so their point movements ARE
  /// [movedVertices] / [maxDisplacementMeters].
  final int? straightenedPoints;
  final double? straightenedPointsMaxDisplacementMeters;
}

/// Reads [straightenMetricsOf] back out of a scan's processMetricsJson —
/// null when the scan was not straightened (or its metrics JSON is absent
/// or corrupt; parsing never throws).
StraightenMetrics? straightenMetricsOf(Scan scan) {
  final raw = scan.processMetricsJson;
  if (raw == null) return null;
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return null;
    if (decoded[straightenedKey] != true) return null;
    final moved = decoded[straightenedVerticesKey];
    final maxDisp = decoded[straightenedMaxDisplacementKey];
    if (moved is! num || maxDisp is! num) return null;
    return StraightenMetrics(
      movedVertices: moved.toInt(),
      maxDisplacementMeters: maxDisp.toDouble(),
      planeSource:
          decoded[straightenedPlaneSourceKey] is String
              ? decoded[straightenedPlaneSourceKey] as String
              : planeSourceDetected,
      straightenedPoints:
          decoded[straightenedPointsKey] is num
              ? (decoded[straightenedPointsKey] as num).toInt()
              : null,
      straightenedPointsMaxDisplacementMeters:
          decoded[straightenedPointsMaxDisplacementKey] is num
              ? (decoded[straightenedPointsMaxDisplacementKey] as num)
                  .toDouble()
              : null,
    );
  } catch (_) {
    return null;
  }
}

/// [o]'s thresholds with the scan's own gravity alignment — cloning field by
/// field ([RegularizeOptions] is a mutable bag of doubles with defaults).
RegularizeOptions _withGravity(RegularizeOptions o, bool gravityAligned) =>
    RegularizeOptions(
      snapDistance: o.snapDistance,
      minPlaneInliers: o.minPlaneInliers,
      verticalToleranceDeg: o.verticalToleranceDeg,
      rightAngleToleranceDeg: o.rightAngleToleranceDeg,
      enforceVertical: o.enforceVertical,
      enforceRightAngles: o.enforceRightAngles,
      gravityAligned: gravityAligned,
    );

/// Keep the original processing counts and ADD the straighten record — the
/// audit trail must show both what processing did and what straightening did
/// after it. A corrupt prior JSON starts a fresh map instead of throwing.
/// [planeSource] records which snap targets drove the pass.
/// [pointsAreTheScan] (a `fused-voxels` scan) adds
/// [straightenedPointsKey] / [straightenedPointsMaxDisplacementKey] — the
/// scan's own points moved under the snap and the metrics say how. Every
/// other scan's metrics stay byte-for-byte today's shape, and ALL scans
/// lose the stale [straightenedPointsUnchangedKey] if a prior pass wrote
/// it: the behaviour it described (#57: mesh-only snap) is gone.
Map<String, dynamic> _mergeMetrics(
  String? priorJson,
  RegularizeResult r,
  String planeSource, {
  required bool pointsAreTheScan,
}) {
  Map<String, dynamic> merged = {};
  if (priorJson != null) {
    try {
      final decoded = jsonDecode(priorJson);
      if (decoded is Map) merged = Map<String, dynamic>.from(decoded);
    } catch (_) {
      merged = {};
    }
  }
  merged[straightenedKey] = true;
  merged[straightenedVerticesKey] = r.movedVertices;
  merged[straightenedMaxDisplacementKey] = r.maxDisplacementMeters;
  merged[straightenedPlaneSourceKey] = planeSource;
  merged.remove(straightenedPointsUnchangedKey);
  if (pointsAreTheScan) {
    merged[straightenedPointsKey] = r.movedExtraPoints;
    merged[straightenedPointsMaxDisplacementKey] =
        r.maxExtraDisplacementMeters;
  }
  return merged;
}
