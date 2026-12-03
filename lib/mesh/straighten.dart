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
///     re-derived point cloud, and the straighten metrics merged into
///     [Scan.processMetricsJson] (`straightened`, `straightenedVertices`,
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
/// Pure: reads [scan], builds a new one. The effective options are [o] with
/// `gravityAligned` forced to the scan's own flag — making walls vertical
/// must never assume a gravity-aligned frame the scan does not have.
Scan straightenRoom(Scan scan, RegularizeOptions o) {
  if (straightenDisabledReason(scan) != null) return scan;
  final r = regularizeRoom(
    scan.mesh,
    scan.planes,
    _withGravity(o, scan.gravityAligned),
  );
  return Scan(
    id: scan.id,
    createdAt: scan.createdAt,
    quality: scan.quality,
    preset: scan.preset,
    name: scan.name,
    gravityAligned: scan.gravityAligned,
    pointCloud: cloudFromMesh(r.mesh),
    planes: r.adjustedPlanes,
    loop: scan.loop,
    geo: scan.geo,
    calibration: scan.calibration,
    diagnosticsJson: scan.diagnosticsJson,
    recordingPath: scan.recordingPath,
    mesh: r.mesh,
    processMetricsJson: jsonEncode(_mergeMetrics(scan.processMetricsJson, r)),
  );
}

/// The straighten record carried in a straightened scan's
/// [Scan.processMetricsJson] — what the result snackbar and the audit trail
/// report: how many vertices moved and how far the worst one moved.
class StraightenMetrics {
  const StraightenMetrics({
    required this.movedVertices,
    required this.maxDisplacementMeters,
  });

  /// Vertices snapped onto a straightened plane ([RegularizeVerb.snap]).
  final int movedVertices;

  /// Largest Euclidean displacement of any moved vertex (metres).
  final double maxDisplacementMeters;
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
Map<String, dynamic> _mergeMetrics(String? priorJson, RegularizeResult r) {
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
  return merged;
}
