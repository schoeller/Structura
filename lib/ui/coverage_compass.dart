import 'dart:math' as math;
import 'dart:ui' show lerpDouble;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';

/// coverage compass — "what has been observed around me", at a glance.
///
/// A small ring for the capture HUD: 8 wall sectors (45° each) plus floor and
/// ceiling, oriented so the camera's current forward direction always points
/// up. Beside it, ONE guidance sentence that turns the largest unobserved
/// direction into an instruction relative to where the phone points NOW.
///
/// The scores are RELATIVE to the scan itself (a sector is "full" at three
/// times the median sector) — never a percentage of the room. They arrive in
/// a world frame fixed at scan start: bearing 0° is where the phone faced at
/// session start, increasing clockwise (90° = to its right). The widget does
/// the world→display rotation; native just streams the numbers.
///
/// Fixed overlay colours only: the compass sits on video under fixed dark
/// scrims, so strokes are white/brand-cyan with opacity — never theme surface
/// colours. Pure logic is top-level and fully unit-testable.

/// The brand cyan (same accent as the HUD's `_hudBlue`): reads on the dark
/// video scrim at full opacity.
const Color _kCompassSolid = Color(0xFF4CC2FF);

/// Empty-arc colour: white at low opacity — faint but visible on the scrim.
const Color _kCompassFaint = Color(0x3DFFFFFF); // white @ 24%

/// The 8 world-frame wall sectors as a public contract: sector i covers the
/// bearings [i*45°, (i+1)*45°), each value a 0..1 relative coverage score.
const int kCoverageSectorCount = 8;

/// Centre bearing of world sector [i]: sectors span [i*45, (i+1)*45).
double sectorCentreBearing(int i) => i * 45.0 + 22.5;

/// Normalise an angle in degrees into [0, 360).
double _normalizeDeg(double deg) {
  final d = deg % 360.0;
  return d < 0 ? d + 360.0 : d;
}

/// The lowest-scoring sector and its centre bearing (index*45 + 22.5).
/// Ties resolve to the first (lowest-index) sector.
({double bearing, int sector}) largestGap(List<double> sectors) {
  assert(
    sectors.length == kCoverageSectorCount,
    'expected $kCoverageSectorCount sectors, got ${sectors.length}',
  );
  var best = 0;
  for (var i = 1; i < sectors.length; i++) {
    if (sectors[i] < sectors[best]) best = i;
  }
  return (bearing: sectorCentreBearing(best), sector: best);
}

/// Bearing of [targetBearing] relative to the camera's yaw, normalised into
/// (-180, +180]: negative = counter-clockwise (to the camera's left),
/// positive = clockwise (to its right), 0..±180 exclusive-exclusive wraps.
/// A relative bearing of exactly 180° normalises to +180.
double relativeBearing(double targetBearing, double cameraYawDeg) {
  final positive = _normalizeDeg(targetBearing - cameraYawDeg); // [0, 360)
  return positive > 180.0 ? positive - 360.0 : positive; // (-180, 180]
}

/// Which side of the camera a relative bearing falls on.
enum GapSide { ahead, left, right, behind }

/// [GapSide] for a relative bearing in (-180, +180]:
/// |rel| < 45 → ahead, rel ≤ −45 and > −135 → left, rel ≥ 45 and < 135 →
/// right, otherwise behind.
GapSide gapSide(double rel) {
  if (rel > -45.0 && rel < 45.0) return GapSide.ahead;
  if (rel <= -45.0 && rel > -135.0) return GapSide.left;
  if (rel >= 45.0 && rel < 135.0) return GapSide.right;
  return GapSide.behind;
}

/// Human word for [GapSide], used in the semantics label.
String gapSideWord(GapSide side) => switch (side) {
      GapSide.ahead => 'ahead',
      GapSide.left => 'left',
      GapSide.right => 'right',
      GapSide.behind => 'behind',
    };

/// True when [sectors] has a clear minimum: the lowest sector scores under
/// half the mean of the other seven. "Walls mostly observed" ≡ this is false.
bool hasClearWallGap(List<double> sectors) {
  final gap = largestGap(sectors).sector;
  var others = 0.0;
  for (var i = 0; i < sectors.length; i++) {
    if (i != gap) others += sectors[i];
  }
  final othersMean = others / (sectors.length - 1);
  return sectors[gap] < 0.5 * othersMean;
}

