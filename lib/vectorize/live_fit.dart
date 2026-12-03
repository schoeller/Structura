import 'dart:math' as math;
import 'dart:typed_data';

import 'package:vector_math/vector_math_64.dart';

import '../model/scan.dart';
import 'plane_fit.dart';
import 'plane_objects.dart';

/// vectorize/live_fit — the Phase 2 LIVE plane fitter (during the scan).
///
/// Refits the Phase 1 fitter ([fitPlanes]) on each decimated live point
/// snapshot that the native capture sends about once a second
/// (`liveVectorize: true`, Android only — see docs/VECTORIZE-BRIEF.md,
/// Phase 2). The result is an immutable list of PROVISIONAL objects the HUD
/// and the coverage verdict read; at finish they are discarded and the
/// post-capture Phase 1 fit is authoritative.
///
/// Warm start: the previous fit's planes seed THIS fit first (a plane seen
/// once keeps its identity while more of the room arrives), then ARCore's
/// live planes that no previous object already represents join as new seeds
/// — each within a named angle/offset tolerance, capped, so a noisy stream
/// can never flood the fitter with seeds. When neither source has a plane —
/// the first ticks of a scan, or a corridor ARCore finds no planes in — the
/// fit seeds itself from the snapshot's dominant estimated point normals,
/// the same fallback the post-capture fitter uses on positions-only meshes.
///
/// Pure, deterministic, non-destructive, never throws: malformed input
/// (short/misaligned buffers, NaNs, degenerate seeds) yields an empty list.
/// No Flutter imports — the `compute` wrapper lives in
/// `live_fit_isolate.dart` so this module stays isolate-safe.

// ── thresholds (unvalidated until device-tested) ─────────────────────────────

/// A live ARCore plane is "already represented" by a previous object when the
/// plane AXES agree within this angle (absolute dot — normals carry no global
/// sign). Mirrors the fitter's own 15° seed separation. Unvalidated until
/// device-tested.
const double liveFitSeedMaxAngleDeg = 15.0;

/// … AND its unsigned plane offset matches within this distance (metres).
/// Generous on purpose: the same wall drifts while the scan accumulates, and
/// re-seeding a represented plane would split its vertices between two
/// competing seeds. Unvalidated until device-tested.
const double liveFitSeedMaxOffsetMeters = 0.30;

/// Hard cap on live-plane seeds per fit (previous objects are uncapped —
/// Phase 1 fits produce at most the histogram cap of objects). Keeps the
/// per-fit work bounded on a noisy stream. Unvalidated until device-tested.
const int liveFitMaxLiveSeeds = 8;

/// Seed normal below this length is skipped as degenerate. Unvalidated until
/// device-tested.
const double liveFitSeedNormalEpsilon = 1e-9;

/// |ny| above this reads as a horizontal seed surface (floor/ceiling) for
/// the ScanPlaneInfo type label — the label itself is decorative (the fitter
/// reads only normal + centre), kept consistent with regularize.dart's
/// 10° vertical tolerance. Unvalidated until device-tested.
const double liveFitSeedHorizontalNy = 0.174; // ≈ sin(10°)

/// The scan id baked into live object ids (`live-p0`, `live-p1`, …). Live
/// objects are provisional and discarded at finish, so the id is a debug
/// handle, not a persisted identity.
const String liveFitScanId = 'live';

// ── per-preset voxel sizes (the distance band derives from these) ────────────

/// Room preset voxel size — the same 30 mm the setup sheet states.
const double liveFitVoxelRoomMeters = 0.03;

/// Object preset voxel size — the same 5 mm the setup sheet states.
const double liveFitVoxelObjectMeters = 0.005;

/// Outdoor preset voxel size — the same 50 mm the setup sheet states.
const double liveFitVoxelOutdoorMeters = 0.05;

