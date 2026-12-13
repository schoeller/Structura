import 'package:flutter/material.dart';

import '../capture/capture_channel.dart' show CaptureMode;
import '../capture/capture_preset.dart' show captureModeLabel;
import '../capture/coverage.dart';

/// Absolute coverage guidance (review item I04) — the one line under the
/// coverage bars that says HOW MUCH of the stored space is covered, in
/// percent, with floor/ceiling goals, the tracking state in words, and the
/// two warnings (scene size, grid memory).
///
/// Suggested order of view direction is NOT part of this line: steering stays
/// with the existing compass + coverage guidance, whose gap cells are the only
/// measured direction evidence. This line reports absolute shares only — it
/// never tells the user where to point.
///
/// Honesty bounds (see lib/capture/coverage.dart): the shares count measured
/// surface cells against the stored bounding volume, so they are a lower
/// bound; the memory warning exists only where the native side delivers the
/// fused grid's fill (Android) — with no delivered value there is NO memory
/// warning, never a guess.
///
/// Fixed overlay colours only: the row sits on the fixed-dark `_hudPanel`,
/// with the Details panel's `_detailLine` scale (white60 label, white38 value,
/// `_hudAmber` warnings).

/// The scanned-extent limit per preset, in metres — MIRRORED from the native
/// `CaptureSettings.forMode` (FusionCore.kt: room 12 m, object 2.5 m,
/// outdoor 12 m; the same maximum room and outdoor use, deliberately). The
/// scene-size warning compares the coverage grid's largest extent against the
/// active preset's value. If the native settings change, this mirror must
/// change with them.
const double kRoomMaxDepthMeters = 12;
const double kObjectMaxDepthMeters = 2.5;

/// Memory-warning threshold: the SAME fill ratio the capture HUD's grid
/// warning fires at (`voxelGridWarning` in capture_screen.dart, 80%) — one
/// "the grid is filling up" idea, one threshold.
const double kMemoryWarnFill = 0.8;

double _maxDepthFor(CaptureMode mode) => switch (mode) {
      CaptureMode.room => kRoomMaxDepthMeters,
      CaptureMode.object => kObjectMaxDepthMeters,
      CaptureMode.outdoor => kRoomMaxDepthMeters,
    };

int _pct(double share) => (share.clamp(0.0, 1.0) * 100).round();

/// The guidance line: `Covered 42% · floor goal 71% / ceiling goal 34% ·
/// tracking ok`. [trackingWords] is the tracking state in words, as the
/// screen's status chip already derives it ("tracking ok", "tracking lost",
/// "limited tracking", …).
String absoluteCoverageLine(CoverageSummary s, String trackingWords) =>
    'Covered ${_pct(s.coveredShare)}% · '
    'floor goal ${_pct(s.floorGoal)}% / ceiling goal ${_pct(s.ceilingGoal)}%'
    ' · $trackingWords';

/// The scene-size warning, or null: fires when the scanned extent's largest
/// edge is strictly PAST the active preset's depth range (at the limit there
/// is nothing past the limit to warn about). Names both numbers — the
/// measured extent and the app's existing per-preset limit.
String? sceneSizeWarning(CoverageSummary s, CaptureMode mode) {
  final limit = _maxDepthFor(mode);
  final extent = s.maxExtentMeters;
  if (extent <= limit) return null;
  final limitText = limit % 1 == 0 ? limit.toStringAsFixed(0) : '$limit';
  return 'Scene ${extent.toStringAsFixed(0)} m across — past the '
      '${captureModeLabel(mode)} preset\'s $limitText m depth range';
}

/// The grid-memory warning, or null. Only ever derived from the fused grid
/// fill the NATIVE side delivers ([CaptureEvent.voxelFill]/
/// `voxelCapReached`); when no value is delivered (iOS, older Android
/// builds) it returns null — no memory warning is shown, and nothing is
/// invented.
String? memoryWarning({double? voxelFill, bool? voxelCapReached}) {
  if (voxelCapReached ?? false) {
    return 'Voxel grid at its limit — new surfaces are being dropped';
  }
  final fill = voxelFill;
  if (fill == null || fill < kMemoryWarnFill) return null;
  return 'Voxel grid ${_pct(fill)}% full';
}

/// The Details-panel guidance block under the coverage bars: the absolute
/// line plus the active warnings, each on its own line (a Wrap would glue
/// them mid-sentence at large text scales). Renders nothing when [summary]
/// is null — before the first delivered geometry there is nothing measured
/// to claim.
class CoverageGuidanceLine extends StatelessWidget {
  const CoverageGuidanceLine({
    required this.summary,
    required this.trackingWords,
    required this.mode,
    this.voxelFill,
    this.voxelCapReached,
    super.key,
  });

  final CoverageSummary summary;
  final String trackingWords;
  final CaptureMode mode;

  /// The delivered fused-grid fill (0..1) and cap state, or null when the
  /// build does not deliver them — see [memoryWarning].
  final double? voxelFill;
  final bool? voxelCapReached;

  @override
  Widget build(BuildContext context) {
    final warnings = [
      sceneSizeWarning(summary, mode),
      memoryWarning(voxelFill: voxelFill, voxelCapReached: voxelCapReached),
    ].whereType<String>().toList();
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Semantics(
          label: 'Absolute coverage. ${absoluteCoverageLine(summary, trackingWords)}',
          excludeSemantics: true,
          child: Text(
            absoluteCoverageLine(summary, trackingWords),
            key: const ValueKey('coverage_guidance_line'),
            style: const TextStyle(
              color: Colors.white60,
              fontWeight: FontWeight.w600,
              fontSize: 11,
              letterSpacing: 0.3,
              height: 1.35,
            ),
          ),
        ),
        for (final w in warnings)
          Text(
            w,
            key: ValueKey('coverage_warning_$w'),
            style: const TextStyle(
              color: Color(0xFFFFB454), // the HUD's `_hudAmber`
              fontSize: 11,
              height: 1.35,
            ),
          ),
      ],
    );
  }
}
