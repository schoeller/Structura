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
///     plugin points are the scan's geometry and travel through untouched
///     (CONTRACT v2 section 1; the snap is non-rigid and mesh-only) — and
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

/// Written into processMetricsJson (`true`) ONLY for a `fused-voxels` scan
/// (CONTRACT v2 section 1): the snap is a non-rigid, mesh-only rewrite, so
/// the scan's plugin points travel through the pass UNCHANGED and the
/// metrics say so. Every other scan re-derives its cloud from the
/// straightened mesh and carries NO such key (today's output unchanged).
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
/// Point-cloud policy: the snap is a NON-RIGID, per-vertex rewrite of the
/// MESH's vertices (regularize.dart moves each inlier vertex onto its
/// plane) — there is no single transform the points could follow. A
/// `fused-voxels` scan (CONTRACT v2 section 1, "points are the scan")
/// therefore keeps its plugin points, arrays and origin VERBATIM: the pass
/// straightens only the by-product mesh. Every other scan is re-derived
/// from the straightened mesh exactly as today.
///
/// Pure: reads [scan], builds a new one. The effective options are [o] with
/// `gravityAligned` forced to the scan's own flag — making walls vertical
/// must never assume a gravity-aligned frame the scan does not have.
Scan straightenRoom(Scan scan, RegularizeOptions o) {
  if (straightenDisabledReason(scan) != null) return scan;
  final fitted = scan.primitives;
  final useFitted = fitted != null && fitted.isNotEmpty;
  final r = regularizeRoom(
    scan.mesh,
    scan.planes,
    _withGravity(o, scan.gravityAligned),
    fittedObjects: useFitted ? fitted : null,
  );
  final pointsAreTheScan =
      scan.pointCloudOrigin == PointCloudOrigin.fusedVoxels;
  return Scan(
    id: scan.id,
    createdAt: scan.createdAt,
    quality: scan.quality,
    preset: scan.preset,
    name: scan.name,
    gravityAligned: scan.gravityAligned,
    pointCloud: pointsAreTheScan ? scan.pointCloud : cloudFromMesh(r.mesh),
    // Same honesty as ScanProcessor.process: the cloud that ships with a
    // straightened scan is the (straightened) mesh's vertices — unless the
    // scan's points are the scan itself (`fused-voxels`), which travel
    // through untouched with their origin statement.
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
        pointsUnchanged: pointsAreTheScan,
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
    this.pointsUnchanged = false,
  });

  /// Vertices snapped onto a straightened plane ([RegularizeVerb.snap]).
  final int movedVertices;

  /// Largest Euclidean displacement of any moved vertex (metres).
  final double maxDisplacementMeters;

  /// Which planes the mesh snapped to: the scan's fitted vector objects
  /// ([planeSourceFitted]) or the recorded structural planes
  /// ([planeSourceDetected]).
  final String planeSource;

  /// True ONLY for a `fused-voxels` scan: the plugin points are the scan's
  /// geometry (CONTRACT v2 section 1) and the mesh-only snap left them
  /// verbatim — the result message states it. False otherwise.
  final bool pointsUnchanged;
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
      pointsUnchanged: decoded[straightenedPointsUnchangedKey] == true,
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
/// [planeSource] records which snap targets drove the pass. [pointsUnchanged]
/// adds [straightenedPointsUnchangedKey] ONLY for a `fused-voxels` scan —
/// every other scan's metrics stay byte-for-byte today's shape.
Map<String, dynamic> _mergeMetrics(
  String? priorJson,
  RegularizeResult r,
  String planeSource, {
  required bool pointsUnchanged,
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
  if (pointsUnchanged) merged[straightenedPointsUnchangedKey] = true;
  return merged;
}
