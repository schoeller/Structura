import 'dart:math' as math;

import 'package:vector_math/vector_math_64.dart';

import '../model/scan.dart';
import 'plane_objects.dart';

/// vectorize/coverage_verdict — the Phase 2 "is more scanning needed?"
/// judgement, from the provisional live objects and the observed-direction
/// sectors the progress events already carry (docs/VECTORIZE-BRIEF.md,
/// Phase 2 step 3).
///
/// The verdict is ONE sentence for the capture HUD's guidance line:
///   • keepScanning with the most informative missing thing (priority order:
///     floor, walls, a partly captured wall, an empty direction, ceiling), or
///   • enough — floor, ceiling and enough walls on all sides.
///
/// Honest by contract: never a percentage, never the word "accuracy" — the
/// reasons name what is missing and where it is relative to the camera.
/// Every threshold is a named constant below, all "unvalidated until
/// device-tested" and logged in DECISIONS.md (D5). Pure Dart — no Flutter
/// imports, no clocks, no Random.

// ── thresholds (unvalidated until device-tested) ─────────────────────────────

/// A wall counts as CAPTURED only when its [PrimitiveObject.extentCovered]
/// reaches this. Unvalidated until device-tested.
const double kVerdictMinExtentCaptured = 0.6;

/// … AND its [PrimitiveObject.confidence] reaches this — a plane that fits
/// badly or covers little of its slab is not proof of a captured wall.
/// Unvalidated until device-tested.
const double kVerdictMinConfidence = 0.4;

/// Captured walls needed for a room to count as "enough" (the brief: "walls
/// on all sides", minus the one behind the phone's start pose). Unvalidated
/// until device-tested.
const int kVerdictMinWallsForRoom = 3;

/// Every observed 45° direction sector must reach this for "enough"; below
/// it the sector is reported as an empty direction. Unvalidated until
/// device-tested.
const double kVerdictMinSectorCoverage = 0.3;

/// A plane counts as a CEILING candidate when it is an unclassified plane
/// whose normal is near-vertical — |ny| at least this. The fallback for
/// sidecars fitted before `VectorClass.ceiling` existed (the old fitter
/// classed near-horizontal planes below mid-height as ground, so an
/// unclassified near-horizontal plane WAS above mid-height). Unvalidated
/// until device-tested.
const double kVerdictCeilingMinVerticalNy = 0.9;

/// The number of direction sectors the progress events carry (the same
/// 8×45° ring the coverage compass draws). A list of any other length reads
/// as "sectors unavailable" and the sector rule is skipped — and the
/// "enough" reason says so.
const int kVerdictSectorCount = 8;

// ── model ────────────────────────────────────────────────────────────────────

/// The verdict's decision: keep scanning, or the scan is enough.
enum CoverageStatus { keepScanning, enough }

/// One verdict: [status] plus the single [reason] sentence for the HUD.
class CoverageVerdict {
  const CoverageVerdict({required this.status, required this.reason});

  final CoverageStatus status;
  final String reason;

  /// Convenience for the caller that only cares about the enough moment.
  bool get isEnough => status == CoverageStatus.enough;

  @override
  bool operator ==(Object other) =>
      other is CoverageVerdict &&
      other.status == status &&
      other.reason == reason;

  @override
  int get hashCode => Object.hash(status, reason);

  @override
  String toString() => 'CoverageVerdict(${status.name}: $reason)';
}

// ── the verdict ──────────────────────────────────────────────────────────────

