import 'dart:typed_data';

import '../mesh/regularize.dart';
import '../model/scan.dart';
import 'plane_objects.dart';

/// D-8 — fitted planes claim their points, at export time only.
///
/// A saved scan's fitted vector objects ([Scan.primitives]) are the fit the
/// scan itself believes: when its point cloud is exported, every UNCLASSIFIED
/// point (class 0) that geometrically sits on one of those planes — on the
/// plane within the straighten pass's eligibility band, inside the plane's
/// footprint — is exported under that plane's class code. The claim is an
/// EXPORT-TIME copy: the stored scan and its arrays are never rewritten
/// (CONTRACT v2 sections 1–3), and a point that already carries a class
/// keeps it — the claim only fills in the unclassified.
///
/// The geometry test is exactly the one the straighten pass uses to decide
/// that a position belongs to a plane ([regularizeRoom]'s snap eligibility):
/// the band [pointClaimBandMeters] and the footprint of
/// [scanPlanesFromObjects] + [fitPlaneToPolygon]. When two planes claim one
/// point, the smaller |residual| wins; a tie keeps the FIRST plane (the
/// snap's own rule).

/// The claim band: `2 * RegularizeOptions().snapDistance` (0.03 default) —
/// the eligibility band in which the straighten pass already says a
/// position belongs to a plane (regularize.dart's step 6 threshold is
/// `residual <= snapDistance` per candidate and the band the corners
/// accept is the same 2× span). ONE constant so the claim and the pass
/// cannot drift; test/point_claim_test.dart asserts it against the option.
const double pointClaimBandMeters = 0.06;

/// The contract's classification codes (CONTRACT section 3) for each
/// [VectorClass] — THE one mapping. Do NOT reuse the live overlay's own
/// numbering (`_classCode` in lib/vectorize/live_overlay.dart, where ground
/// is 0 and road 1): this table is what the exporters write.
int classCodeOf(VectorClass c) => switch (c) {
      VectorClass.ground => 2,
      VectorClass.road => 11,
      VectorClass.wall => 32,
      VectorClass.ceiling => 33,
      VectorClass.unclassifiedPlane => 36,
      VectorClass.sheetPile => 37,
    };

/// A COPY of [scan]'s point cloud in which every class-0 point a saved
/// fitted plane claims (see the library doc) carries that plane's contract
/// class code. The SAME instance comes back — today's bytes, no new array —
/// when the scan has no fitted objects (or none that convert to a plane),
/// no cloud, or no claimable point; null when the scan has no cloud at all.
/// Never writes [scan] or its arrays.
PointCloud? claimPlaneClasses(Scan scan) {
  final cloud = scan.pointCloud;
  final objects = scan.primitives;
  if (cloud == null || cloud.isEmpty) return cloud;
  if (objects == null || objects.isEmpty) return cloud;

  // Per fitted object: the plane geometry the straighten pipeline itself
  // would build (scanPlanesFromObjects skips degenerate objects) paired
  // with the object's contract class code.
  final footprints = <PlaneFootprint>[];
  final codes = <int>[];
  for (final o in objects) {
    final converted = scanPlanesFromObjects([o]);
    if (converted.isEmpty) continue;
    footprints.add(planeFootprint(converted.single));
    codes.add(classCodeOf(o.cls));
  }
  if (footprints.isEmpty) return cloud;

  final oldClasses = cloud.pointClass;
  final count = cloud.count;
  final out = Uint8List(count);
  var claimed = false;
  final pos = cloud.positions;
  for (var i = 0; i < count; i++) {
    if (oldClasses != null && oldClasses[i] != 0) {
      // Already classified: a claim never overwrites.
      out[i] = oldClasses[i];
      continue;
    }
    final x = pos[i * 3], y = pos[i * 3 + 1], z = pos[i * 3 + 2];
    var bestAbs = -1.0;
    var bestCode = 0;
    for (var k = 0; k < footprints.length; k++) {
      final r = residualOf(footprints[k].fit, x, y, z);
      if (!r.isFinite) continue;
      final a = r.abs();
      if (a > pointClaimBandMeters) continue;
      if (!footprints[k].contains(x, y, z)) continue;
      // strict: ties keep the FIRST — `bestAbs < 0 ||` below, not `<`,
      // keeps the earlier plane's code when two planes tie exactly.
      if (bestAbs < 0 || a < bestAbs) {
        bestAbs = a;
        bestCode = codes[k];
      }
    }
    if (bestAbs >= 0) {
      out[i] = bestCode;
      claimed = true;
    }
  }
  if (!claimed) return cloud;
  return cloud.copyWith(pointClass: out);
}
