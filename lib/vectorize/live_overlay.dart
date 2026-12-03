import 'dart:typed_data';

import 'plane_objects.dart';

/// vectorize/live_overlay — the Phase 3 live-overlay WIRE PAYLOAD
/// (docs/VECTORIZE-BRIEF.md, Phase 3): the provisional objects published by
/// the Phase 2 worker, packed for the native capture view's overlay renderer
/// (the `setLiveOverlay` method on the `structura/capture` channel, Android
/// only — iOS is deferred).
///
/// The contract with the native side:
///   • `points`   — Float32List of XYZ triples in the scan world frame,
///                  concatenated per object in fit order;
///   • `counts`   — Int32List, outline vertices per object;
///   • `classCodes` — Int32List per object (0 ground, 1 road, 2 wall,
///                  3 sheetPile, 4 unclassifiedPlane);
///   • `alphas`   — Float32List per object, 0..1 opacity (confidence,
///                  × [kLiveOverlayStaleAlphaFactor] when stale — the ONE
///                  global dimmer is `LiveOverlayCodec.OVERLAY_ALPHA` in
///                  FusionCore.kt on the native side, NOT applied here);
///   • empty `points` → the native side CLEARS the overlay; mismatched
///     lengths answer PlatformException('invalid-overlay').
///
/// Deterministic, pure, never throws: objects that cannot be drawn
/// (non-provisional, fewer than three outline vertices, non-finite
/// coordinates) are skipped, never crash the capture session. No Flutter
/// imports — isolate-safe like every module under lib/vectorize/.

// ── thresholds (unvalidated until device-tested) ─────────────────────────────

/// Additional factor on a STALE object's alpha (tracking lost or a loop-seam
/// refit pending): dimmed, still visible — detect + disclose, never hide.
/// Unvalidated until device-tested.
const double kLiveOverlayStaleAlphaFactor = 0.35;

/// Region-change staleness (drift handling 4a): an object whose inlierCount
/// changed between consecutive fits by MORE than this fraction (relative to
/// the earlier count) is labelled "updated" in the Details panel — the part
/// of the grid it covers changed beyond the threshold. It stays (kept, not
/// dropped) and is NOT dimmed; the label is the disclosure. Unvalidated until
/// device-tested.
const double kLiveOverlayUpdatedRelativeChange = 0.25;

/// Loop-seam threshold (drift handling 4b): when the loop-closure event
/// reports a seam offset ABOVE this (metres), all live objects are marked
/// stale, the next snapshot re-fits WITHOUT the warm start, and one guidance
/// line names the seam. At or below it, closure is disclosed through the
/// existing Details/report rows only — nothing goes stale. Unvalidated until
/// device-tested.
const double kLiveOverlayLoopSeamDriftMeters = 0.10;

/// Minimum outline vertices for a drawable object (a closed outline needs at
/// least a triangle).
const int kLiveOverlayMinOutlineVertices = 3;

/// The aim-to-fit preview's opacity: FIXED (confidence-independent — a
/// preview that only appears once it is confident would not be "instant")
/// and stronger than most live-fit confidences, so a recognised surface pops
/// the moment the user points at it. Unvalidated until device-tested.
const double kLiveOverlayAimAlpha = 0.9;

// ── payload ──────────────────────────────────────────────────────────────────

/// The packed overlay frame for the native renderer: one payload per sent
/// update (throttled to at most one per live fit). Immutable buffers; never
/// written after construction.
class LiveOverlayPayload {
  LiveOverlayPayload({
    required this.points,
    required this.counts,
    required this.classCodes,
    required this.alphas,
  });

  /// An empty payload — the native CLEARS the overlay when it arrives.
  factory LiveOverlayPayload.empty() => LiveOverlayPayload(
        points: Float32List(0),
        counts: Int32List(0),
        classCodes: Int32List(0),
        alphas: Float32List(0),
      );

  /// XYZ triples in the scan world frame, concatenated per object.
  final Float32List points;

  /// Outline vertices per object (parallel to [classCodes]/[alphas]).
  final Int32List counts;

  /// Class code per object (see the module doc).
  final Int32List classCodes;

  /// Opacity per object, 0..1: the fit confidence, ×
  /// [kLiveOverlayStaleAlphaFactor] when the object is stale. The single
  /// GLOBAL dimmer is the native renderer's `LiveOverlayCodec.OVERLAY_ALPHA`
  /// (FusionCore.kt) — deliberately NOT applied here, so the two factors
  /// cannot compound into invisibility.
  final Float32List alphas;

  /// True when nothing is drawn — a send of this clears the native overlay.
  bool get isEmpty => counts.isEmpty;

  /// The exact argument map for the `setLiveOverlay` method call.
  Map<String, Object> toChannelArgs() => {
        'points': points,
        'counts': counts,
        'classCodes': classCodes,
        'alphas': alphas,
      };
}