/// Judge [objects] (the live fit's provisional objects) against the observed
/// direction [sectorCoverage] (eight 0..1 scores in the world frame fixed at
/// scan start; any other length means unavailable) and the camera's current
/// [cameraYawDeg] in the same frame. [floorCoverage]/[ceilingCoverage] are
/// the native voxel-based scores — used only to tell "nothing there yet"
/// from "there but not resolved into a plane yet". [preset]: Room rules
/// today; the flag is only offered for Room, and other presets are reported
/// as not judged rather than mis-judged by room rules.
CoverageVerdict verdict({
  required List<PrimitiveObject> objects,
  required List<double> sectorCoverage,
  required double cameraYawDeg,
  required double floorCoverage,
  required double ceilingCoverage,
  required ScanPreset? preset,
}) {
  // Live fitting judges ROOM scans; Object/Outdoor "enough" rules are not
  // defined yet, and the flag is only offered for Room today (Android). Say
  // so instead of applying room geometry to a scene it does not describe.
  if (preset != null && preset != ScanPreset.room) {
    return const CoverageVerdict(
      status: CoverageStatus.keepScanning,
      reason: 'Live object fitting judges Room scans only.',
    );
  }

  var ground = false;
  var ceiling = false;
  final capturedWalls = <PrimitiveObject>[];
  final partialWalls = <PrimitiveObject>[];
  for (final o in objects) {
    switch (o.cls) {
      case VectorClass.ground:
        ground = true;
      case VectorClass.ceiling:
        // The fitter classes near-horizontal planes above the mesh's
        // mid-height as ceiling — the class IS the verdict.
        ceiling = true;
      case VectorClass.wall || VectorClass.sheetPile:
        final captured = o.extentCovered >= kVerdictMinExtentCaptured &&
            o.confidence >= kVerdictMinConfidence;
        (captured ? capturedWalls : partialWalls).add(o);
      case VectorClass.road || VectorClass.unclassifiedPlane:
        // Fallback for sidecars fitted before the ceiling class existed: an
        // unclassified plane with a near-vertical normal — the old fitter
        // classed near-horizontal planes BELOW mid-height as ground, so an
        // unclassified near-horizontal plane was above it.
        if (o.cls == VectorClass.unclassifiedPlane &&
            o.normal.y.abs() >= kVerdictCeilingMinVerticalNy) {
          ceiling = true;
        }
    }
  }

  // Keep-scanning reasons, most informative first (priority order fixed by
  // the phase brief; the first fired rule wins).

  // 1. No floor yet — everything starts from the ground plane.
  if (!ground) {
    return CoverageVerdict(
      status: CoverageStatus.keepScanning,
      reason: floorCoverage >= kVerdictMinSectorCoverage
          ? 'The floor has not resolved into a plane yet — keep moving slowly.'
          : 'Nothing captured of the floor yet — point the phone down',
    );
  }

  // 2. No wall captured yet.
  if (capturedWalls.isEmpty) {
    return const CoverageVerdict(
      status: CoverageStatus.keepScanning,
      reason: 'No walls captured yet — point at a wall and move slowly '
          'sideways',
    );
  }

  // 3. A partly captured wall — name the closest-to-done one by its side
  //    relative to where the phone points now.
  if (partialWalls.isNotEmpty) {
    final side = _sideOf(
      _relativeBearingDeg(
        _bearingDeg(_mostComplete(partialWalls).frame.centroid),
        cameraYawDeg,
      ),
    );
    return CoverageVerdict(
      status: CoverageStatus.keepScanning,
      reason: switch (side) {
        _Side.ahead => 'The wall ahead is only partly captured',
        _Side.left => 'The wall to your left is only partly captured',
        _Side.right => 'The wall to your right is only partly captured',
        _Side.behind => 'The wall behind you is only partly captured',
      },
    );
  }

  // 4. An empty direction — only when the native side reports the eight
  //    sectors AND at least one has been observed (all-zero is "too early to
  //    steer", the same rule the coverage compass applies).
  final sectorsUsable = sectorCoverage.length == kVerdictSectorCount &&
      sectorCoverage.any((s) => s > 0);
  if (sectorsUsable) {
    var best = 0;
    for (var i = 1; i < sectorCoverage.length; i++) {
      if (sectorCoverage[i] < sectorCoverage[best]) best = i;
    }
    if (sectorCoverage[best] < kVerdictMinSectorCoverage) {
      // Sector i covers bearings [i·45°, (i+1)·45°); its centre relative to
      // the camera names the empty side.
      final side = _sideOf(
        _relativeBearingDeg(best * 45.0 + 22.5, cameraYawDeg),
      );
      return CoverageVerdict(
        status: CoverageStatus.keepScanning,
        reason: switch (side) {
          _Side.ahead => 'Nothing captured ahead of you yet',
          _Side.left => 'Nothing captured to your left yet',
          _Side.right => 'Nothing captured to your right yet',
          _Side.behind => 'Nothing captured behind you yet',
        },
      );
    }
  }

  // 5. Missing ceiling.
  if (!ceiling) {
    return CoverageVerdict(
      status: CoverageStatus.keepScanning,
      reason: ceilingCoverage >= kVerdictMinSectorCoverage
          ? 'The ceiling has not resolved into a plane yet — keep moving '
              'slowly.'
          : 'No ceiling captured yet — tilt the phone up.',
    );
  }

  // All room conditions are met except possibly the wall count: rule 4
  // above already returned on any empty sector, so only the minimum number
  // of captured walls can still hold the verdict back.
  if (capturedWalls.length >= kVerdictMinWallsForRoom) {
    return CoverageVerdict(
      status: CoverageStatus.enough,
      reason: sectorsUsable
          ? 'Enough for a room: floor, ceiling and walls on all sides.'
          // Sector coverage unavailable: the sector rule was skipped — say so.
          : 'Enough for a room: floor, ceiling and walls captured (direction '
              'coverage unavailable).',
    );
  }

  return CoverageVerdict(
    status: CoverageStatus.keepScanning,
    reason: 'Keep scanning: ${capturedWalls.length} of '
        '$kVerdictMinWallsForRoom walls captured so far.',
  );
}

// ── direction helpers (mirror coverage_compass.dart's semantics, kept pure) ──

enum _Side { ahead, left, right, behind }

/// Bearing of a world-frame position (metres): 0° = the phone's initial
/// facing (ARCore −Z), increasing clockwise (90° = to its right).
double _bearingDeg(Vector3 centroid) {
  final deg = math.atan2(centroid.x, -centroid.z) * 180.0 / math.pi;
  return deg < 0 ? deg + 360.0 : deg;
}

/// [target] relative to [cameraYawDeg], normalised into (−180, +180]:
/// negative = to the camera's left, positive = to its right.
double _relativeBearingDeg(double target, double cameraYawDeg) {
  var d = (target - cameraYawDeg) % 360.0;
  if (d < 0) d += 360.0;
  return d > 180.0 ? d - 360.0 : d;
}

/// Which side of the camera a relative bearing falls on (±45° bands).
_Side _sideOf(double rel) {
  if (rel > -45.0 && rel < 45.0) return _Side.ahead;
  if (rel <= -45.0 && rel > -135.0) return _Side.left;
  if (rel >= 45.0 && rel < 135.0) return _Side.right;
  return _Side.behind;
}

/// The partly captured wall closest to being done — finishing it is the most
/// informative nudge. Ties resolve deterministically by id.
PrimitiveObject _mostComplete(List<PrimitiveObject> walls) {
  var best = walls.first;
  for (final w in walls) {
    if (w.extentCovered > best.extentCovered ||
        (w.extentCovered == best.extentCovered &&
            w.id.compareTo(best.id) < 0)) {
      best = w;
    }
  }
  return best;
}