/// The ONE guidance sentence for the HUD, or null when nothing stands out.
///
/// Priority:
///  1. all sectors 0 → null (nothing observed yet — too early to steer);
///  2. a clear wall gap ([hasClearWallGap]) → an instruction naming its side
///     relative to where the phone points now (turning to FACE an area is
///     fine; the user is never told to spin in place);
///  3. floor < 0.3 with walls mostly observed → tilt down;
///  4. ceiling < 0.3 with walls mostly observed → tilt up;
///  5. otherwise null.
String? coverageGuidance({
  required List<double> sectors,
  required double cameraYawDeg,
  double floorCoverage = 0,
  double ceilingCoverage = 0,
}) {
  if (sectors.every((s) => s <= 0)) return null; // nothing observed yet
  final gap = largestGap(sectors);
  if (hasClearWallGap(sectors)) {
    return switch (gapSide(relativeBearing(gap.bearing, cameraYawDeg))) {
      GapSide.left => 'Unscanned wall to your left — move slowly along it.',
      GapSide.right => 'Unscanned wall to your right — move slowly along it.',
      GapSide.ahead => 'Unscanned area ahead — move slowly toward it.',
      GapSide.behind =>
        'Unscanned area behind you — turn and move slowly toward it.',
    };
  }
  if (floorCoverage < 0.3) return 'Tilt the phone down to scan the floor.';
  if (ceilingCoverage < 0.3) return 'Tilt the phone up to scan the ceiling.';
  return null;
}

/// The 8 scores re-ordered for display so that index 0 is the 45° sector
/// centred on the camera's forward direction and indices increase clockwise
/// from there (display index 1 = to the camera's right).
///
/// Maths: display sector d is centred on world bearing
/// `cameraYawDeg + 45·d`. World sector centres sit at `j·45 + 22.5`, so the
/// centre falls between centres j and j+1, where
/// `j = ⌊(centre − 22.5) / 45⌋ (mod 8)` and `t = ((centre − 22.5) mod 45)/45`
/// is the fraction of the step from centre j toward centre j+1. The display
/// value is the linear interpolation `sectors[j]·(1−t) + sectors[j+1]·t`.
/// Exactly on a world centre (t = 0) this returns that sector's own score —
/// so at `cameraYawDeg = 22.5` the result is the identity.
List<double> rotatedForDisplay(List<double> sectors, double cameraYawDeg) {
  assert(
    sectors.length == kCoverageSectorCount,
    'expected $kCoverageSectorCount sectors, got ${sectors.length}',
  );
  final out = List<double>.filled(kCoverageSectorCount, 0);
  for (var d = 0; d < kCoverageSectorCount; d++) {
    final centre = _normalizeDeg(cameraYawDeg + 45.0 * d);
    final shifted = _normalizeDeg(centre - 22.5); // 0 at world sector centres
    final j = (shifted ~/ 45.0) % kCoverageSectorCount;
    final t = (shifted % 45.0) / 45.0; // [0, 1)
    out[d] = lerpDouble(sectors[j], sectors[(j + 1) % kCoverageSectorCount], t) ??
        0.0;
  }
  return out;
}

/// The compass ring: 8 arcs in display orientation (camera forward = up,
/// clockwise = right), a forward triangle at the top, and a centre dot whose
/// radius tracks min(floor, ceiling) coverage. Colours are fixed overlay
/// constants (white→cyan, opacity scaled by score) — never theme-derived.
///
/// When every value is 0 it draws only the faint ring: no triangle, no dot.
class CoverageCompassPainter extends CustomPainter {
  CoverageCompassPainter({
    required this.displaySectors,
    required this.floorCoverage,
    required this.ceilingCoverage,
  }) : assert(
          displaySectors.length == kCoverageSectorCount,
          'expected $kCoverageSectorCount display sectors, '
          'got ${displaySectors.length}',
        );

  /// Sectors already rotated for display (see [rotatedForDisplay]).
  final List<double> displaySectors;
  final double floorCoverage;
  final double ceilingCoverage;