/// The injectable live-overlay sender: [CaptureChannel.setLiveOverlay] in
/// production; widget tests record payloads with a stand-in instead of
/// touching a platform channel. Defined here so the pure module stays the
/// single description of the wire contract.
typedef LiveOverlaySender = Future<void> Function(LiveOverlayPayload payload);

// ── the builder ──────────────────────────────────────────────────────────────

/// Pack [objects] (the live fit's provisional objects, in fit order) into an
/// overlay payload. Per object: its closed outline in the scan world frame,
/// its class code, and alpha = confidence, times
/// [kLiveOverlayStaleAlphaFactor] when the object's id is in [staleIds]
/// (staleness is per object — tracking-lost dims ALL, a seam refit dims all
/// likewise). The one GLOBAL dimmer lives on the native side
/// (`LiveOverlayCodec.OVERLAY_ALPHA`, FusionCore.kt): this payload carries
/// the raw per-object opacity so the factors cannot compound.
///
/// [aimObject] — the aim-to-fit preview (lib/vectorize/live_aim.dart) — is
/// appended LAST (drawn on top of the fitted objects) at the fixed
/// [kLiveOverlayAimAlpha], never dimmed: it is refreshed from the newest
/// snapshot at every accepted live event, so a stale aim never lingers. The
/// aim never replaces the fitted objects; it is a preview. Null (nothing
/// aimed at, or a build without the camera-pose keys) draws nothing extra.
///
/// Skipped, deterministically and silently: non-provisional objects (the
/// overlay draws the LIVE picture only), objects with fewer than
/// [kLiveOverlayMinOutlineVertices] outline vertices, and any outline with a
/// non-finite coordinate. An empty result means the native overlay clears.
LiveOverlayPayload buildLiveOverlay(
  Iterable<PrimitiveObject> objects, {
  Set<String> staleIds = const {},
  PrimitiveObject? aimObject,
}) {
  final points = <double>[];
  final counts = <int>[];
  final classCodes = <int>[];
  final alphas = <double>[];

  // Shared drawability gate: a closed outline of finite scan-frame points,
  // or nothing. Never throws.
  void draw(PrimitiveObject o, double alpha) {
    final outline = o.outline;
    if (outline.length < kLiveOverlayMinOutlineVertices) return;
    for (final p in outline) {
      if (!p.x.isFinite || !p.y.isFinite || !p.z.isFinite) return;
    }
    for (final p in outline) {
      points.addAll([p.x, p.y, p.z]);
    }
    counts.add(outline.length);
    classCodes.add(_classCode(o.cls));
    alphas.add(alpha.clamp(0.0, 1.0).toDouble());
  }

  for (final o in objects) {
    if (!o.provisional) continue;
    var confidence = o.confidence;
    if (!confidence.isFinite) confidence = 0.0;
    var alpha = confidence.clamp(0.0, 1.0).toDouble();
    if (staleIds.contains(o.id)) {
      alpha = (alpha * kLiveOverlayStaleAlphaFactor).clamp(0.0, 1.0);
    }
    draw(o, alpha);
  }
  final aim = aimObject;
  if (aim != null && aim.provisional) draw(aim, kLiveOverlayAimAlpha);

  return LiveOverlayPayload(
    points: Float32List.fromList(points),
    counts: Int32List.fromList(counts),
    classCodes: Int32List.fromList(classCodes),
    alphas: Float32List.fromList(alphas),
  );
}

/// Class code per the native contract. Explicit (not the enum index) so the
/// wire values are pinned: 0 ground, 1 road, 2 wall, 3 sheetPile,
/// 4 unclassifiedPlane, 5 ceiling. Exhaustive on purpose — a new
/// [VectorClass] member must extend this mapping AND the native side
/// together.
int _classCode(VectorClass cls) => switch (cls) {
      VectorClass.ground => 0,
      VectorClass.road => 1,
      VectorClass.wall => 2,
      VectorClass.sheetPile => 3,
      VectorClass.unclassifiedPlane => 4,
      VectorClass.ceiling => 5,
    };

// ── region-change staleness ──────────────────────────────────────────────────

/// The ids of [current] objects whose inlierCount changed between the
/// [previous] fit and this one by more than
/// [kLiveOverlayUpdatedRelativeChange] (relative to the earlier count — the
/// region an object covers moved beyond the threshold). Objects absent from
/// [previous] are new and never "updated"; a previous count of 0 with a
/// non-zero count now is the maximal change. Pure and deterministic.
Set<String> liveOverlayUpdatedIds(
  List<PrimitiveObject> previous,
  List<PrimitiveObject> current,
) {
  final before = <String, int>{for (final o in previous) o.id: o.inlierCount};
  final updated = <String>{};
  for (final o in current) {
    final was = before[o.id];
    if (was == null) continue; // new since the last fit — nothing to compare
    final change = was > 0
        ? (o.inlierCount - was).abs() / was
        : (o.inlierCount > 0 ? 1.0 : 0.0);
    if (change > kLiveOverlayUpdatedRelativeChange) updated.add(o.id);
  }
  return updated;
}
