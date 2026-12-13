import 'dart:typed_data';

/// colour_neutralise — OPTIONAL, ESTIMATED neutralisation of scan colours.
///
/// The measurement behind it (Room_2 real capture, chroma read exactly like
/// the app's colour path — BT.601 full-range YCbCr, centred 128): the camera
/// image itself is warm in the mid and dark tones — Cb −9.5, Cr +6.3 relative
/// to neutral — while highlights sit near neutral. The mesh faithfully carries
/// that cast (median vertex colour (119, 107, 93)). Cancelling that offset
/// turns the typical colour into about (110, 108, 110) — near neutral.
///
/// There is NO neutral reference (grey card, known-white surface) in the
/// data, so this correction is an ESTIMATE: it assumes a typical surface in
/// the room is neutral. The owner decision (DECISIONS.md R27) is "as seen"
/// by default — colours stay exactly as the camera saw them — with ONE
/// opt-in switch that applies this estimate to the SAVED mesh's vertex
/// colours. The live scan view is unaffected: it always shows the camera's
/// own colours.
///
/// HOW the cast is cancelled (the estimate's exact shape): each pixel's
/// chroma deviation (Cb−128, Cr−128) loses its component along the measured
/// cast direction o = (−9.5, +6.3) — a projection, not a blind counter-shift:
///
///   c' = c − ( (c·o) / (o·o) ) o          (c = (Cb−128, Cr−128))
///
/// On the colour the measurement was taken from this is exactly the
/// report's cancellation: (119, 107, 93) → (110, 108, 110). And it never
/// invents colour: a pixel already ON the neutral axis has no component
/// along the cast and stays exactly where it was (any grey v,v,v is
/// unchanged), saturation never increases, and the perpendicular hue
/// components pass through untouched. A constant counter-shift would do the
/// opposite — it would push every true grey off-axis by up to ~17 steps.
///
/// The step is deliberately small, pure and reversible-in-form: one fixed
/// operator, applied in ONE place at processing time
/// ([ScanProcessor.process], `neutraliseColour: true`) so the saved mesh and
/// every export built from it (OBJ, PLY, GLB, LAS/E57, review bundle) carry
/// the same corrected colours. Uncoloured vertices stay uncoloured: a mesh
/// with no colour buffer is returned untouched (no colours are invented),
/// and a vertex whose alpha is 0 — the "no colour here" marker — keeps its
/// RGB. The uncorrected native colours remain archived in the scan's
/// `raw_mesh.stm1` / `raw_cloud.stc1` artifacts.

/// The measured warm cast in the camera image's mid and dark tones, as
/// chroma offsets from neutral (centred 128, BT.601 full-range): Cb −9.5,
/// Cr +6.3. This vector IS "the applied offset" the scan record states.
const double colourNeutralCastCb = -9.5;
const double colourNeutralCastCr = 6.3;

/// One applied colour neutralisation: the measured cast that was removed.
/// Plain immutable data so it can ride the scan's process metrics
/// (scan.json) and the reports verbatim.
class ColourNeutralisation {
  const ColourNeutralisation({
    required this.castCb,
    required this.castCr,
  });

  /// The measured cast component along Cb (chroma units from neutral).
  final double castCb;

  /// The measured cast component along Cr.
  final double castCr;

  /// The estimate the app actually applies (the measured mid/dark-tone
  /// cast, cancelled).
  static const ColourNeutralisation measured = ColourNeutralisation(
    castCb: colourNeutralCastCb,
    castCr: colourNeutralCastCr,
  );

  /// The keys written into the scan's process metrics JSON when the
  /// correction was applied — the per-scan record that scan.json, the review
  /// bundle and the reports read. Absent = the scan is "as seen".
  Map<String, Object> toMetricsJson() => {
        'colourNeutralised': true,
        'colourCbOffset': castCb,
        'colourCrOffset': castCr,
      };

  /// The honest one-line note for the Report tab, the PDF and the review
  /// bundle: what was done, the applied offset, and the assumption it
  /// rests on.
  String get note =>
      'Neutralised by estimate — measured warm cast removed (chroma offset '
      'Cb ${_signed(castCb)}, Cr ${_signed(castCr)}); assumes a typical '
      'surface in the room is neutral.';

  static String _signed(double v) =>
      '${v >= 0 ? '+' : ''}${v.toStringAsFixed(1)}';
}

/// Rewrite [colors] (vCount*4 RGBA) with the measured warm cast cancelled.
///
/// Pure and non-destructive: the input buffer is never written; the result
/// is a NEW buffer with corrected RGB per vertex, alpha preserved. An EMPTY
/// input comes back as the SAME empty buffer — a mesh without colours gains
/// none. Vertices with alpha 0 (no colour here) keep their RGB untouched.
/// Every channel is clamped to 0..255 — cancelling the cast can push an
/// extreme colour out of gamut, and the clamp is the honest edge of that.
Uint8List neutraliseVertexColours(
  Uint8List colors, {
  ColourNeutralisation n = ColourNeutralisation.measured,
}) {
  if (colors.isEmpty) return colors;
  final oCb = n.castCb, oCr = n.castCr;
  final oNorm = oCb * oCb + oCr * oCr;
  if (oNorm == 0) return Uint8List.fromList(colors); // nothing measured: no-op
  final out = Uint8List.fromList(colors);
  for (var i = 0; i + 3 < out.length; i += 4) {
    if (out[i + 3] == 0) continue; // uncoloured vertex — nothing to correct
    final r = out[i].toDouble();
    final g = out[i + 1].toDouble();
    final b = out[i + 2].toDouble();

    // BT.601 full-range RGB → YCbCr (the exact inverse of the app's colour
    // decode), cancel the measured cast component, then back to RGB.
    final y = 0.299 * r + 0.587 * g + 0.114 * b;
    final dcb = -0.168736 * r - 0.331264 * g + 0.5 * b; // Cb − 128
    final dcr = 0.5 * r - 0.418688 * g - 0.081312 * b; // Cr − 128
    final k = (dcb * oCb + dcr * oCr) / oNorm;
    final cb2 = 128 + dcb - k * oCb;
    final cr2 = 128 + dcr - k * oCr;

    out[i] = _clamp(y + 1.402 * (cr2 - 128));
    out[i + 1] =
        _clamp(y - 0.344136 * (cb2 - 128) - 0.714136 * (cr2 - 128));
    out[i + 2] = _clamp(y + 1.772 * (cb2 - 128));
  }
  return out;
}

int _clamp(double v) {
  final r = v.round();
  return r < 0 ? 0 : (r > 255 ? 255 : r);
}