  static const double _strokeWidth = 3.5;
  static const double _arcGapRad = 0.07; // visual gap between arc segments

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = math.min(size.width, size.height) / 2 * 0.82;
    if (displaySectors.every((s) => s <= 0)) {
      // Nothing observed yet: only the faint ring.
      canvas.drawCircle(
        center,
        radius,
        Paint()
          ..color = _kCompassFaint
          ..style = PaintingStyle.stroke
          ..strokeWidth = _strokeWidth,
      );
      return;
    }

    // 8 arcs: display index 0 centred at the top (canvas −π/2), increasing
    // clockwise — canvas angles increase clockwise because y points down.
    final rect = Rect.fromCircle(center: center, radius: radius);
    const sweep = math.pi / 4 - _arcGapRad;
    for (var d = 0; d < displaySectors.length; d++) {
      final score = displaySectors[d].clamp(0.0, 1.0).toDouble();
      final mid = -math.pi / 2 + d * math.pi / 4;
      canvas.drawArc(
        rect,
        mid - sweep / 2,
        sweep,
        false,
        Paint()
          ..color = Color.lerp(_kCompassFaint, _kCompassSolid, score)!
          ..style = PaintingStyle.stroke
          ..strokeWidth = _strokeWidth
          ..strokeCap = StrokeCap.round,
      );
    }

    // Forward marker: a small filled triangle just inside the ring's top,
    // apex pointing up (the direction the camera faces).
    final tip = Offset(center.dx, center.dy - radius + _strokeWidth + 1);
    final base = tip.dy + 8.0;
    canvas.drawPath(
      Path()
        ..moveTo(tip.dx, tip.dy)
        ..lineTo(tip.dx - 4.5, base)
        ..lineTo(tip.dx + 4.5, base)
        ..close(),
      Paint()..color = Color.lerp(_kCompassFaint, _kCompassSolid, 0.85)!,
    );

    // Centre dot: filled, radius scales with min(floor, ceiling) coverage —
    // the axis the steering-wheel metaphor doesn't cover.
    final vertical = math
        .min(floorCoverage.clamp(0.0, 1.0), ceilingCoverage.clamp(0.0, 1.0))
        .toDouble();
    if (vertical > 0) {
      canvas.drawCircle(
        center,
        radius * (0.06 + 0.16 * vertical),
        Paint()
          ..color = Color.lerp(_kCompassFaint, _kCompassSolid, 0.5 + 0.5 * vertical)!
          ..style = PaintingStyle.fill,
      );
    }
  }

  @override
  bool shouldRepaint(CoverageCompassPainter oldDelegate) =>
      !listEquals(oldDelegate.displaySectors, displaySectors) ||
      oldDelegate.floorCoverage != floorCoverage ||
      oldDelegate.ceilingCoverage != ceilingCoverage;
}

/// The capture-HUD compass widget. Stateless; redraws whenever the scores or
/// yaw change. Renders identically under any theme (fixed overlay colours).
class CoverageCompass extends StatelessWidget {
  const CoverageCompass({
    required this.sectors,
    required this.cameraYawDeg,
    this.floorCoverage = 0,
    this.ceilingCoverage = 0,
    this.size = 72,
    super.key,
  }) : assert(
          sectors.length == kCoverageSectorCount,
          'expected $kCoverageSectorCount sectors, got ${sectors.length}',
        );

  /// World-frame sector scores, sector i covering [i*45°, (i+1)*45°).
  final List<double> sectors;

  /// Bearing of the camera's current forward direction in the same frame.
  final double cameraYawDeg;

  final double floorCoverage;
  final double ceilingCoverage;

  /// Edge length of the (square) compass, in logical pixels.
  final double size;

  @override
  Widget build(BuildContext context) {
    final gap = largestGap(sectors);
    final rel = relativeBearing(gap.bearing, cameraYawDeg);
    final allZero = sectors.every((s) => s <= 0);
    final label = allZero
        ? 'Scan coverage compass. Nothing scanned yet.'
        : 'Scan coverage compass. '
            'Least scanned direction: ${gapSideWord(gapSide(rel))}.';
    return Semantics(
      label: label,
      excludeSemantics: false,
      child: SizedBox(
        width: size,
        height: size,
        child: CustomPaint(
          painter: CoverageCompassPainter(
            displaySectors: rotatedForDisplay(sectors, cameraYawDeg),
            floorCoverage: floorCoverage,
            ceilingCoverage: ceilingCoverage,
          ),
        ),
      ),
    );
  }
}