/// The voxel size a live fit runs with for [preset] — the SAME numbers the
/// capture setup sheet states, so the live distance band matches the capture
/// resolution the user was shown.
double liveFitVoxelSizeFor(ScanPreset? preset) => switch (preset) {
      ScanPreset.object => liveFitVoxelObjectMeters,
      ScanPreset.outdoor => liveFitVoxelOutdoorMeters,
      _ => liveFitVoxelRoomMeters,
    };

// ── input model ──────────────────────────────────────────────────────────────

/// One ARCore live plane from the snapshot (`livePlanes` on the event):
/// normal and one point on the plane, both in the session's world frame.
class LivePlaneSeed {
  const LivePlaneSeed({required this.normal, required this.centre});

  /// Plane normal (unit on the wire; re-normalised defensively here).
  final Vector3 normal;

  /// A point on the plane (metres).
  final Vector3 centre;
}

/// Everything one live fit needs: the snapshot's point positions, the
/// ARCore planes seen now, and the PREVIOUS fit's objects for the warm
/// start. [seq] is the snapshot's monotonic `liveSeq` — carried for context;
/// staleness is the caller's gate, not the fitter's.
class LiveFitInput {
  const LiveFitInput({
    required this.seq,
    required this.positions,
    this.planes = const [],
    this.previousObjects = const [],
    this.featurePoints,
  });

  /// The snapshot's `liveSeq` (monotonic; equal-or-lower snapshots are stale).
  final int seq;

  /// Packed float32 XYZ triples (the decoded `livePoints` view).
  final Float32List positions;

  /// ARCore live planes in this snapshot.
  final List<LivePlaneSeed> planes;

  /// The previous fit's objects — the warm-start seeds.
  final List<PrimitiveObject> previousObjects;

  /// Tracked feature points (xyz) from the same snapshot: sparse, outlier-
  /// filtered points from the phone's own tracking. They anchor the fit with a
  /// wider band and double weight but can never form an object alone.
  final Float32List? featurePoints;
}

// ── the fit ──────────────────────────────────────────────────────────────────

/// Fit plane objects on one live snapshot. Builds a positions-only
/// [MeshData] (no indices/normals — the fitter derives what it needs) and
/// seeds it with the previous objects' planes FIRST, then the live planes
/// that no previous object already represents (within
/// [liveFitSeedMaxAngleDeg]/[liveFitSeedMaxOffsetMeters]), capped at
/// [liveFitMaxLiveSeeds]. When neither source has a plane — the first
/// snapshots of a scan, or a corridor ARCore finds no planes in — the
/// snapshot is still fitted: [fitPlanes] then seeds itself from the
/// dominant ESTIMATED point normals (the same fallback the post-capture
/// fitter uses on positions-only meshes), so the surfaces the phone already
/// sees appear live instead of never. Everything is fitted
/// `provisional: true` with `sourcePass: live`.
///
/// [voxelSizeMeters] ALWAYS wins over [options]' own voxel size — it is the
/// scan preset's real resolution and drives the distance band; [options]
/// tunes everything else (null → the fitter defaults).
///
/// Deterministic and exception-free: any malformed input returns an empty
/// list. The returned list is unmodifiable.
List<PrimitiveObject> fitLivePlanes(
  LiveFitInput input, {
  PlaneFitOptions? options,
  required double voxelSizeMeters,
}) {
  try {
    final positions = input.positions;
    final pointCount = positions.length ~/ 3;
    // Malformed buffer: too short, or not a whole number of XYZ triples.
    if (pointCount < 3 || positions.length % 3 != 0) return const [];
    for (var i = 0; i < positions.length; i++) {
      if (!positions[i].isFinite) return const [];
    }

    // Warm-start seeds when present; empty otherwise — an empty list seeds
    // nothing, but the fitter's own histogram seeding still runs (the same
    // dominant-normal fallback the post-capture fit uses on point-only
    // meshes), so the first snapshot of a room with no ARCore planes yet is
    // still fitted.
    final seeds = _liveSeeds(input);

    final mesh = MeshData(positions: positions, indices: Uint32List(0));
    final o = options ?? PlaneFitOptions();
    o.voxelSizeMeters = voxelSizeMeters;
    final fit = fitPlanes(
      mesh,
      seeds,
      options: o,
      provisional: true,
      sourcePass: FitSource.live,
      fittedMesh: FittedMesh.processed,
      scanId: liveFitScanId,
      featurePoints: input.featurePoints,
    );
    return List.unmodifiable(fit.objects);
  } catch (_) {
    // A malformed snapshot must never break the capture session.
    return const [];
  }
}

