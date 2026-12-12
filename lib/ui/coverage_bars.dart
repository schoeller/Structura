import 'package:flutter/material.dart';

import 'coverage_compass.dart';

/// The Details-panel coverage row: the same relative scores the HUD compass
/// shows, as small labelled horizontal bars instead of a ring.
///
/// Every number is RELATIVE, exactly as the native side sends it — each wall
/// sector is measured against the densest sector of the current pass, and
/// floor/ceiling are relative too. Nothing here is a percentage of the room:
/// the row says so in its subtitle and never draws a "%".
///
/// Orientation reuses the compass's own mapping ([rotatedForDisplay], fed
/// the same [cameraYawDeg]): display index 0 is the sector centred on the
/// camera's forward direction, indices increasing clockwise — the same
/// clockwise-from-forward order the compass ring paints. The bars are grouped
/// under the compass's side words ([gapSide]): ahead (display sector 0),
/// right (1–3), behind (4), left (5–7).
///
/// Fixed overlay colours only — the row sits on the fixed-dark HUD panel
/// (`_hudPanel`), so strokes are white/brand-cyan with opacity, the same two
/// constants as the compass in coverage_compass.dart.
class CoverageBars extends StatelessWidget {
  const CoverageBars({
    required this.sectors,
    this.floorCoverage = 0,
    this.ceilingCoverage = 0,
    this.cameraYawDeg = 0,
    super.key,
  });

  /// Brand cyan — the compass's `_kCompassSolid`.
  static const Color _kBarSolid = Color(0xFF4CC2FF);

  /// Empty-bar colour — the compass's `_kCompassFaint`: white @ 24%.
  static const Color _kBarFaint = Color(0x3DFFFFFF);

  /// The world-frame sector scores as sent (8 values, each 0..1 relative to
  /// the best-covered sector of the pass), or null before the first coverage
  /// event — the row then shows a calm placeholder, not zero bars.
  final List<double>? sectors;

  /// Relative floor coverage (0..1), as sent.
  final double floorCoverage;

  /// Relative ceiling coverage (0..1), as sent.
  final double ceilingCoverage;

  /// Bearing of the camera's forward direction, same frame as [sectors] —
  /// re-orients the bars exactly like the compass ring.
  final double cameraYawDeg;

  /// Row label + value styles: the Details panel's `_detailLine` scale.
  static const TextStyle _labelStyle = TextStyle(
    color: Colors.white60,
    fontWeight: FontWeight.w600,
    fontSize: 11,
    letterSpacing: 0.3,
  );
  static const TextStyle _noteStyle = TextStyle(
    color: Colors.white38,
    fontSize: 11,
    height: 1.35,
  );
  static const TextStyle _sideStyle = TextStyle(
    color: Colors.white38,
    fontWeight: FontWeight.w600,
    fontSize: 10,
    letterSpacing: 0.2,
  );

  @override
  Widget build(BuildContext context) {
    final data = sectors;
    final hasData = data != null && data.isNotEmpty;
    return Semantics(
      label: hasData
          ? 'Coverage, relative to the best-covered sector. '
              'Eight wall sectors, floor and ceiling.'
          : 'Coverage. Waiting for coverage data.',
      excludeSemantics: true,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Label + honesty note: a Wrap, not a Row, so at 1.6× text scale
          // the note drops to its own line instead of overflowing.
          const Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 6,
            children: [
              Text('Coverage', style: _labelStyle),
              Text('relative to the best-covered sector', style: _noteStyle),
            ],
          ),
          if (!hasData)
            const Padding(
              padding: EdgeInsets.only(top: 2),
              child: Text('waiting for coverage data', style: _noteStyle),
            )
          else ...[
            const SizedBox(height: 5),
            _wallBars(rotatedForDisplay(data, cameraYawDeg)),
            const SizedBox(height: 5),
            _namedBar('Floor', floorCoverage, 'coverage_floor'),
            const SizedBox(height: 3),
            _namedBar('Ceiling', ceilingCoverage, 'coverage_ceiling'),
          ],
        ],
      ),
    );
  }

  /// The eight wall sectors as short bars, in the compass's display order,
  /// grouped by its side words: ahead = display sector 0, right = 1–3,
  /// behind = 4, left = 5–7 ([gapSide]'s buckets of the clockwise-from-
  /// forward ring). A Wrap so the groups fold to a second line on narrow
  /// screens instead of overflowing.
  Widget _wallBars(List<double> display) {
    Widget side(String label, int start, int count) => Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(label, style: _sideStyle),
            const SizedBox(width: 4),
            for (var i = 0; i < count; i++)
              Padding(
                padding: EdgeInsets.only(left: i > 0 ? 2 : 0),
                child: _bar(
                  display[start + i],
                  key: 'coverage_sector_${start + i}',
                  width: 18,
                ),
              ),
          ],
        );
    return Wrap(
      spacing: 10,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        side('ahead', 0, 1),
        side('right', 1, 3),
        side('behind', 4, 1),
        side('left', 5, 3),
      ],
    );
  }

  /// One labelled full-width bar ("Floor" / "Ceiling"). The label column is
  /// fixed wide enough for "Ceiling" at 1.6× text scale so both tracks stay
  /// aligned; the track itself flexes with the panel.
  Widget _namedBar(String label, double score, String key) {
    return Row(
      children: [
        SizedBox(
          width: 64,
          child: Text(
            label,
            style: _sideStyle.copyWith(fontSize: 11),
            maxLines: 1,
          ),
        ),
        const SizedBox(width: 6),
        Expanded(child: _bar(score, key: key)),
      ],
    );
  }

  /// One horizontal bar: a faint track with a fill whose width is the score
  /// and whose colour lerps faint→cyan with it — the compass arc's encoding,
  /// linearised. A zero score leaves just the track (nothing measured there,
  /// relative to the best sector). [width] is required where the parent
  /// cannot bound the bar (the Wrap's Row) — FractionallySizedBox needs a
  /// finite track to fill a fraction of. [key] names the fill for tests.
  Widget _bar(double score, {required String key, double? width}) {
    final s = score.clamp(0.0, 1.0).toDouble();
    return Container(
      width: width,
      height: 5,
      decoration: BoxDecoration(
        color: _kBarFaint,
        borderRadius: BorderRadius.circular(2.5),
      ),
      alignment: Alignment.centerLeft,
      child: FractionallySizedBox(
        key: ValueKey<String>(key),
        widthFactor: s,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: Color.lerp(_kBarFaint, _kBarSolid, s),
            borderRadius: BorderRadius.circular(2.5),
          ),
        ),
      ),
    );
  }
}