/// The seed list: previous objects' planes first (input order), then the
/// live planes not already represented by one of them, capped. Degenerate
/// normals and non-finite centres are skipped.
List<ScanPlaneInfo> _liveSeeds(LiveFitInput input) {
  final seeds = <ScanPlaneInfo>[];
  final previous = <({Vector3 normal, double offset})>[];

  // 1. Warm start: one seed per previous object's plane. Centre = normal·d
  //    (a point on the plane n·x = d); extents from the object's own bbox.
  for (final obj in input.previousObjects) {
    final n = obj.normal;
    final len = math.sqrt(n.x * n.x + n.y * n.y + n.z * n.z);
    if (!len.isFinite || len <= liveFitSeedNormalEpsilon) continue;
    final unit = Vector3(n.x / len, n.y / len, n.z / len);
    final d = obj.d.isFinite ? obj.d : 0.0;
    seeds.add(
      _seedPlane(
        normal: unit,
        centre: Vector3(unit.x * d, unit.y * d, unit.z * d),
        extentX: obj.bboxExtent.x,
        extentZ: obj.bboxExtent.y,
      ),
    );
    previous.add((normal: unit, offset: d.abs()));
  }

  // 2. Live planes not already represented by a previous object, capped.
  final cosAngle = math.cos(liveFitSeedMaxAngleDeg * math.pi / 180.0);
  var liveAdded = 0;
  for (final plane in input.planes) {
    if (liveAdded >= liveFitMaxLiveSeeds) break;
    final n = plane.normal;
    final len = math.sqrt(n.x * n.x + n.y * n.y + n.z * n.z);
    if (!len.isFinite || len <= liveFitSeedNormalEpsilon) continue;
    final c = plane.centre;
    if (!c.x.isFinite || !c.y.isFinite || !c.z.isFinite) continue;
    final unit = Vector3(n.x / len, n.y / len, n.z / len);
    final raw = unit.x * c.x + unit.y * c.y + unit.z * c.z;
    final offset = raw.isFinite ? raw.abs() : 0.0;
    var represented = false;
    for (final prev in previous) {
      final dot = (unit.x * prev.normal.x +
              unit.y * prev.normal.y +
              unit.z * prev.normal.z)
          .abs();
      if (dot >= cosAngle &&
          (offset - prev.offset).abs() <= liveFitSeedMaxOffsetMeters) {
        represented = true;
        break;
      }
    }
    if (represented) continue;
    seeds.add(_seedPlane(normal: unit, centre: Vector3.copy(c)));
    liveAdded++;
  }
  return seeds;
}

ScanPlaneInfo _seedPlane({
  required Vector3 normal,
  required Vector3 centre,
  double extentX = 0,
  double extentZ = 0,
}) {
  final horizontal = normal.y.abs() >= liveFitSeedHorizontalNy;
  return ScanPlaneInfo(
    // The type label is decorative — the fitter reads normal + centre only.
    type: !horizontal
        ? 'VERTICAL'
        : (normal.y >= 0 ? 'HORIZONTAL_UPWARD' : 'HORIZONTAL_DOWNWARD'),
    cx: centre.x,
    cy: centre.y,
    cz: centre.z,
    nx: normal.x,
    ny: normal.y,
    nz: normal.z,
    extentX: extentX.isFinite && extentX > 0 ? extentX : 0,
    extentZ: extentZ.isFinite && extentZ > 0 ? extentZ : 0,
    polygonVertices: 0,
  );
}
