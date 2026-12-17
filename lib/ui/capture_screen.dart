import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show PlatformViewHitTestBehavior;
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:vector_math/vector_math_64.dart' show Vector3;

import '../capture/capture_channel.dart';
import '../capture/capture_preset.dart';
import '../capture/coverage.dart';
import 'coverage_bars.dart';
import 'coverage_compass.dart';
import 'coverage_guidance.dart';
import 'capture_setup_sheet.dart'
    show accessDeniedSnackBarDuration, openSettingsSnackBarAction;
import 'export_location_sheet.dart';
import '../export/export_service.dart';
import '../export/exporters.dart' show ExportFormat, ExportFormatMeta;
import '../mesh/colour_neutralise.dart';
import '../mesh/scan_processor.dart';
import '../model/scan.dart';
import '../storage/scan_store.dart';
import '../vectorize/coverage_verdict.dart';
import '../vectorize/live_aim.dart';
import '../vectorize/live_fit.dart';
import '../vectorize/live_fit_isolate.dart';
import '../vectorize/live_overlay.dart';
import '../vectorize/plane_objects.dart' show PrimitiveObject, VectorClass;
import 'review_screen.dart';
import 'theme.dart';

/// HUD accent colours. Fixed values, deliberately not theme-derived: they sit
/// over the live camera feed, which can be any brightness regardless of the
/// app theme.
const Color _hudBlue = Color(0xFF4CC2FF);
const Color _hudGreen = Color(0xFF33CC88);
const Color _hudAmber = Color(0xFFFFB454);
const Color _hudRed = Color(0xFFFF5D5D);

/// Opaque-dark panel colour for cards floating over the camera feed.
const Color _hudPanel = Color(0xF00A0C10);

/// Voxel-grid headroom warnings, shown on the HUD (above the controls) while
/// the native grid fills up. One message at a time — the full-cap message
/// wins when both conditions hold. Fixed strings, so the line never flickers
/// between wordings while a condition persists.
const String _voxelAlmostFullWarning =
    'Scan almost full — distant or new areas may be missed. '
    'Finish soon or scan a smaller area.';
const String _voxelFullWarning =
    'Scan is full — new geometry is no longer being added. Finish the scan.';

/// The stabilising-phase guidance: shown from capture start until the
/// stabilising window ([kStabilisationDuration] of continuously tracked
/// recording) completes. Frames keep integrating throughout — this is
/// guidance + timer only, never native behaviour.
const String kStabilisingGuidance =
    'Move the phone slowly sideways until tracking is stable';

/// How long the typed capture state must have been `recording` —
/// continuously — before the elapsed clock and the recorded time start.
/// Tracking loss during the window restarts it. See
/// [_CaptureScreenState._stabilising].
const Duration kStabilisationDuration = Duration(milliseconds: 1500);

/// The stalled-scan guidance: shown when the captured amount has not grown
/// for [kStallGuidanceAfterNoGrowth] while recording with normal tracking —
/// the user has stopped moving or keeps pointing at a surface that is
/// already fused. Deliberately honest: it never claims the scan is complete
/// or that anything specific is missing, it only says what is true (nothing
/// new was captured) and what to do (move to somewhere unscanned).
const String kStalledScanGuidance =
    'No new surface for a while — move slowly toward an area you have not '
    'scanned yet.';

/// How long the captured amount may stay flat (while recording, tracking
/// normal) before [kStalledScanGuidance] shows. Starting value, not yet
/// validated on a device: long enough that a slow pan over one wall — whose
/// count still creeps up a few units now and then — never trips it, short
/// enough that a genuinely frozen scan is told within a few breaths.
///
/// The signal is [CaptureEvent.vertexCount] growth, compared WITHIN one
/// session: any increase means new geometry was fused, on every platform.
/// The absolute meaning differs (Android reports fused voxels, iOS mesh
/// vertices), but that never matters here — only the delta is read, never a
/// threshold on the absolute value. Frame counters were rejected: `frameCount`
/// and the milestone-8 counters (`acquired`, `integrated`, …) keep rising
/// while the phone points at already-captured geometry, so their deltas
/// measure liveness, not new surface — and those counters are absent on iOS
/// builds anyway. Coverage estimates only move in coarse steps and saturate.
const Duration kStallGuidanceAfterNoGrowth = Duration(seconds: 12);

/// The aim-to-fit prompt: the aim line shown while the live preview has
/// nothing to recognise (no surface in the aim cylinder, or too few points).
const String _aimPromptLine = 'Point at a surface to recognise it';

/// The scan-area-full marker label: the pill under the status chip while the
/// fused voxel grid sits at its hard cap (Android; other builds never send
/// the cap state, so the marker never shows there). The wording mirrors the
/// [_voxelFullWarning] guidance line — one state, two surfaces.
const String _scanAreaFullMarker = 'Scan area full';

/// The warning line for the current grid state: [_voxelFullWarning] once the
/// cap was hit, [_voxelAlmostFullWarning] from 80% fill, null below the
/// threshold (and always null when the build reports no fill at all).
String? voxelGridWarning({double? voxelFill, required bool voxelCapReached}) {
  if (voxelCapReached) return _voxelFullWarning;
  final fill = voxelFill;
  if (fill == null || fill < 0.8) return null;
  return _voxelAlmostFullWarning;
}

/// The capture session state machine. Every UI transition goes through
/// [capturePhaseTransition] — the single legal-transition table — and every
/// control's enabled/visible state derives from the phase:
///
///   preparing → choosing → starting → recording ⇄ paused → finishing →
///        │          │          │          │        │          │   (navigation)
///        │          │          └──────────┴────────┴──────────┴→ error →
///        │          │                                          Retry → starting
///        │          │                                          Close  → exit
///        └──────────┴→ (no preset: chooser; preset: straight to starting)
///
/// A session is only ever live through `starting → recording`, and every path
/// out of `starting`/`finishing` either advances or lands in [CapturePhase.error]
/// — the screen cannot get stuck in a transient state. A failed finish lands
/// in `error` (never back to a live-scan look): the native side closes ARCore
/// during every finalization, so the session is genuinely gone.
///
/// A failed SAVE after a successful finish is deliberately different and
/// lives OUTSIDE the phase table (a failed write is not a failed capture):
/// the phase stays in `finishing` and the screen shows the explicit unsaved
/// state (`_unsavedScan` — Retry the save / Export the mesh / Discard). It
/// navigates nowhere until the save succeeds (→ review) or the user
/// discards, so one failed write can never lose a finished scan.
///
/// Finish is a CHECKPOINT, not an end: the channel call extracts the mesh
/// and auto-saves it while the native session, camera and voxel grid stay
/// alive, and the review opens on top. From the review the user can go back
/// to `recording` on the SAME session (`checkpointContinued` — no new start
/// generation; clock, counters and status survive), and only Done /
/// Scan again (native `finish` finalizes) or Discard (native `cancel`)
/// actually close it. Whether the offer exists at all is decided by a
/// `resume()` probe after each saved checkpoint: simulate mode and a
/// session that died under the review both answer false, so the review
/// never promises a continuation that is not actually possible.
///
/// On success the finished scan opens [ReviewScreen] ON TOP of this route;
/// the review outcome is popped back to the library as a
/// [CaptureScreenResult] (`scanAgain` → the home screen reopens the setup
/// sheet immediately).
///
/// Backgrounding while live (starting/recording/paused) cancels the session
/// exactly once — see `didChangeAppLifecycleState`.
enum CapturePhase {
  /// Camera permission check in flight; nothing else is reachable yet.
  preparing,

  /// The inline Room/Object chooser — only reachable when no preset was
  /// supplied; a preset skips straight to [starting].
  choosing,

  /// `CaptureChannel.start` in flight. Only Close is live.
  starting,

  /// Live session, integrating depth frames.
  recording,

  /// Live session paused by the user; geometry and the elapsed clock freeze.
  paused,

  /// `CaptureChannel.checkpoint` (extract + save + review) in flight; from
  /// here the session ends one way or the other — review navigation on
  /// success, [error] on failure. The ONE way back is a live checkpoint:
  /// [CaptureAction.checkpointContinued] returns to [recording] on the same
  /// session when the review offered Continue scanning and the user took it.
  finishing,

  /// A channel call threw (start, pause, resume or finish). Offers Retry
  /// (a fresh start generation) and Close.
  error,
}

/// What the capture screen hands back to the route that pushed it (the home
/// library) when the session ends. The value travels as this route's pop
/// result. After a successful save the user first moves through
/// [ReviewScreen]: `done`/`discarded` simply return to the library, while
/// `scanAgain` makes the home screen reopen the capture setup sheet straight
/// away. The review's `continueScanning` outcome never leaves this screen —
/// it returns to the recording phase on the same live checkpoint session.
enum CaptureScreenResult {
  /// Reviewed and kept — back at the library.
  done,

  /// Deleted from review — back at the library, nothing stored.
  discarded,

  /// The user wants another capture right away: the home screen reopens the
  /// setup sheet (same real/simulated path as the original entry).
  scanAgain,
}

/// Events the capture UI feeds into the phase machine.
enum CaptureAction {
  /// Camera permission granted and no preset: show the inline chooser.
  choose,

  /// The user (or a supplied preset) asked capture to start.
  startRequested,

  /// The channel start call completed.
  started,

  /// A channel call threw (start, pause, resume or finish).
  failed,

  /// Pause requested. Optimistic: the phase moves first, then the channel.
  pause,

  /// Resume requested. Optimistic like [pause].
  resume,

  /// Finish requested — only honoured from recording/paused with geometry on
  /// the field.
  finishRequested,

  /// The user chose "Continue scanning" on the review of a saved checkpoint:
  /// back to [CapturePhase.recording] on the SAME native session — no new
  /// start generation. Only honoured from [CapturePhase.finishing].
  checkpointContinued,
}

/// The pure capture-phase transition table. Unsupported (current, action)
/// combinations are explicit no-ops that keep [current]: the UI never
/// dispatches them, and the table says so instead of throwing mid-scan.
///
/// [hasGeometry] gates [CaptureAction.finishRequested]: an empty field rejects
/// finish (the UI asks the user what to do instead of silently archiving an
/// empty scan).
CapturePhase capturePhaseTransition(
  CapturePhase current,
  CaptureAction action, {
  bool hasGeometry = true,
}) {
  const startable = {
    CapturePhase.preparing,
    CapturePhase.choosing,
    CapturePhase.error,
  };
  const failable = {
    CapturePhase.starting,
    CapturePhase.recording,
    CapturePhase.paused,
    CapturePhase.finishing,
  };
  const finishable = {CapturePhase.recording, CapturePhase.paused};
  return switch (action) {
    CaptureAction.choose =>
      current == CapturePhase.preparing ? CapturePhase.choosing : current,
    CaptureAction.startRequested =>
      startable.contains(current) ? CapturePhase.starting : current,
    CaptureAction.started =>
      current == CapturePhase.starting ? CapturePhase.recording : current,
    CaptureAction.failed =>
      failable.contains(current) ? CapturePhase.error : current,
    CaptureAction.pause =>
      current == CapturePhase.recording ? CapturePhase.paused : current,
    CaptureAction.resume =>
      current == CapturePhase.paused ? CapturePhase.recording : current,
    CaptureAction.finishRequested => finishable.contains(current) && hasGeometry
        ? CapturePhase.finishing
        : current,
    CaptureAction.checkpointContinued =>
      current == CapturePhase.finishing ? CapturePhase.recording : current,
  };
}

/// The HUD status chip states. Icon and text always travel together — the
/// chip never relies on colour alone.
///
/// [trackingLost] is the typed-native name for the same condition the legacy
/// string mapping calls [limitedTracking] ("Waiting for motion tracking…");
/// both render identically — see [_StatusChip._visuals].
enum CaptureStatusKind {
  starting,
  recording,
  limitedTracking,
  trackingLost,
  waitingForDepth,
  paused,
  finishing,
  error,
}

/// Pure mapping from the TYPED native capture state (the `state` field on the
/// event, a [CaptureState] name from the Android plugin) to a chip state.
/// `limitedTracking` is the iOS ARKit LIMITED tracking state — Android never
/// reports it, and it renders as the same "Limited tracking" chip as
/// `trackingLost`. Returns null for "busy" (non-fatal worker/preview notices
/// that must never move the chip), and for null/unknown names (older native
/// builds) — the caller then falls back to [captureStatusKindFromNative].
CaptureStatusKind? captureStatusKindFromState(String? state) => switch (state) {
      'starting' => CaptureStatusKind.starting,
      'recording' => CaptureStatusKind.recording,
      'waitingForDepth' => CaptureStatusKind.waitingForDepth,
      'trackingLost' => CaptureStatusKind.trackingLost,
      'limitedTracking' => CaptureStatusKind.limitedTracking,
      'paused' => CaptureStatusKind.paused,
      'error' => CaptureStatusKind.error,
      _ => null, // "busy", null, or a name this build doesn't know
    };

/// The tracking state in words for the absolute-coverage guidance line (I04)
/// — the same facts the status chip shows, as lower-case words that read
/// inside a `·`-separated sentence. Pure; unit-testable without widgets.
String coverageTrackingWords(CaptureStatusKind kind) => switch (kind) {
      CaptureStatusKind.starting => 'starting',
      CaptureStatusKind.recording => 'tracking ok',
      CaptureStatusKind.limitedTracking => 'limited tracking',
      CaptureStatusKind.trackingLost => 'tracking lost',
      CaptureStatusKind.waitingForDepth => 'waiting for depth',
      CaptureStatusKind.paused => 'paused',
      CaptureStatusKind.finishing => 'finishing',
      CaptureStatusKind.error => 'error',
    };

/// Pure mapping from a raw native status line (the `status(...)` strings in
/// ArDepthRenderer) to a chip state. Case-insensitive; anything unknown falls
/// back to neutral [CaptureStatusKind.recording] — the raw string is still
/// shown verbatim in the Details panel.
CaptureStatusKind captureStatusKindFromNative(String? nativeStatus) {
  final s = (nativeStatus ?? '').toLowerCase();
  if (s.contains('failed') || s.contains('unavailable')) {
    return CaptureStatusKind.error;
  }
  if (s.contains('starting')) return CaptureStatusKind.starting;
  if (s.contains('waiting for depth')) return CaptureStatusKind.waitingForDepth;
  if (s.contains('waiting for motion tracking')) {
    return CaptureStatusKind.limitedTracking;
  }
  return CaptureStatusKind.recording;
}

/// The chip state for the whole HUD: UI phases win (paused/finishing/error/
/// starting are OUR states, not native lines); while recording the native
/// TYPED state decides what to surface, falling back to the raw native line
/// only when no typed state is present or it doesn't parse ("busy", unknown).
CaptureStatusKind captureStatusKind(
  String? nativeStatus, {
  String? state,
  required CapturePhase phase,
}) =>
    switch (phase) {
      CapturePhase.starting => CaptureStatusKind.starting,
      CapturePhase.paused => CaptureStatusKind.paused,
      CapturePhase.finishing => CaptureStatusKind.finishing,
      CapturePhase.error => CaptureStatusKind.error,
      _ => captureStatusKindFromState(state) ??
          captureStatusKindFromNative(nativeStatus),
    };

/// One stable, actionable guidance line for a chip state (null: say nothing).
/// Deliberately coarse — "move slowly sideways" — never directional commands
/// like "pan left"/"turn around" that flicker as the user moves.
String? captureGuidance(CaptureStatusKind kind) => switch (kind) {
      CaptureStatusKind.starting => 'Point at a surface and move slowly',
      CaptureStatusKind.waitingForDepth =>
        'Move slowly sideways until depth starts',
      CaptureStatusKind.limitedTracking ||
      CaptureStatusKind.trackingLost =>
        'Move slowly sideways to keep tracking',
      CaptureStatusKind.recording =>
        'Move slowly sideways to cover every surface',
      CaptureStatusKind.paused ||
      CaptureStatusKind.finishing ||
      CaptureStatusKind.error =>
        null,
    };

/// Hysteresis for the HUD guidance line. [coverageGuidance] is pure and
/// per-event: as sectors/yaw shift, its top-priority sentence can flip
/// between candidates on consecutive progress events, which reads as
/// flicker. The stabilizer delays a SWITCH: a candidate sentence is only
/// adopted after it arrived identically twice in a row — the currently
/// shown sentence stays until then. Null clears the line the same way
/// (two consecutive nulls). [reset] forgets everything at a session
/// restart so the previous scan's line can never leak into the next one.
class GuidanceStabilizer {
  String? _shown;
  String? _pending;
  int _pendingCount = 0;

  /// The sentence currently shown (null: none yet).
  String? get current => _shown;

  /// Feed one freshly computed candidate; returns the sentence to display.
  String? update(String? candidate) {
    if (candidate == _shown) {
      _pending = null;
      _pendingCount = 0;
      return _shown;
    }
    if (candidate == _pending) {
      _pendingCount++;
    } else {
      _pending = candidate;
      _pendingCount = 1;
    }
    if (_pendingCount >= 2) {
      _shown = _pending;
      _pending = null;
      _pendingCount = 0;
    }
    return _shown;
  }

  /// Session restart: forget the shown and the pending sentence.
  void reset() {
    _shown = null;
    _pending = null;
    _pendingCount = 0;
  }
}

/// Elapsed-session clock formatting as `m:ss` (e.g. `1:23`).
String formatCaptureElapsed(Duration elapsed) {
  final minutes = elapsed.inMinutes;
  final seconds = elapsed.inSeconds % 60;
  return '$minutes:${seconds.toString().padLeft(2, '0')}';
}

/// Compact counter formatting kept from the old coverage chip (`1234` →
/// `1.2k`).
String _fmt(int n) => n >= 1000 ? '${(n / 1000).toStringAsFixed(1)}k' : '$n';

/// "N planes fitted live: G ground, W walls, U other" — the provisional
/// objects summary for the Details panel (live fitting on only). G/W count
/// ground and wall classes; everything else (unclassified planes, road
/// tags) counts as other.
String liveObjectsSummary(List<PrimitiveObject> objects) {
  var ground = 0, walls = 0, other = 0;
  for (final o in objects) {
    switch (o.cls) {
      case VectorClass.ground:
        ground++;
      case VectorClass.wall || VectorClass.sheetPile:
        walls++;
      // A ceiling is a measured surface of its own — counted here with the
      // "other" planes, as in the report's vector summary.
      case VectorClass.ceiling ||
          VectorClass.road ||
          VectorClass.unclassifiedPlane:
        other++;
    }
  }
  return '${objects.length} planes fitted live: '
      '$ground ground, $walls walls, $other other';
}

/// The one-shot loop-seam guidance line (Phase 3 drift handling, live
/// fitting on): the MEASURED seam offset in centimetres, with what happens
/// to the affected objects. Shown once per closure above the ordinary
/// guidance, until the forced re-fit lands. Fixed wording, so the line
/// cannot flicker between phrasings while the seam persists.
String liveOverlaySeamGuidance(double driftMeters) =>
    'Loop closed: the scan’s ends are ${(driftMeters * 100).toStringAsFixed(0)} cm '
    'apart — objects near the seam are being refitted.';

/// The default live-overlay sender (Phase 3): the capture channel's
/// `setLiveOverlay`, which swallows MissingPluginException (iOS / old
/// builds) and logs PlatformException once — the HUD never breaks on it.
/// Top-level so the widget's default parameter value is a constant.
Future<void> _defaultLiveOverlaySender(LiveOverlayPayload payload) =>
    CaptureChannel.instance.setLiveOverlay(payload);

/// Live capture. Shows the native AR camera + depth-mesh overlay behind a
/// fixed-dark HUD: a status chip (icon + text), the primary metric (vertices
/// + elapsed), one guidance line, and Pause/Finish controls.
///
/// The native side owns the AR camera surface (a platform view); this screen
/// is the HUD over it plus the session controls. An optional [preset] (from
/// the setup sheet) skips the inline Room/Object chooser and starts capture
/// with it directly; without a preset the chooser is shown, as before.
///
/// With `preset.liveVectorize` (Room + Android or iOS), live snapshots refit
/// plane objects ~1 Hz and the coverage verdict's reason becomes the single
/// guidance line — see lib/vectorize/live_fit.dart. [liveFitRunner] is the
/// injectable worker (defaults to the background-isolate [runLiveFit]; tests
/// pass a synchronous stand-in). Phase 3 adds the live overlay: each new fit
/// is drawn by the native capture view via `setLiveOverlay`
/// ([liveOverlaySender], injectable like the runner), with drift handling —
/// tracking loss and loop-seam offsets dim the objects and force a clean
/// re-fit (no warm start), and at finish the post-capture plane fit runs so
/// the final objects are authoritative.
///
/// The aim-to-fit preview (lib/vectorize/live_aim.dart) rides the same live
/// stream: every accepted snapshot aims one plane at whatever the camera is
/// pointing at and draws it instantly at a fixed strong alpha — a preview,
/// never a replacement for the fitted objects. Capture itself opens with a
/// stabilising phase: [kStabilisationDuration] of continuously tracked
/// recording guides ("Move the phone slowly sideways…") before the elapsed
/// clock starts; frames integrate throughout.

/// Where the capture screen looks up the documents directory (the opt-in
/// frame recording's `<docs>/recordings/` root lives under it). Production
/// uses the real path-provider API; widget tests inject a temporary
/// directory (the same seam style as RecordingsPanel.directoryProvider).
typedef DocumentsDirectoryProvider = Future<Directory> Function();

class CaptureScreen extends StatefulWidget {
  const CaptureScreen({
    super.key,
    this.preset,
    this.documentsDirectoryProvider,
    this.liveFitRunner = runLiveFit,
    this.liveOverlaySender = _defaultLiveOverlaySender,
  });

  /// Chosen BEFORE this screen opened (the setup sheet). Non-null: capture
  /// starts with it right after the camera permission. Null: the inline
  /// chooser runs first.
  final CapturePreset? preset;

  /// Device-free test seam for the opt-in frame recording: where the
  /// session's `recordings/<ts>/` directory is rooted. Default: the real
  /// documents directory; widget tests inject a temporary directory so the
  /// discard/Done recording cleanup can be proven against real disk.
  final DocumentsDirectoryProvider? documentsDirectoryProvider;

  /// The live-fit worker (Phase 2). Default: a background isolate via
  /// `compute`; widget tests inject a synchronous runner.
  final LiveFitRunner liveFitRunner;

  /// The live-overlay sender (Phase 3). Default: the capture channel's
  /// `setLiveOverlay`; widget tests record payloads with a stand-in.
  final LiveOverlaySender liveOverlaySender;

  @override
  State<CaptureScreen> createState() => _CaptureScreenState();
}

class _CaptureScreenState extends State<CaptureScreen>
    with WidgetsBindingObserver {
  final _channel = CaptureChannel.instance;
  StreamSubscription<CaptureEvent>? _sub;

  /// Elapsed session seconds, driven by the one-second [_elapsedTicker]:
  /// starts at 0 when recording begins, freezes on pause, stops at finish.
  /// A plain counter (not a Stopwatch) matches the one-second granularity the
  /// label displays and is driven by the same timer that repaints it.
  int _elapsedSeconds = 0;
  Timer? _elapsedTicker;

  // ── stabilising phase (guidance + timer only; frames keep integrating) ────
  /// True from capture start until tracking has held continuously for
  /// [kStabilisationDuration]: the HUD shows [kStabilisingGuidance] and the
  /// elapsed clock stays at 0:00. A tracking-lost typed state restarts the
  /// window; pause suspends it (resume restarts it fresh).
  bool _stabilising = false;

  /// The one-shot window timer behind [_stabilising]; restarted on tracking
  /// loss, cancelled on pause/finish/cancel/dispose.
  Timer? _stabiliseTimer;

  /// The captured-amount stall watch (see [kStalledScanGuidance]):
  /// [_stallWatchedCount] is the vertex count a growth must exceed, armed
  /// as a one-shot [_stallTimer] on the first event that fails to exceed it
  /// while [_stallWatchEligible]; once it fires, [_stallGuidanceActive] puts
  /// [kStalledScanGuidance] into the guidance candidate chain (below the
  /// live-fit verdict and the coverage-gap sentences) until growth resumes.
  /// Event-driven like the rest of the guidance: a synthetic stream that
  /// stops (simulate mode) never arms it.
  Timer? _stallTimer;
  bool _stallGuidanceActive = false;
  int _stallWatchedCount = 0;

  /// Seconds since capture START, ticked by the same one-second ticker while
  /// the phase is recording — INCLUDING the stabilising window, where the
  /// recorded elapsed clock has not started yet. The stabilised moment
  /// (below) can only be named against this clock.
  int _sinceStartSeconds = 0;

  /// The session second at which the stabilising window completed — recorded
  /// into the scan's process metrics (`stabilisedSeconds`). Null until (and
  /// forever if the scan finished within) the window.
  int? _stabilisedSeconds;

  int _vertexCount = 0;

  /// Frames actually INTEGRATED into the fused field, from the event counters.
  /// Together with [_vertexCount] this decides whether geometry exists (the
  /// Close / Finish confirmation threshold).
  int _integratedCount = 0;
  String? _status;

  /// The typed native capture state from the latest event (`CaptureEvent.state`
  /// — a CaptureState name). Preferred over [_status] for the chip; cleared on
  /// resume and on a fresh generation so a stale "paused" can never outlive the
  /// resume that ended it.
  String? _statusState;
  String? _appliedConfig;

  /// The TSDF integration strategy the native side actually started with
  /// (from the echoed `startInfo`): "VOXEL_CENTER" means the opt-in
  /// experimental flatter-walls integration is live and the Details panel
  /// says so. Null when the build doesn't report it.
  String? _integrationMode;

  /// Spatial coverage for the compass: eight relative wall-sector scores in
  /// the world frame, floor/ceiling scores, and where the camera points.
  List<double> _sectors = const [];
  double _floorCoverage = 0;
  double _ceilingCoverage = 0;
  double _cameraYawDeg = 0;

  /// Native voxel-grid headroom, from the latest event: fill (0..1) and
  /// whether the hard cap was hit. Null/false when the build doesn't report
  /// them (iOS, older Android) — the HUD then simply never warns. Drives the
  /// one-line grid warning via [voxelGridWarning].
  double? _voxelFill;
  bool _voxelCapReached = false;

  /// Mini-map data, from the latest event: the walked path (flat XZ world
  /// metres, 5 cm cadence, origin at the session start) and the fused grid's
  /// world-metre bounds. Null when the build doesn't send them (iOS, older
  /// Android) — the map and its toggle then never appear. The map is
  /// hideable ([_mapOpen]); a hidden map keeps accumulating data.
  List<double>? _walkPath;
  List<double>? _gridExtent;
  bool _mapOpen = true;

  /// Whether the mini-map has anything to draw: at least one path segment.
  bool get _hasMiniMapData {
    final p = _walkPath;
    return p != null && p.length >= 4;
  }

  /// Absolute coverage (I04): the measured cell evidence, fed from every
  /// world-space geometry batch the events deliver (`incrementalMesh`, and
  /// the live-fit snapshots' `livePoints`). Null until the first batch —
  /// nothing measured, nothing claimed. The grid's staleness rules read the
  /// events' frame count and typed tracking state.
  final CoverageGrid _coverageGrid = CoverageGrid();
  CoverageSummary? _absoluteCoverage;

  /// The latest event's frame count — the "now" the staleness rules compare
  /// against (and the `currentFrame` of the summary computed from it).
  int _lastFrameCount = 0;

  /// Feed one event's geometry into the absolute-coverage grid and refresh
  /// the summary. Both delivered streams are world-space XYZ float triples:
  /// the decimated incremental mesh and (flag ON) the live-fit snapshots.
  /// A typed tracking loss in this event is recorded FIRST, so the summary
  /// computed from it already carries the staleness. Nothing here touches
  /// geometry or guidance steering — measurement only.
  void _updateAbsoluteCoverage(CaptureEvent e) {
    final kind = captureStatusKindFromState(e.state);
    if (kind == CaptureStatusKind.trackingLost ||
        kind == CaptureStatusKind.limitedTracking) {
      _coverageGrid.markTrackingLost(e.frameCount);
    }
    final mesh = e.incrementalMesh;
    if (mesh != null && mesh.positions.isNotEmpty) {
      _coverageGrid.addVertices(mesh.positions, frameCount: e.frameCount);
    }
    final live = e.livePoints;
    if (live != null && live.length >= 3) {
      _coverageGrid.addVertices(live, frameCount: e.frameCount);
    }
    _lastFrameCount = e.frameCount;
    _absoluteCoverage = _coverageGrid.summary(currentFrame: _lastFrameCount);
  }


  // ── live object fitting (Phase 2; only when the preset opted in) ──────────

  /// The opt-in experimental live object fitting, decided on the setup sheet
  /// (Room + Android or iOS). The inline chooser (no preset) never sets it —
  /// default OFF there.
  bool _liveVectorize = false;

  /// The per-app opt-in ESTIMATED colour neutralisation
  /// (ScanStore.colourNeutraliseEnabled, loaded in [_prepare]): when on, the
  /// finished scan's vertex colours are corrected at processing time
  /// ([ScanProcessor.process], `neutraliseColour`), and the applied offsets
  /// are recorded in the scan's process metrics. Default OFF — colours stay
  /// as the camera saw them.
  bool _colourNeutralise = false;

  /// The camera-view surface preview (the scanned snapshot drawn as
  /// room-anchored points across the whole camera view): the user's persisted
  /// choice, loaded in [_prepare], applied after every successful start and
  /// toggled live from the Details panel. Default ON — the feature is on
  /// unless the user switched it off.
  bool _liveSurfacePreview = true;

  /// Whether the live camera image is drawn in the capture view at all: the
  /// user's persisted choice, loaded in [_prepare], applied after every
  /// successful start and toggled live from the Details panel. Default OFF —
  /// capture works from depth + tracking alone, so the view starts as one
  /// neutral dark grey and the image only returns when the user asks for it.
  bool _showCamera = false;

  /// Whether the camera-view surface preview hides scanned points behind
  /// nearer real objects (faded where the phone's live depth shows a nearer
  /// surface): the user's persisted choice, loaded in [_prepare], applied
  /// after every successful start and toggled live from the Details panel.
  /// Default OFF — experimental, and it has never run on a phone.
  bool _pointOcclusion = false;

  /// The occlusion switch exists on Android only — the one platform whose
  /// native renderer draws the surface preview from the phone's live depth
  /// (the same gating as the flatter-walls switch on the setup sheet: never
  /// web, never iOS). The channel call itself is harmless elsewhere (the
  /// missing native method is swallowed).
  bool get _pointOcclusionAvailable =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  /// Whether captures record the SECOND depth map (CONTRACT v2 items D-1e /
  /// D-2): the user's persisted choice, loaded in [_prepare] and read at
  /// every start — iOS sends `recordSmoothedDepth`, Android `recordFullDepth`
  /// (the platform decides the key; both default off natively). Unlike the
  /// view switches this is a start ARGUMENT: a mid-capture flip persists for
  /// the NEXT capture and cannot change the running session's recording.
  bool _recordSecondDepth = false;

  /// The second-depth switch exists on the capture platforms — iOS and
  /// Android (both plugins can honour their key; the same !kIsWeb gate as
  /// the other persisted switches).
  bool get _recordSecondDepthAvailable =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  /// Which start key carries the second-depth recording on THIS platform:
  /// iOS reads its smoothed depth (`recordSmoothedDepth`, ARKit's
  /// `smoothedSceneDepth`); everything that is not Android gets that key
  /// (the capture platforms are iOS and Android only — see
  /// [_recordSecondDepthAvailable]).
  bool get _secondDepthUsesSmoothedKey =>
      defaultTargetPlatform != TargetPlatform.android;

  /// One calm hint over the neutral background: shown only while the camera
  /// image is hidden (the Details switch, default OFF) and nothing has been
  /// measured yet (no frame integrated, no geometry in the field) — the plain
  /// dark surface must not read as a frozen app. The first integrated frame
  /// retires it for the rest of the session; the switch ON hides it too.
  bool get _showCameraHint =>
      _live &&
      !_showCamera &&
      _integratedCount == 0 &&
      _vertexCount == 0;

  /// Stale-snapshot gate: the native side repeats `liveSeq` on ordinary
  /// progress events; only a GREATER sequence may re-fit.
  final LiveSeqGate _liveSeqGate = LiveSeqGate();

  /// The newest snapshot waiting for a fit. Never more than ONE is kept: if
  /// a fit is in flight when the next snapshot arrives, it replaces this and
  /// runs when the current fit lands (drop, don't queue).
  LiveFitInput? _pendingLiveFit;

  /// True while a live fit is in flight on the worker.
  bool _liveFitBusy = false;

  /// The latest fit's PROVISIONAL objects (immutable list). Discarded at
  /// finish — the post-capture Phase 1 fit is authoritative.
  List<PrimitiveObject> _liveObjects = const [];

  /// The verdict computed from [_liveObjects] + the current coverage; null
  /// until the first fit landed (the chip guidance leads before that).
  CoverageVerdict? _liveVerdict;

  /// True once a live fit has completed at least once this session — the
  /// point where the verdict (and its guidance line) takes over from the
  /// chip guidance.
  bool _liveFitLanded = false;

  /// The first elapsed second at which the verdict said "enough" — recorded
  /// into the scan's process metrics so the report can state how long the
  /// scan took. Null until (and forever if never) reached.
  int? _liveEnoughSeconds;

  /// The elapsed second at which the last live fit landed (Details panel).
  int? _lastLiveFitSeconds;

  // ── aim-to-fit preview (live_aim.dart; needs the live snapshot stream) ────

  /// True once an accepted snapshot carried a camera pose + points — the aim
  /// feature is live on this build. The aim HUD line (prompt or result) only
  /// exists after this: an older native build must never be shown a prompt
  /// it cannot answer.
  bool _aimSeen = false;

  /// The current aim preview (null: nothing recognised under the crosshair).
  /// Never part of the fitted objects — a preview drawn at a fixed strong
  /// alpha and discarded with the session.
  PrimitiveObject? _aimObject;

  /// The last aim attempt's selected point count and wall time (Details:
  /// "Aim fit: N points, X ms"). 0 when the attempt selected nothing usable.
  int _aimFitPoints = 0;
  double _aimFitMs = 0;

  // ── live overlay + drift handling (Phase 3; only when the flag opted in) ──

  /// Ids of the live objects currently STALE from a LOOP-SEAM refit — dimmed
  /// on the native overlay (alpha × [kLiveOverlayStaleAlphaFactor]) until
  /// the forced re-fit lands. Tracking loss is deliberately NOT tracked
  /// here: while [_liveTrackingLost] every CURRENT object dims at send time
  /// ([_sendLiveOverlay]), so objects that first appear during a loss are
  /// dimmed too — a frozen id set would let them draw at full opacity.
  /// Per-object "updated" labels are tracked separately ([_liveUpdatedIds])
  /// and never dim.
  Set<String> _overlayStaleIds = const {};

  /// True when the NEXT live fit must run WITHOUT the warm start: tracking
  /// was lost and regained, or a loop seam beyond
  /// [kLiveOverlayLoopSeamDriftMeters] closed — the stale objects must not
  /// seed the re-fit that replaces them.
  bool _refitWithoutWarmStart = false;

  /// True while tracking is lost (`trackingLost` / `limitedTracking` typed
  /// state): all live objects are stale, and the Details panel says
  /// "provisional — tracking lost, refitting" until the forced re-fit lands.
  bool _liveTrackingLost = false;

  /// Ids labelled "updated" in Details: objects whose inlierCount changed
  /// between consecutive fits by more than
  /// [kLiveOverlayUpdatedRelativeChange] — the region they cover moved.
  /// Kept (not dropped, not dimmed); the label is the disclosure.
  Set<String> _liveUpdatedIds = const {};

  /// The one-shot loop-seam guidance line (live fitting on, seam beyond the
  /// threshold): shown above the ordinary guidance until the forced re-fit
  /// lands. Null otherwise.
  String? _seamGuidance;

  /// The directory this session's opt-in frame recording is written to
  /// (`<docs>/recordings/<ts>/`, chosen in [_startCapture]) — needed at
  /// cancel/discard time so a recording no saved scan links to can be
  /// removed instead of orphaned.
  String? _recordDir;

  /// Guidance hysteresis (see [GuidanceStabilizer]): [_stableGuidance] is
  /// the sentence actually on the HUD, switched only when a candidate
  /// repeats across consecutive events.
  final GuidanceStabilizer _guidanceStabilizer = GuidanceStabilizer();
  String? _stableGuidance;
  String? _counters;

  /// Loop-closure seam offset (metres) once the walk returned to its start —
  /// shown in the Details panel and shipped with the scan metadata.
  double? _loopDrift;

  /// Human explanation shown by the error panel (typed or raw failure text).
  String? _errorDetail;

  /// The technical collapsible is hidden by default; the primary metric and
  /// guidance stay unburied.
  bool _detailsOpen = false;

  CapturePhase _phase = CapturePhase.preparing;
  CaptureMode _mode = CaptureMode.room;
  bool _record = false;

  /// Opt-in experimental flatter-walls integration, decided on the setup
  /// sheet (Room + Android only) and carried into the native `start` call.
  /// The inline chooser (no preset) never sets it — default OFF there.
  bool _flatWalls = false;

  /// The Android far-depth distance weight, decided on the setup sheet
  /// (Android only, every mode). Default ON — and ON sends NOTHING on the
  /// start call, so captures made without the sheet keep the exact wire
  /// format of before; only an explicit OFF travels as `distanceWeight:
  /// false` (the exact pre-weight integration). The inline chooser (no
  /// preset) never sets it — the native ON stays.
  bool _distanceWeight = true;
  ProcessStage? _processStage;
  ProcessMetrics? _processMetrics;
  ScanGeo? _scanGeo;

  /// The UNSAVED state, deliberately separate from [CapturePhase] — the phase
  /// table stays pure, and a failed save is not a failed capture. Set when
  /// `ScanStore.save` throws after a successful finish: the processed scan
  /// plus its raw wire blobs stay in memory, the HUD shows the unsaved panel
  /// (Retry the save / Export the mesh / Discard), and nothing navigates
  /// until the save succeeds (→ review) or the user discards. One failed
  /// write can never lose the scan.
  Scan? _unsavedScan;
  Uint8List? _unsavedRawMeshBlob;
  Uint8List? _unsavedRawCloudBlob;

  /// True while an unsaved-scan save (first attempt or Retry) is in flight —
  /// the unsaved panel shows progress instead of a second tappable Retry.
  bool _saveBusy = false;

  /// The saved checkpoint scan while a checkpoint session is live. Its ID is
  /// what keeps a continued scan ONE library entry: [ScanStore.save] writes
  /// into `<root>/<id>/`, so the NEXT checkpoint re-attaches this id
  /// ([_withId] — `Scan.id` is final) and overwrites the previous
  /// checkpoint's entry in place instead of creating a second one. Cleared
  /// when the session is finalized (Done / Scan again) or discarded.
  Scan? _checkpointScan;

  /// True while the native side holds a LIVE checkpoint session (camera,
  /// ARCore session and voxel grid still running behind a saved scan).
  /// Probed with `CaptureChannel.resume()` after each saved checkpoint and
  /// re-probed before honouring Continue scanning; false in simulate mode
  /// and whenever the session is gone. Drives the review's "Continue
  /// scanning" offer and the dispose guard that never leaks a live session.
  bool _checkpointLive = false;

  /// The same share/export pipeline the viewer screen uses, driven directly
  /// from the in-memory scan when persistence failed.
  final ExportService _export = ExportService();

  /// Geometry exists when the live field has vertices OR any frame was
  /// integrated.
  bool get _geometryExists => _vertexCount > 0 || _integratedCount > 0;

  bool get _live => switch (_phase) {
        CapturePhase.preparing || CapturePhase.choosing => false,
        _ => true,
      };

  /// True once this screen closed its native session itself — cancel on
  /// Close / a confirmed back gesture / Discard, finish on Done — or found
  /// it gone (a failed checkpoint tears it down natively). The route is on
  /// its way out or retrying, and [dispose] must not send a second cancel
  /// for a session that is already closed. Reset by every fresh start.
  bool _nativeSessionClosed = false;

  /// True while a native capture session may still be open behind this
  /// screen: starting, recording or paused (geometry may exist), a checkpoint
  /// in flight ([_finishBusy]), a live checkpoint session, or the unsaved
  /// state (the checkpoint session stays live when only the SAVE failed).
  /// Read by [dispose], which must never leave such a session behind.
  bool get _nativeSessionOpen =>
      !_nativeSessionClosed &&
      (_checkpointLive ||
          _finishBusy ||
          _unsavedScan != null ||
          switch (_phase) {
            CapturePhase.starting ||
            CapturePhase.recording ||
            CapturePhase.paused =>
              true,
            _ => false,
          });

  /// True when the system back gesture must not simply pop this route, and
  /// takes the Close button's path instead (see the [PopScope] in [build]):
  /// a live session (starting/recording/paused) or an unsaved scan would be
  /// dropped without a word, a checkpoint in flight (finishing) would be
  /// torn down mid-extraction, a live checkpoint session the user came back
  /// from ([_checkpointLive], also while the error panel is up after a
  /// failed checkpoint on that session) would stay running, and after an
  /// error the session and its recording need Close's cleanup. Only
  /// preparing and choosing — nothing started, nothing to clean up — pop.
  bool get _backTakesClosePath =>
      _unsavedScan != null ||
      _checkpointLive ||
      switch (_phase) {
        CapturePhase.starting ||
        CapturePhase.recording ||
        CapturePhase.paused ||
        CapturePhase.finishing ||
        CapturePhase.error =>
          true,
        _ => false,
      };

  /// Close the native session without waiting for it — for paths that
  /// cannot await ([dispose], a native start that completed after dispose).
  /// A cancel that throws is swallowed: nothing is left to report it to.
  void _cancelNativeSession() {
    unawaited(_channel.cancel().catchError((Object _) {}));
  }

  /// The single mutation point for a pure phase move (see the transition
  /// table on [CapturePhase]). Moves that also touch the clock re-run
  /// [capturePhaseTransition] inside their own setState.
  void _dispatch(CaptureAction action) {
    setState(() {
      _phase = capturePhaseTransition(
        _phase,
        action,
        hasGeometry: _geometryExists,
      );
    });
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _prepare();
  }

  /// Backgrounding during a live session terminates it exactly once — an
  /// ARCore session that survives the activity losing visibility produces
  /// pose-discontinuous frames that would silently corrupt the fused field.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      if (const {
        CapturePhase.starting,
        CapturePhase.recording,
        CapturePhase.paused,
      }.contains(_phase)) {
        _cancel();
      }
    }
  }

  /// Camera permission only — capture STARTS on the user's explicit tap, or
  /// immediately when a preset was supplied from the setup sheet. Refused:
  /// say where to allow it (with a shortcut to Settings) and pop back.
  Future<void> _prepare() async {
    final granted = await _channel.requestCameraAccess();
    if (!mounted) return;
    if (!granted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(cameraAccessRequiredMessage()),
          duration: accessDeniedSnackBarDuration,
          action: openSettingsSnackBarAction(_channel),
        ),
      );
      Navigator.of(context).pop();
      return;
    }
    // The persisted camera-view surface settings: read BEFORE anything can
    // start, so the follow-up sends after `start` carry the user's real
    // choices from the very first session on this screen. All reads are
    // issued together so they share ONE disk round trip (each real I/O reply
    // needs an event-loop turn; a second sequential read would delay the
    // start by one more). The getters never throw (missing/corrupt settings
    // read as the defaults: preview ON, occlusion OFF, camera image OFF).
    final previewSettings = await Future.wait([
      ScanStore.liveSurfacePreviewEnabled(),
      ScanStore.pointOcclusionEnabled(),
      ScanStore.cameraImageEnabled(),
      ScanStore.colourNeutraliseEnabled(),
      ScanStore.recordSecondDepthEnabled(),
    ]);
    _liveSurfacePreview = previewSettings[0];
    _pointOcclusion = previewSettings[1];
    _showCamera = previewSettings[2];
    _colourNeutralise = previewSettings[3];
    _recordSecondDepth = previewSettings[4];
    if (!mounted) return;
    final preset = widget.preset;
    if (preset != null) {
      // An explicit preset skips the inline chooser entirely: Room/Object and
      // frame recording were decided on the setup sheet, before this screen
      // opened. Same start path, just without the second question.
      _mode = preset.mode;
      _record = preset.record;
      _flatWalls = preset.flatWalls;
      _liveVectorize = preset.liveVectorize;
      _distanceWeight = preset.distanceWeight;
      await _startCapture();
    } else {
      _dispatch(CaptureAction.choose);
    }
  }

  /// True while [_startCapture] is in flight. Re-entrancy guard: a double
  /// tap on the chooser's Start (or on the error panel's Retry) must run
  /// exactly ONE native start — the second call is dropped while the first
  /// is still awaiting. Released on every exit path (finally).
  bool _starting = false;

  /// Start a FRESH scan generation: reset per-session state, then open the
  /// channel. A thrown start lands in the error state (Retry re-runs this).
  /// Guarded against re-entrancy: two rapid taps produce one start.
  Future<void> _startCapture() async {
    if (_starting) return;
    _starting = true;
    try {
      await _startNewGeneration();
    } finally {
      _starting = false;
    }
  }

  /// The guarded body of [_startCapture]: one fresh scan generation.
  Future<void> _startNewGeneration() async {
    // A fresh generation must never inherit a previous checkpoint's
    // identity: [_checkpointScan]'s id is what re-attaches a continued scan
    // to its library entry (`ScanStore.save` writes into `<root>/<id>/`),
    // so a generation started after a FAILED checkpoint would re-attach the
    // old id at the next finish and OVERWRITE that unrelated saved scan.
    // Clear the identity here — but never orphan a still-LIVE native
    // checkpoint session: while one exists (the same `resume()` probe the
    // review flow trusts), cancel it first, with the discard path's
    // best-effort discipline. A failed checkpoint has already torn the
    // native session down, so the probe answers false there and only the
    // identity is dropped.
    if (_checkpointScan != null || _checkpointLive) {
      var live = false;
      try {
        live = await _channel.resume();
      } catch (_) {
        live = false;
      }
      if (!mounted) return;
      if (live) {
        try {
          await _channel.cancel();
        } catch (_) {
          // A dead session must not block the fresh start.
        }
        if (!mounted) return;
      }
      _checkpointLive = false;
      _checkpointScan = null;
    }
    _vertexCount = 0;
    _integratedCount = 0;
    _status = null;
    _statusState = null;
    // A fresh generation opens a new native session: it is open again.
    _nativeSessionClosed = false;
    _appliedConfig = null;
    _integrationMode = null;
    _counters = null;
    _loopDrift = null;
    _processStage = null;
    _errorDetail = null;
    // A retry is a FRESH scan generation: the spatial-coverage compass and
    // the guidance line must never show the dead session's numbers.
    _sectors = const [];
    _floorCoverage = 0;
    _ceilingCoverage = 0;
    _cameraYawDeg = 0;
    _voxelFill = null;
    _voxelCapReached = false;
    // The dead session's walk and grid footprint must never leak into the
    // new session's mini-map (the map stays as the user left it: _mapOpen).
    _walkPath = null;
    _gridExtent = null;
    // Absolute coverage (I04): the dead session's cell evidence must never
    // leak into this one.
    _coverageGrid.clear();
    _absoluteCoverage = null;
    _lastFrameCount = 0;
    // A retry is a FRESH scan generation: the live fit's objects, verdict
    // and enough-moment belong to the dead session and must never leak.
    _liveSeqGate.reset();
    _pendingLiveFit = null;
    _liveFitBusy = false;
    _liveObjects = const [];
    _liveVerdict = null;
    _liveFitLanded = false;
    _liveEnoughSeconds = null;
    _lastLiveFitSeconds = null;
    // Same for the Phase 3 overlay state: no stale ids, no seam line, no
    // pending clean re-fit survive a retry (the dead session's native view
    // died with its overlay).
    _overlayStaleIds = const {};
    _refitWithoutWarmStart = false;
    _liveTrackingLost = false;
    _liveUpdatedIds = const {};
    _seamGuidance = null;
    // Same for the aim preview and the stabilising window: the dead
    // session's aim object and clock state must never leak into this one.
    _aimSeen = false;
    _aimObject = null;
    _aimFitPoints = 0;
    _aimFitMs = 0;
    _stabilising = false;
    _stabiliseTimer?.cancel();
    _sinceStartSeconds = 0;
    _stabilisedSeconds = null;
    // Same for the stall watch: the dead session's watched count, pending
    // timer and shown sentence must never leak into this one.
    _stallTimer?.cancel();
    _stallTimer = null;
    _stallGuidanceActive = false;
    _stallWatchedCount = 0;
    _guidanceStabilizer.reset();
    _stableGuidance = null;
    _dispatch(CaptureAction.startRequested); // → starting

    String? recordDir;
    if (_record) {
      try {
        final docs = await (widget.documentsDirectoryProvider ??
            getApplicationDocumentsDirectory)();
        recordDir = p.join(
          docs.path,
          'recordings',
          DateTime.now().microsecondsSinceEpoch.toString(),
        );
      } catch (_) {
        recordDir = null; // recording silently unavailable — capture unaffected
      }
      if (!mounted) return;
    }
    _recordDir = recordDir;
    // Opt-in geotag: one position + heading fix taken BEFORE the camera
    // starts, while the phone is still held still — the heading is treated as
    // the device's initial facing for the ARCore-world → East-North-Up
    // alignment (see ScanGeo), so sampling it mid-movement would skew the yaw.
    // Bounded: a slow GPS may delay the start by at most this long, and any
    // failure (permission, GPS off, timeout) degrades to an untagged scan.
    try {
      _scanGeo = await _fetchGeo()
          .timeout(const Duration(seconds: 15), onTimeout: () => null);
    } catch (_) {
      _scanGeo = null;
    }
    if (!mounted) return;
    try {
      await _channel.start(
        mode: _mode,
        record: _record && recordDir != null,
        recordDir: recordDir,
        // Decided on the setup sheet (Room + Android only); false for every
        // other path — the native side honours it for Room alone.
        flatWalls: _flatWalls,
        // Same opt-in, sent ONLY when on so flag-off captures keep the exact
        // wire format (the native side adds the live* keys to progress
        // events when it sees the flag).
        liveVectorize: _liveVectorize ? true : null,
        // The Android far-depth weight: ON is the native default, so ON
        // sends NOTHING (the exact wire of every capture made before the
        // switch existed); an explicit OFF travels as `distanceWeight:
        // false` — the exact pre-weight integration (DECISIONS.md R32).
        distanceWeight: _distanceWeight ? null : false,
        // The second-depth recording (CONTRACT v2 D-1e): the platform's key
        // travels ONLY when the switch is on — off is the native default,
        // so flag-off captures keep the exact wire of today.
        recordSmoothedDepth:
            _recordSecondDepth && _secondDepthUsesSmoothedKey ? true : null,
        recordFullDepth:
            _recordSecondDepth && !_secondDepthUsesSmoothedKey ? true : null,
      );
    } catch (e) {
      if (!mounted) return;
      _clearLiveOverlay();
      setState(() {
        _errorDetail = 'Could not start capture: $e';
        _phase = capturePhaseTransition(_phase, CaptureAction.failed);
      });
      return;
    }
    // Disposed while the native start was still in flight: the session
    // opened AFTER dispose ran, so dispose's own guard could not close it.
    // Close it here — nothing can observe it any more.
    if (!mounted) {
      _cancelNativeSession();
      return;
    }
    // The camera-view surface preview: the native start re-armed its default
    // ON — re-apply the user's persisted choice right after start succeeded.
    // Failures are swallowed inside the channel method (cosmetic toggle).
    await _channel.setLiveSurfacePreview(_liveSurfacePreview);
    // The camera image: the native start re-armed its default HIDDEN —
    // re-apply the persisted choice the same way (also swallowed).
    await _channel.setShowCamera(_showCamera);
    // (The occlusion switch is re-applied below, once the events are
    // subscribed — it only has to land after `start`.)
    // (Geotag fix is already in _scanGeo — see above, before start.)
    // A retry starts a fresh generation on the SAME screen: the previous
    // subscription (if any) must be cancelled BEFORE re-subscribing, or it
    // lingers as an orphaned listener on the underlying broadcast stream —
    // events would flow into a dead state, and a 0→1 re-activation (and its
    // native `listen`) would never fire again for this session.
    await _sub?.cancel();
    // Checked AFTER the await, before the new subscription exists: a screen
    // disposed while the cancel was pending must never gain a listener no
    // one can reach (dispose already ran).
    if (!mounted) return;
    _sub = _channel.events().listen(_onEvent);
    setState(() {
      _phase = capturePhaseTransition(_phase, CaptureAction.started);
      _elapsedSeconds = 0;
    });
    // The stabilising window opens with the recording phase: until it
    // completes, the HUD guides instead of counting (see
    // [kStabilisationDuration]) — the elapsed clock starts afterwards.
    _beginStabilisation();
    _startElapsedTicker();
    // The occlusion switch re-arms at its default OFF at start too: re-apply
    // the persisted choice once the session is up (it only has to land after
    // `start`; sending it here keeps the start → events-subscription sequence
    // above exactly as it was). Failures are swallowed inside the channel
    // method (iOS has no implementation).
    await _channel.setPointOcclusion(_pointOcclusion);
  }

  /// Open the stabilising window at capture start: the elapsed clock and the
  /// recorded time wait for [kStabilisationDuration] of continuously tracked
  /// recording. Frames keep integrating throughout — guidance + timer only,
  /// never native behaviour.
  void _beginStabilisation() {
    _stabilising = true;
    _restartStabiliseWindow();
  }

  /// (Re)arm the one-shot window timer. Called at capture start and again on
  /// every tracking loss while the window is still open — the typed capture
  /// state must hold `recording` CONTINUOUSLY for the window to complete.
  void _restartStabiliseWindow() {
    _stabiliseTimer?.cancel();
    _stabiliseTimer = Timer(kStabilisationDuration, () {
      if (!mounted || !_stabilising || _phase != CapturePhase.recording) {
        return;
      }
      setState(() {
        _stabilising = false;
        // The stabilised moment is measured from capture START — the
        // recorded elapsed clock only starts here, so the session clock is
        // the one that can name it (process metrics `stabilisedSeconds`).
        _stabilisedSeconds = _sinceStartSeconds;
      });
    });
  }

  /// Flip the camera-view surface preview (the Details-panel switch): persist
  /// the choice for future sessions AND apply it to the live native view
  /// immediately — the GL thread's next frame honours the new flag. A failed
  /// settings write must never disturb the live capture; the in-session flag
  /// below is applied regardless.
  Future<void> _setLiveSurfacePreview(bool on) async {
    setState(() => _liveSurfacePreview = on);
    try {
      await ScanStore.setLiveSurfacePreviewEnabled(on);
    } catch (_) {
      // Keep capture running; the persisted choice just stays stale.
    }
    if (!mounted) return;
    await _channel.setLiveSurfacePreview(on);
  }

  /// Flip the live camera image (the Details-panel switch): persist the
  /// choice for future sessions AND apply it to the live native view
  /// immediately — the GL thread's next frame honours the new flag. A failed
  /// settings write must never disturb the live capture; the in-session flag
  /// below is applied regardless.
  Future<void> _setShowCamera(bool on) async {
    setState(() => _showCamera = on);
    try {
      await ScanStore.setCameraImageEnabled(on);
    } catch (_) {
      // Keep capture running; the persisted choice just stays stale.
    }
    if (!mounted) return;
    await _channel.setShowCamera(on);
  }

  /// Flip the occlusion of the camera-view surface preview (the Details-panel
  /// switch): persist the choice for future sessions AND apply it to the live
  /// native view immediately — the GL thread's next frame honours the new
  /// flag. A failed settings write must never disturb the live capture; the
  /// in-session flag below is applied regardless.
  Future<void> _setPointOcclusion(bool on) async {
    setState(() => _pointOcclusion = on);
    try {
      await ScanStore.setPointOcclusionEnabled(on);
    } catch (_) {
      // Keep capture running; the persisted choice just stays stale.
    }
    if (!mounted) return;
    await _channel.setPointOcclusion(on);
  }

  /// Flip the second-depth recording (the Details-panel switch, CONTRACT v2
  /// items D-1e / D-2): persist the choice for future sessions. Unlike the
  /// view switches there is NO live channel call — the flag is a start
  /// argument the native side reads once, so the flip takes effect at the
  /// next capture (the switch's subtitle says exactly that). A failed
  /// settings write must never disturb the live capture; the in-session
  /// flag below is applied regardless.
  Future<void> _setRecordSecondDepth(bool on) async {
    setState(() => _recordSecondDepth = on);
    try {
      await ScanStore.setRecordSecondDepthEnabled(on);
    } catch (_) {
      // Keep capture running; the persisted choice just stays stale.
    }
  }

  /// Position + heading for the geotag, only when the user opted in. Any
  /// failure (permission, GPS off, timeout) degrades to an untagged scan.
  Future<ScanGeo?> _fetchGeo() async {
    try {
      if (!await ScanStore.geotagEnabled()) return null;
      if (!await _channel.requestLocationAccess()) return null;
      if (!await Geolocator.isLocationServiceEnabled()) return null;
      final pos = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.medium,
          timeLimit: Duration(seconds: 10),
        ),
      );
      final heading = ((pos.heading % 360) + 360) % 360;
      return ScanGeo(
        latitude: pos.latitude,
        longitude: pos.longitude,
        altitude: pos.altitude,
        horizontalAccuracy: pos.accuracy,
        verticalAccuracy: pos.altitudeAccuracy,
        headingDegrees: heading,
        // ARCore -Z ≈ initial facing (bearing `heading`); +X is 90° clockwise
        // from it, so its bearing from East equals the heading itself.
        worldYawOffsetDegrees: heading,
        capturedAt: DateTime.now(),
      );
    } catch (_) {
      return null;
    }
  }

  /// One live event: HUD metrics (never the coverage percentage — that
  /// estimate is deliberately not shown), plus the one-shot loop-closure
  /// snackbar.
  void _onEvent(CaptureEvent e) {
    if (!mounted) return;
    setState(() {
      _vertexCount = e.vertexCount;
      if (e.integrated != null) _integratedCount = e.integrated!;
      if (e.status != null) _status = e.status;
      if (e.state != null) _statusState = e.state;
      if (e.appliedConfig != null) _appliedConfig = e.appliedConfig;
      if (e.integrationMode != null) _integrationMode = e.integrationMode;
      if (e.sectorCoverage != null) _sectors = e.sectorCoverage!;
      if (e.floorCoverage != null) _floorCoverage = e.floorCoverage!;
      if (e.ceilingCoverage != null) _ceilingCoverage = e.ceilingCoverage!;
      if (e.cameraYawDeg != null) _cameraYawDeg = e.cameraYawDeg!;
      // Absolute coverage (I04): feed the cell grid from the geometry this
      // event delivered, then recompute the shares. Measurement only.
      _updateAbsoluteCoverage(e);
      // Voxel-grid headroom: kept only when reported (keys are absent on
      // iOS / older builds) so the last known state stays honest otherwise.
      if (e.voxelFill != null) _voxelFill = e.voxelFill!;
      if (e.voxelCapReached != null) _voxelCapReached = e.voxelCapReached!;
      // Mini-map: kept only when reported AND well-formed (a malformed path
      // must never throw on the event thread; odd-length is not drawable).
      if (e.walkPathXZ != null &&
          e.walkPathXZ!.length >= 4 &&
          e.walkPathXZ!.length.isEven) {
        _walkPath = e.walkPathXZ!;
      }
      if (e.gridExtentMeters != null && e.gridExtentMeters!.length == 6) {
        _gridExtent = e.gridExtentMeters!;
      }
      if (e.loopClosed) _loopDrift = e.driftMeters;
      // live acquisition counters — drops and failures are visible, not hidden
      if (e.acquired != null) {
        // Throughput line: where the frame budget goes. Depth arriving
        // slowly (interval) is the device/ARCore; acquire/copy/integrate/
        // record approaching the interval is our processing bound.
        final interval = e.depthIntervalMs ?? 0;
        final timing = <String>[
          if (interval > 0) 'depth every ${interval.toStringAsFixed(0)}ms',
          if ((e.acquireMs ?? 0) > 0)
            'acquire ${(e.acquireMs!).toStringAsFixed(1)}',
          if ((e.copyMs ?? 0) > 0) 'copy ${(e.copyMs!).toStringAsFixed(1)}',
          if (e.frameMsAvg > 0) 'fuse ${e.frameMsAvg.toStringAsFixed(1)}',
          if ((e.recordMs ?? 0) > 0)
            'record ${(e.recordMs!).toStringAsFixed(1)}',
        ];
        _counters = 'acquired ${e.acquired} · integrated ${e.integrated ?? 0}'
            '${(e.droppedQueueFull ?? 0) + (e.droppedNoBuffer ?? 0) > 0 ? ' · dropped ${(e.droppedQueueFull ?? 0) + (e.droppedNoBuffer ?? 0)}' : ''}'
            '${(e.failedFrames ?? 0) > 0 ? ' · failed ${e.failedFrames}' : ''}'
            '${timing.isEmpty ? '' : '\n${timing.join(' · ')} ms'}';
      }

      // Live object fitting: queue the newest snapshot when the flag is on
      // (stale ones — a repeated liveSeq — are dropped by the gate).
      if (_liveVectorize && e.liveSeq != null) _queueLiveFit(e);

      // Stabilising window: tracking loss restarts it — the typed state must
      // hold `recording` continuously for the clock to start.
      if (_stabilising) {
        final kind = captureStatusKindFromState(e.state);
        if (kind == CaptureStatusKind.trackingLost ||
            kind == CaptureStatusKind.limitedTracking) {
          _restartStabiliseWindow();
        }
      }

      // Drift handling (Phase 3): typed tracking state marks all live
      // objects stale while tracking is lost; a loop closure beyond the
      // seam threshold does the same and shows the one-shot seam line.
      _updateTrackingStaleness(e);
      if (e.loopClosed) _updateLoopSeam(e);

      // The verdict refreshes with every event once a fit has landed (the
      // observed-direction sectors shift faster than the fits do).
      if (_liveVectorize && _liveVerdict != null) {
        _liveVerdict = _computeVerdict();
      }

      // Guidance hysteresis: recompute AFTER this event's coverage values
      // landed; [GuidanceStabilizer] only switches the displayed sentence
      // when the same candidate repeats — no per-event flicker. With live
      // fitting on, the verdict's reason IS the candidate (priority: voxel
      // warning > verdict > coverage guidance — the warning wins where the
      // line is shown, see _BottomHud).
      _updateStallWatch(e);
      _recomputeGuidance();
    });
    // Loop closure is a one-shot, worth saying out loud: the seam offset is
    // MEASURED and recorded with the scan metadata. Automatic de-drift is
    // OFF by default (no measured registration improvement yet), so the
    // honest claim is: you can review and fuse it from the viewer.
    if (e.loopClosed && e.driftMeters != null && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Loop closed — the start seam is off by '
            '${(e.driftMeters! * 100).toStringAsFixed(0)} cm '
            '(recorded with the scan; you can fuse it from the viewer).',
          ),
        ),
      );
    }
  }

  // ── live object fitting (Phase 2) ──────────────────────────────────────────

  /// Queue one live snapshot: the newest input wins, and at most ONE fit is
  /// ever pending — a snapshot arriving while a fit runs replaces the pending
  /// one and runs when it lands (drop, never queue). Every ACCEPTED snapshot
  /// also feeds the aim-to-fit preview first (see [_updateAim]).
  void _queueLiveFit(CaptureEvent e) {
    final seq = e.liveSeq;
    final points = e.livePoints;
    if (seq == null) return;
    if (!_liveSeqGate.accepts(e)) return; // stale snapshot — drop
    _updateAim(e);
    if (points == null) return;
    _pendingLiveFit = LiveFitInput(
      seq: seq,
      positions: points,
      planes: e.livePlanes ?? const [],
      // Warm start from the previous fit — EXCEPT when drift handling forced
      // a clean re-fit (tracking lost→regained, or a large loop seam): the
      // stale objects must not seed the fit that replaces them.
      previousObjects: _refitWithoutWarmStart ? const [] : _liveObjects,
      // Tracked feature points ride along when the phone sent them (they are
      // distinct from the surface snapshot; never a substitute for it).
      featurePoints: e.liveFeaturePoints,
    );
    unawaited(_pumpLiveFit());
  }

  /// The aim-to-fit preview (lib/vectorize/live_aim.dart), recomputed on
  /// every accepted snapshot — synchronously, right here: a cylinder select
  /// plus one weighted plane fit is cheap next to the full live fit, and the
  /// preview must land in the same tick as the snapshot to feel instant.
  ///
  /// Inputs: the snapshot's camera pose plus its sparse FEATURE points (a
  /// build that sends no separate feature stream aims on the decimated
  /// snapshot instead). A snapshot without any of them (iOS, flag off, older
  /// native builds) leaves the preview untouched — and never claims the
  /// feature is live ([_aimSeen] stays false, so no aim line shows).
  ///
  /// The preview never replaces the fitted objects; it rides the overlay
  /// payload at a fixed strong alpha, and a first appearance (or a vanish)
  /// pushes the overlay immediately so it is drawn the moment the user
  /// points at a surface — not at the next fit.
  void _updateAim(CaptureEvent e) {
    final pose = e.cameraPosition;
    final forward = e.cameraForward;
    final points = e.liveFeaturePoints ?? e.livePoints;
    if (pose == null || forward == null || points == null || points.length < 3) {
      return;
    }
    _aimSeen = true;
    final sw = Stopwatch()..start();
    final aim = fitAimPlane(
      positions: points,
      cameraPosition: Vector3(pose[0], pose[1], pose[2]),
      cameraForward: Vector3(forward[0], forward[1], forward[2]),
    );
    sw.stop();
    final appeared = aim != null && _aimObject == null;
    final vanished = aim == null && _aimObject != null;
    _aimObject = aim;
    _aimFitPoints = aim?.inlierCount ?? 0;
    _aimFitMs = sw.elapsedMicroseconds / 1000.0;
    if (appeared || vanished) _sendLiveOverlay();
  }

  /// The aim HUD line: class, RMS and outline extents while a surface is
  /// recognised under the aim ("Wall · flat within 12 mm · 3.2 × 2.4 m"),
  /// the prompt while nothing is, and null before the first aim-capable
  /// snapshot (the feature cannot be live yet). Recording only — a paused or
  /// finishing session shows no aim line.
  String? _aimHudLine() {
    if (!_liveVectorize || !_aimSeen || _phase != CapturePhase.recording) {
      return null;
    }
    final aim = _aimObject;
    if (aim == null) return _aimPromptLine;
    return '${aimClassLabel(aim.cls)} · '
        'flat within ${aim.rmsMm.toStringAsFixed(0)} mm · '
        '${aim.bboxExtent.x.toStringAsFixed(1)} × '
        '${aim.bboxExtent.y.toStringAsFixed(1)} m';
  }

  /// Run the pending fit if none is in flight; afterwards run a newer
  /// pending snapshot if one arrived meanwhile. A thrown fit never breaks
  /// the session — the next snapshot simply retries.
  Future<void> _pumpLiveFit() async {
    if (_liveFitBusy) return; // the pending snapshot runs when this one lands
    final input = _pendingLiveFit;
    if (input == null) return;
    _pendingLiveFit = null;
    _liveFitBusy = true;
    try {
      final objects = await widget.liveFitRunner(
        input,
        // The preset's real resolution — the same numbers the setup sheet
        // states; the distance band derives from it.
        voxelSizeMeters: liveFitVoxelSizeFor(_mode.asScanPreset),
      );
      if (mounted && _phase == CapturePhase.recording) {
        setState(() {
          // "Updated" labels are computed against the PREVIOUS fit, before
          // the swap: an object whose inlierCount moved beyond the relative
          // threshold is disclosed in Details (region changed), not dropped.
          _liveUpdatedIds = liveOverlayUpdatedIds(_liveObjects, objects);
          _liveObjects = objects;
          _liveFitLanded = true;
          _lastLiveFitSeconds = _elapsedSeconds;
          if (_refitWithoutWarmStart) {
            // The forced clean re-fit (tracking regained / loop seam) landed:
            // its objects are fresh — staleness and the seam line clear.
            _refitWithoutWarmStart = false;
            _overlayStaleIds = const {};
            _liveTrackingLost = false;
            _seamGuidance = null;
          }
          _liveVerdict = _computeVerdict();
          // The scan's FIRST "enough" moment is the one worth reporting.
          final v = _liveVerdict;
          if (v != null && v.isEnough && _liveEnoughSeconds == null) {
            _liveEnoughSeconds = _elapsedSeconds;
          }
          _recomputeGuidance();
        });
        // Phase 3: ONE overlay send per fit — the newest provisional objects
        // (dimmed while any are stale) reach the native renderer.
        _sendLiveOverlay();
      }
    } catch (_) {
      // Never crash the session on a fit failure; the next snapshot retries.
    } finally {
      _liveFitBusy = false;
    }
    if (!mounted) return;
    if (_pendingLiveFit != null) {
      await _pumpLiveFit(); // exactly one successor: the newest input
    }
  }

  /// The verdict from the live objects + the current coverage. Null while
  /// the flag is off (or no fit has landed yet — the chip guidance leads).
  CoverageVerdict? _computeVerdict() {
    if (!_liveVectorize || !_liveFitLanded) return null;
    return verdict(
      objects: _liveObjects,
      sectorCoverage: _sectors,
      cameraYawDeg: _cameraYawDeg,
      floorCoverage: _floorCoverage,
      ceilingCoverage: _ceilingCoverage,
      preset: _mode.asScanPreset,
    );
  }

  // ── live overlay + drift handling (Phase 3) ───────────────────────────────

  /// Fire-and-forget one overlay frame. Never awaited, never allowed to
  /// throw into the session: the overlay is cosmetic, and the default
  /// sender (the channel) already swallows its own platform errors — this
  /// guard covers injected senders too.
  void _pushLiveOverlay(LiveOverlayPayload payload) {
    if (!_liveVectorize) return;
    final sender = widget.liveOverlaySender;
    unawaited(() async {
      try {
        await sender(payload);
      } catch (_) {
        // A failed overlay draw must never break the capture session.
      }
    }());
  }

  /// Pack the CURRENT live objects (dimming whatever is stale) and send one
  /// frame. Called at most once per fit, plus once per staleness TRANSITION
  /// (tracking lost / seam closed) so a dim factor change actually reaches
  /// the native renderer.
  ///
  /// Staleness is resolved at SEND time: while tracking is lost, ALL current
  /// objects dim — computed fresh from [_liveObjects], so a fit that lands
  /// while tracking is still lost dims its (possibly brand-new) objects too.
  /// Otherwise the loop-seam handler's id set applies.
  void _sendLiveOverlay() {
    final staleIds = _liveTrackingLost
        ? {for (final o in _liveObjects) o.id}
        : _overlayStaleIds;
    _pushLiveOverlay(
      buildLiveOverlay(
        _liveObjects,
        staleIds: staleIds,
        aimObject: _aimObject,
      ),
    );
  }

  /// Clear the native overlay (an empty payload): at most one empty send per
  /// condition, sent on finish, cancel, pause, error and dispose.
  void _clearLiveOverlay() {
    if (!_liveVectorize) return;
    _pushLiveOverlay(LiveOverlayPayload.empty());
  }

  /// Drift handling 4a: the typed capture state just changed. Tracking loss
  /// (`trackingLost`, or ARKit's `limitedTracking`) dims ALL live objects —
  /// now, and on every later send while [_liveTrackingLost] holds, so
  /// objects that appear during the loss are dimmed as well ([_sendLiveOverlay]
  /// resolves staleness at send time; no id set is frozen here). Details
  /// says "provisional — tracking lost, refitting". When tracking RETURNS,
  /// the next snapshot re-fits WITHOUT the warm start; the dimming and the
  /// note clear only once that fresh fit lands.
  void _updateTrackingStaleness(CaptureEvent e) {
    if (!_liveVectorize) return;
    final kind = captureStatusKindFromState(e.state);
    final lost = kind == CaptureStatusKind.trackingLost ||
        kind == CaptureStatusKind.limitedTracking;
    if (lost && !_liveTrackingLost) {
      _liveTrackingLost = true;
      if (_liveObjects.isNotEmpty) _sendLiveOverlay(); // dim now
      return;
    }
    if (!lost && _liveTrackingLost && e.state != null) {
      // Tracking regained: the stale objects must not seed the re-fit that
      // replaces them. Staleness itself clears when the fresh fit lands.
      _refitWithoutWarmStart = true;
    }
  }

  /// Drift handling 4b: the loop just closed. A seam beyond
  /// [kLiveOverlayLoopSeamDriftMeters] marks ALL live objects stale, forces
  /// one bounded re-fit (no warm start) and shows ONE guidance line naming
  /// the measured seam. Detect + disclose only — the live duplication check
  /// is NOT implemented in this phase (decision D3): correction happens at
  /// finish with the existing DeDrift path. At or below the threshold the
  /// closure rides the existing Details/report rows alone.
  void _updateLoopSeam(CaptureEvent e) {
    if (!_liveVectorize) return;
    final drift = e.driftMeters;
    if (drift == null || drift <= kLiveOverlayLoopSeamDriftMeters) return;
    _overlayStaleIds = {for (final o in _liveObjects) o.id};
    _refitWithoutWarmStart = true;
    _seamGuidance = liveOverlaySeamGuidance(drift);
    if (_overlayStaleIds.isNotEmpty) _sendLiveOverlay(); // dim now
  }

  /// The single guidance candidate for this moment: the live verdict's
  /// reason when live fitting is on (after its first fit), else the
  /// sector-based coverage guidance; the stalled-scan sentence slots BELOW
  /// both (a named gap or a verdict — including "enough" — outranks it) and
  /// above the per-state fallback line. The voxel-grid warning outranks
  /// everything where the line is shown (_BottomHud), and the stabilising
  /// window replaces the whole recording slot there — the stalled sentence
  /// can never surface in either.
  String? _guidanceCandidate() {
    final v = _liveVerdict;
    if (_liveVectorize && v != null) return v.reason;
    final gap = coverageGuidance(
      sectors: _sectors,
      cameraYawDeg: _cameraYawDeg,
      floorCoverage: _floorCoverage,
      ceilingCoverage: _ceilingCoverage,
    );
    if (gap != null) return gap;
    if (_stallGuidanceActive && _stallWatchEligible) {
      return kStalledScanGuidance;
    }
    return null;
  }

  /// Feed the freshly computed candidate through the hysteresis (see
  /// [GuidanceStabilizer]) — the one place the HUD's stable sentence changes.
  void _recomputeGuidance() {
    _stableGuidance = _guidanceStabilizer.update(_guidanceCandidate());
  }

  /// True when the stall watch may run at this moment: recording (not
  /// paused/finishing/…), past the stabilising window (its own sentence is
  /// up), tracking normal (lost/limited has its own messages), and at least
  /// one vertex captured — a scan that never captured anything is covered by
  /// the starting/waiting-for-depth guidance, not by a stall claim.
  bool get _stallWatchEligible {
    if (_phase != CapturePhase.recording) return false;
    if (_stabilising) return false;
    if (_stallWatchedCount <= 0) return false;
    return captureStatusKind(_status, state: _statusState, phase: _phase) ==
        CaptureStatusKind.recording;
  }

  /// One live event against the stall watch (see [kStalledScanGuidance]):
  /// growth of the captured amount clears the pending timer and the shown
  /// sentence by itself; the first flat event while eligible arms the
  /// one-shot threshold timer; ineligibility (tracking lost or limited, the
  /// stabilising window, pause, …) stops the watch entirely — the full
  /// threshold must elapse under eligible conditions, like the stabilising
  /// window. Called for every event BEFORE the guidance recompute, so the
  /// flag this event leaves behind is the one the candidate reads.
  void _updateStallWatch(CaptureEvent e) {
    if (e.vertexCount > _stallWatchedCount) {
      _stallWatchedCount = e.vertexCount;
      _stopStallWatch();
      return;
    }
    if (_stallTimer != null) return; // already watching this count
    if (!_stallWatchEligible) {
      _stopStallWatch();
      return;
    }
    if (_stallGuidanceActive) return; // shown; stays until growth resumes
    _stallTimer = Timer(kStallGuidanceAfterNoGrowth, () {
      _stallTimer = null;
      if (!mounted || !_stallWatchEligible) return; // conditions moved on
      setState(() {
        _stallGuidanceActive = true;
        _recomputeGuidance();
      });
    });
  }

  /// Stop the stall watch: cancel the pending timer and drop the shown
  /// sentence (the next candidate recompute clears it through the
  /// stabiliser). Callers run inside setState or a session reset.
  void _stopStallWatch() {
    _stallTimer?.cancel();
    _stallTimer = null;
    _stallGuidanceActive = false;
  }

  /// Rebuild once per second so the elapsed label ticks while recording. A
  /// dropped tick (dialog up, jank) only delays the label by a second.
  ///
  /// The same tick drives BOTH clocks: during the stabilising window it
  /// advances the from-start session clock ([_sinceStartSeconds], which the
  /// `stabilisedSeconds` metric reads); afterwards it advances the recorded
  /// elapsed clock — which is why the label stays at 0:00 until tracking has
  /// held for [kStabilisationDuration].
  void _startElapsedTicker() {
    _elapsedTicker?.cancel();
    _elapsedTicker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && _phase == CapturePhase.recording) {
        setState(() {
          if (_stabilising) {
            _sinceStartSeconds++;
          } else {
            _elapsedSeconds++;
          }
        });
      }
    });
  }

  /// Pause keeps the accumulated geometry; the elapsed clock freezes so the
  /// recorded time stays honest. Optimistic: the phase moves first, then the
  /// channel is told (a no-op in simulate mode). A thrown call → error state.
  Future<void> _pause() async {
    if (_phase != CapturePhase.recording) return;
    setState(() {
      _phase = capturePhaseTransition(_phase, CaptureAction.pause);
      // The stall watch is a recording-state guidance: paused keeps neither
      // the pending timer nor the shown sentence — resume re-arms it fresh.
      _stallTimer?.cancel();
      _stallTimer = null;
      _stallGuidanceActive = false;
    });
    _elapsedTicker?.cancel();
    // A pause during the stabilising window suspends it; resume restarts it
    // fresh (the state must hold `recording` continuously).
    _stabiliseTimer?.cancel();
    // The frozen field must not keep a live overlay: cleared (the fits, and
    // so the overlay sends, resume with the next snapshot after Resume).
    _clearLiveOverlay();
    try {
      await _channel.pause();
    } catch (e) {
      if (!mounted) return;
      _clearLiveOverlay();
      setState(() {
        _errorDetail = 'Could not pause the scan: $e';
        _phase = capturePhaseTransition(_phase, CaptureAction.failed);
      });
    }
  }

  /// Resume a paused session (a channel no-op in simulate mode — the state
  /// still transitions). A thrown call → error state.
  Future<void> _resume() async {
    if (_phase != CapturePhase.paused) return;
    setState(() {
      _phase = capturePhaseTransition(_phase, CaptureAction.resume);
      // Drop the typed state with the pause: native may not emit anything
      // until tracking/depth re-announce, and a stale "paused" must never
      // outlive the resume. The next event (typed or string) decides the chip.
      _statusState = null;
    });
    _startElapsedTicker();
    if (_stabilising) _restartStabiliseWindow();
    try {
      // The explicit user Resume: unlike the pure `resume()` probes, this
      // one asks native to un-pause the session.
      await _channel.resume(unpause: true);
    } catch (e) {
      if (!mounted) return;
      _clearLiveOverlay();
      setState(() {
        _errorDetail = 'Could not resume the scan: $e';
        _phase = capturePhaseTransition(_phase, CaptureAction.failed);
      });
    }
  }

  /// True while the empty-finish confirmation dialog is up: Finish is
  /// effectively disabled then, so a double tap can never stack two dialogs
  /// (whose Discards would cancel the session twice).
  bool _emptyFinishDialogOpen = false;

  /// True while [_finish] is in flight, from the first synchronous line to
  /// the last exit. Re-entrancy guard like [_starting]: two taps on Finish
  /// within one frame (the control is still on screen until the next build)
  /// must run exactly ONE native checkpoint — the second call is dropped
  /// while the first is still awaiting. Released on every exit path
  /// (finally): success, a native error, and the empty-finish dialog alike.
  /// Also read by [dispose]: a screen torn down while the flag is set may
  /// still have an open native session.
  bool _finishBusy = false;

  /// Finish + process + save + review. Guarded against re-entrancy: a
  /// double tap produces one checkpoint. The body is [_finishScan].
  Future<void> _finish() async {
    if (_finishBusy) return;
    _finishBusy = true;
    try {
      await _finishScan();
    } finally {
      _finishBusy = false;
    }
  }

  /// The guarded body of [_finish].
  ///
  /// An empty field never reaches the
  /// channel: the user is asked whether to keep scanning or discard (a silent
  /// empty archive is the worst outcome). The channel call is a CHECKPOINT,
  /// not a teardown: the mesh is extracted exactly like `finish` did, but the
  /// native session, camera and voxel grid stay alive so the SAME scan can be
  /// continued after review. Typed native failures land in the error state
  /// with Retry/Close — the honest UI never claims a live scan afterwards. A
  /// failed SAVE is different: the processed scan is real, so the screen
  /// stays put in the explicit unsaved state (Retry / Export / Discard)
  /// instead of navigating away — one failed write must never lose a finished
  /// capture.
  Future<void> _finishScan() async {
    if (_emptyFinishDialogOpen) return; // Finish disabled while the dialog is up
    if (!_geometryExists) {
      await _confirmEmptyFinish();
      return;
    }
    setState(() {
      _phase = capturePhaseTransition(_phase, CaptureAction.finishRequested);
    });
    _elapsedTicker?.cancel();
    _stabiliseTimer?.cancel();
    await _sub?.cancel();
    _sub = null;
    // The provisional overlay belongs to the LIVE session only: the
    // checkpoint ends live drawing, and the post-capture fit below produces
    // the authoritative objects (live ones are discarded at close).
    _clearLiveOverlay();
    final CaptureFinish raw;
    final Scan scan;
    try {
      // 1. Native fuses + returns the RAW scan (and its exact wire blobs).
      //    Ordinarily this is a live checkpoint; an iOS open recorder takes
      //    the channel's finish fallback so no open partial is ever saved.
      raw = await _channel.checkpoint();
      // A checkpoint without native support — and every iOS checkpoint with an
      // open recorder — comes back from the channel's FINISH fallback. Remember
      // that the session is already closed so Done cannot finish it a second
      // time. On iOS a requested recording is saved only when its healthy
      // `frames.str1` exists: the native writer uses that name only after its
      // flush/sync/rename. If an older plugin omits recordingPath, use the
      // unique directory this session started; a missing final file is an
      // honest finish failure, NEVER permission to save an open `.partial`.
      if (raw.sessionClosed) _nativeSessionClosed = true;
      final previous = _checkpointScan;
      final rawScan = _withPreset(
        raw.scan,
        _mode.asScanPreset,
        id: previous?.id,
      );
      if (raw.sessionClosed &&
          !kIsWeb &&
          defaultTargetPlatform == TargetPlatform.iOS &&
          _record &&
          _recordDir != null) {
        final sessionPath = p.join(_recordDir!, 'frames.str1');
        var recordingPath = rawScan.recordingPath;
        if (recordingPath == null || !await File(recordingPath).exists()) {
          recordingPath = sessionPath;
        }
        if (!await File(recordingPath).exists()) {
          throw StateError(
            'Frame recording did not close into frames.str1; '
            'the scan was not linked to a partial recording.',
          );
        }
        rawScan.recordingPath = recordingPath;
      }
      // A continued scan must REPLACE its previous checkpoint's library entry,
      // not sit next to it: `previous?.id` above reuses the first checkpoint's
      // id. The preset likewise follows the mode sent to native `start`.
      // 2. Process it — raw depth fusion is dense and noisy; ScanProcessor
      //    welds, de-speckles, decimates, and rebuilds normals on a background
      //    isolate before review sees it. Automatic de-drift merging stays
      //    OFF (measured, reported — the viewer banner is the explicit path
      //    until a merge is proven to help).
      //    Phase 3: when live fitting was on for this scan, the post-capture
      //    plane fit runs too (vectorizePlanes: true) so the final objects
      //    are authoritative — the live (provisional) objects are discarded,
      //    and the report keeps saying they were provisional.
      scan = await ScanProcessor.process(
        rawScan,
        onStage: (stage) {
          if (mounted) setState(() => _processStage = stage);
        },
        onMetrics: (metrics) {
          if (mounted) _processMetrics = metrics;
        },
        onDrift: (factor, merged) {
          // De-drift analysis is honest: report the measured duplication even
          // though automatic merging is off — the viewer offers the fix.
          if (mounted && !merged && factor >= 1.4) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  'Drift doubling detected (${factor.toStringAsFixed(1)}× '
                  'overlap) — you can fuse the copies from the viewer.',
                ),
              ),
            );
          }
        },
        vectorizePlanes: _liveVectorize,
        neutraliseColour: _colourNeutralise,
      );
    } on CaptureFailure catch (f) {
      // Typed native outcome: the native side has ALREADY closed ARCore
      // (every finalization tears the session down), so the honest response
      // is the error state with the specific explanation — never a "still
      // scanning" lie over a dead session. Retry starts a fresh generation.
      if (!mounted) return;
      _clearLiveOverlay();
      setState(() {
        _errorDetail = f.explanation;
        _processStage = null;
        _phase = capturePhaseTransition(_phase, CaptureAction.failed);
        // Torn down natively already: dispose must not cancel it again.
        _nativeSessionClosed = true;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('${f.explanation} The session has ended — '
              'start a new scan when ready.'),
        ),
      );
      return;
    } catch (e) {
      // Native finalization has already torn down ARCore. A Dart timeout or a
      // decode/process error must not leave a scanning UI over that dead
      // session either.
      if (!mounted) return;
      _clearLiveOverlay();
      setState(() {
        _errorDetail = 'Could not finish the scan: $e';
        _processStage = null;
        _phase = capturePhaseTransition(_phase, CaptureAction.failed);
        // Torn down natively already: dispose must not cancel it again.
        _nativeSessionClosed = true;
      });
      return;
    }
    if (!mounted) return;
    // Auto-save: a finished scan is never lost to a forgotten tap. Assign the
    // geotag (if any) and persist — WITH the raw artifacts for comparison —
    // before review opens. Simulated scans stay unsaved and go straight to
    // review.
    scan.geo = _scanGeo;
    final m = _processMetrics;
    if (m != null) {
      scan.processMetricsJson = json.encode({
        'verticesBefore': m.verticesBefore,
        'trianglesBefore': m.trianglesBefore,
        'verticesAfter': m.verticesAfter,
        'trianglesAfter': m.trianglesAfter,
        'weldMerged': m.weldMerged,
        'islandTrianglesDropped': m.islandTrianglesDropped,
        'decimated': m.decimated,
        'componentsBefore': m.componentsBefore,
        'componentsAfter': m.componentsAfter,
        // The preset the processing was tuned for — the metrics are only
        // interpretable next to the parameters that produced them.
        if (scan.preset != null) 'preset': scan.preset!.name,
        // Live fitting (Phase 2): the flag and the scan's FIRST "enough"
        // moment, so the report can state how long the scan took to reach
        // it (or that it never did). Absent when the flag was off.
        if (_liveVectorize) 'liveVectorize': true,
        if (_liveEnoughSeconds != null)
          'liveFitEnoughSeconds': _liveEnoughSeconds,
        // The stabilising phase (aim-to-fit UX): the session second at which
        // tracking had held continuously for kStabilisationDuration — how
        // long the user waited before the recorded time began. Absent when
        // the scan finished inside the window.
        if (_stabilisedSeconds != null)
          'stabilisedSeconds': _stabilisedSeconds,
        // The opt-in colour estimate: recorded ONLY when colours were
        // actually rewritten (an uncoloured mesh has nothing to correct),
        // with the exact offsets applied. Absent = "as seen".
        if (m.colourNeutralised) ...{
          'colourNeutralised': true,
          'colourCbOffset': m.colourCbOffset,
          'colourCrOffset': m.colourCrOffset,
        },
        // Absolute coverage (I04): the three measured shares of the stored
        // cells at the last event, under the named `coverage` key the report
        // parses back. Absent when no geometry was ever delivered.
        if (_absoluteCoverage != null)
          'coverage': _absoluteCoverage!.toReportJson(),
      });
    } else if (_liveVectorize ||
        (_colourNeutralise && scan.mesh.hasColors)) {
      // The metrics callback never fired, but the live-fitting disclosure —
      // and the colour-estimate record — must not depend on it: record a
      // MINIMAL metrics map carrying the flags (and the enough-moment when
      // reached) — the report reads exactly these keys to state that the
      // live objects were provisional, or that the colours are an estimate.
      scan.processMetricsJson = json.encode({
        if (_liveVectorize) 'liveVectorize': true,
        if (_liveEnoughSeconds != null)
          'liveFitEnoughSeconds': _liveEnoughSeconds,
        if (_stabilisedSeconds != null)
          'stabilisedSeconds': _stabilisedSeconds,
        // Absolute coverage (I04), same named key as above.
        if (_absoluteCoverage != null)
          'coverage': _absoluteCoverage!.toReportJson(),
        if (_colourNeutralise && scan.mesh.hasColors)
          ...ColourNeutralisation.measured.toMetricsJson(),
      });
    }
    if (!_channel.simulate) {
      try {
        await ScanStore.save(
          scan,
          rawMeshBlob: raw.rawMeshBlob,
          rawCloudBlob: raw.rawCloudBlob,
        );
      } catch (e) {
        // The old flow surfaced this in a snackbar and navigated to the
        // viewer anyway — a scan that existed nowhere but that viewer
        // session. Now the processed scan (and its raw artifacts) stay in
        // memory and the HUD shows the explicit unsaved state: Retry the
        // save, Export the mesh, or Discard. No navigation until the save
        // succeeds or the user chooses to throw it away.
        if (!mounted) return;
        setState(() {
          _unsavedScan = scan;
          _unsavedRawMeshBlob = raw.rawMeshBlob;
          _unsavedRawCloudBlob = raw.rawCloudBlob;
          // The checkpoint session is live even though the save failed: the
          // Retry's save — and any later continued checkpoint — must reuse
          // this scan's id so the library keeps ONE entry (see
          // _checkpointScan).
          _checkpointScan = scan;
        });
        return;
      }
    }
    _checkpointScan = scan;
    await _openReview(scan);
  }

  /// The scan is processed and persisted (or simulated, which never
  /// persists): probe whether the checkpoint session can actually be
  /// continued, then open the review screen. The probe is what keeps the
  /// offer honest — `resume()` answers false in simulate mode and whenever
  /// the native session is gone, and the review then simply never shows a
  /// Continue action. The review route opens ON TOP of this one rather than
  /// replacing it — this route must still exist when review closes, so its
  /// outcome can be acted on here and popped onward to the library as a
  /// [CaptureScreenResult] (`scanAgain` → the home screen immediately
  /// reopens the setup sheet).
  Future<void> _openReview(Scan scan) async {
    if (!mounted) return;
    var canContinue = false;
    try {
      canContinue = await _channel.resume();
    } catch (_) {
      canContinue = false; // a failed probe can never promise a session
    }
    if (!mounted) return;
    setState(() => _checkpointLive = canContinue);
    final ReviewResult? review = await Navigator.of(context).push(
      MaterialPageRoute<ReviewResult>(
        builder: (_) => ReviewScreen(scan: scan, canContinue: canContinue),
      ),
    );
    if (!mounted) return;
    await _handleReviewResult(review ?? ReviewResult.done);
  }

  /// The review's outcome, on a route that may still hold a live checkpoint:
  ///
  /// - `continueScanning` → back to `recording` on the SAME session (after
  ///   one re-probe: a session that died under the review — backgrounding
  ///   tears ARCore down — is never "continued"; the saved scan stands);
  /// - `done` / `scanAgain` → native `finish` finalizes and CLOSES the
  ///   session, camera and grid; its mesh result is ignored, because the
  ///   on-disk checkpoint is already the latest scan. Then pop onward;
  /// - `discarded` → native `cancel` closes everything without a result
  ///   (the review already deleted the saved scan), then pop.
  Future<void> _handleReviewResult(ReviewResult review) async {
    switch (review) {
      case ReviewResult.continueScanning:
        var alive = false;
        try {
          alive = await _channel.resume();
        } catch (_) {
          alive = false;
        }
        if (!mounted) return;
        if (!alive) {
          // The session died under the review (backgrounding tears ARCore
          // down): the saved scan stands. A probe that answers false is
          // not a teardown, though — and the dispose guard cannot close it
          // (the phase is still `finishing`, so `_nativeSessionOpen` reads
          // false). On Android the lifecycle resume request armed on return
          // can even re-run the session after this probe, and an open
          // recording writer must never outlive the deletion below: close
          // the native side for good first.
          setState(() {
            _checkpointLive = false;
            _checkpointScan = null;
            // Closed by the cancel below: dispose must not repeat it.
            _nativeSessionClosed = true;
          });
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                'The capture session has ended — the saved scan is in your '
                'library.',
              ),
            ),
          );
          try {
            await _channel.cancel();
          } catch (_) {
            // The session is believed dead already; a failed cancel must
            // not trap the user on the way out.
          }
          // The checkpoint saved before the review never links the
          // session's recording (the link is only written after the
          // finalizing finish, which never ran here), so the still-open
          // `.partial` would sit under recordings/<ts>/ forever as an
          // incomplete entry. Only now, AFTER the cancel closed the native
          // writer (it must never write again after a deletion), remove the
          // folder — unless a saved scan still links it
          // (deleteOrphanRecording refuses then, and it is a no-op without
          // the folder). The exit goes through regardless.
          final recordingDir = _recordDir;
          _recordDir = null;
          // `frames.str1` — the native Recording.kt file name.
          await ScanStore.deleteOrphanRecording(
            recordingDir == null ? null : p.join(recordingDir, 'frames.str1'),
          );
          if (mounted) Navigator.of(context).pop(CaptureScreenResult.done);
          return;
        }
        await _continueScanning();

      case ReviewResult.done || ReviewResult.scanAgain:
        final result = review == ReviewResult.done
            ? CaptureScreenResult.done
            : CaptureScreenResult.scanAgain;
        // The saved checkpoint scan is cleared below, but its recording is
        // only linked AFTER the finalizing finish returns (see there) — its
        // id is what the closed recording's path is attached to.
        final checkpointScanId = _checkpointScan?.id;
        setState(() {
          _checkpointScan = null;
          // The finishing indicator must not show the last checkpoint's
          // completed stage while the finalizing finish runs.
          _processStage = null;
          // The session is closing for good: the provisional live objects
          // are discarded — the post-capture fit (Phase 1) is authoritative.
          _liveObjects = const [];
          _liveVerdict = null;
          _pendingLiveFit = null;
          // `_checkpointLive` deliberately stays TRUE here: the session is
          // only closed once the finalizing finish SUCCEEDS. If it throws,
          // the route still pops (the user chose Done) but the dispose
          // guard below sees the live flag and cancels the possibly-still-
          // open native session.
        });
        // A direct finish (including the checkpoint fallback) already closed
        // the native session and supplied the final diagnostics used by the
        // first save. Only a genuinely live checkpoint needs closing here.
        if (!_nativeSessionClosed) {
          try {
            final finish = await _channel.finish();
            // Finalization succeeded — the session is closed for good (by
            // this finish, so dispose does not cancel it again).
            if (mounted) {
              setState(() {
                _checkpointLive = false;
                _nativeSessionClosed = true;
              });
            }
            // Link the file closed by THIS finish and replace the checkpoint's
            // live diagnostics with this result's closed-recorder counters.
            // Older iOS plugins may omit the path even after a healthy rename;
            // in that case the unique session directory is the fallback. The
            // store verifies that the final file exists before writing a link.
            var recordingPath = finish.scan.recordingPath;
            if (recordingPath == null &&
                !kIsWeb &&
                defaultTargetPlatform == TargetPlatform.iOS &&
                _record &&
                _recordDir != null) {
              final sessionPath = p.join(_recordDir!, 'frames.str1');
              if (await File(sessionPath).exists()) {
                recordingPath = sessionPath;
              }
            }
            if (checkpointScanId != null && recordingPath != null) {
              try {
                await ScanStore.attachRecording(
                  checkpointScanId,
                  recordingPath,
                  diagnosticsJson: finish.scan.diagnosticsJson,
                );
              } catch (_) {
                // The saved scan stands; the linkage is evidence only.
              }
            }
          } catch (e) {
            // The user chose Done: the scan is saved, so a failed
            // finalization must still pop — reported, not swallowed.
            if (!mounted) return;
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text('Could not close the capture session: $e'),
              ),
            );
          }
        }
        if (mounted) Navigator.of(context).pop(result);

      case ReviewResult.discarded:
        setState(() {
          _checkpointLive = false;
          _checkpointScan = null;
          // Closed by the cancel below: dispose must not repeat it.
          _nativeSessionClosed = true;
        });
        try {
          await _channel.cancel();
        } catch (_) {
          // The scan is already deleted; a failed cancel must not trap the
          // user on a session that is going away regardless.
        }
        // The review deleted the saved checkpoint scan, and a checkpoint
        // result never carried a recordingPath — without this cleanup the
        // session's recording folder would sit under recordings/<ts>/
        // forever as an incomplete entry. Only now, AFTER the cancel closed
        // the native writer (it must never write again after a deletion),
        // remove the folder — unless a saved scan still links it
        // (deleteOrphanRecording refuses then, and it is a no-op without
        // the folder). The exit goes through regardless.
        final recordingDir = _recordDir;
        _recordDir = null;
        await ScanStore.deleteOrphanRecording(
          recordingDir == null
              ? null
              : p.join(recordingDir, 'frames.str1'), // native Recording.kt name
        );
        if (mounted) Navigator.of(context).pop(CaptureScreenResult.discarded);
    }
  }

  /// Back to `recording` on the SAME checkpoint session: no new start
  /// generation, so every live metric deliberately survives — the elapsed
  /// clock resumes from where it stopped, and vertex count, loop info and
  /// status stay on the HUD. What resets is the per-finish UI: the
  /// processing stage/metrics, (defensively) the unsaved panel, and the
  /// Phase 3 drift state (seam line / stale set / tracking-lost note /
  /// forced-refit flag). The event subscription was cancelled before the
  /// checkpoint, so it is re-established here for the continued capture.
  Future<void> _continueScanning() async {
    if (!mounted) return;
    setState(() {
      _phase = capturePhaseTransition(
        _phase,
        CaptureAction.checkpointContinued,
        hasGeometry: _geometryExists,
      );
      _processStage = null;
      _processMetrics = null;
      _unsavedScan = null;
      _unsavedRawMeshBlob = null;
      _unsavedRawCloudBlob = null;
      _saveBusy = false;
      // Live fitting RESUMES on the continued session: the warm-start
      // objects, verdict and enough-moment all survive (the scan is one
      // session), but the sequence gate resets — a continued checkpoint may
      // restart the native liveSeq — and no half-queued snapshot survives
      // the pause.
      _liveSeqGate.reset();
      _pendingLiveFit = null;
      _liveFitBusy = false;
      // Drift state must not leak across the review boundary either: a seam
      // line, a frozen stale set, a "tracking lost" note or a forced-refit
      // flag set just before Finish would otherwise survive the Continue
      // (and persist indefinitely — the fit that clears them landed before
      // the checkpoint). The overlay was cleared at the checkpoint; the
      // next fit after Continue resumes drawing at full opacity and
      // warm-starts normally.
      _seamGuidance = null;
      _overlayStaleIds = const {};
      _liveTrackingLost = false;
      _refitWithoutWarmStart = false;
    });
    _sub = _channel.events().listen(_onEvent);
    _startElapsedTicker();
    // A checkpoint taken (and continued) inside the stabilising window is a
    // rare but legal path: the window restarts with the continued session.
    if (_stabilising) _restartStabiliseWindow();
  }

  /// A copy of [s] carrying [preset] — everything else identical, except the
  /// id when [id] is given. `Scan.id` and `Scan.preset` are final, and this
  /// is the place that needs to vary them: a continued scan's next checkpoint
  /// must overwrite the previous checkpoint's library entry ([ScanStore.save]
  /// derives the scan directory from the id), so the first checkpoint's id is
  /// re-attached before processing copies the scan — and the preset chosen
  /// for the capture (the same `_mode` sent to native `start`) rides along so
  /// processing, the report and exports know how the scan was made.
  static Scan _withPreset(Scan s, ScanPreset preset, {String? id}) => Scan(
        id: id ?? s.id,
        createdAt: s.createdAt,
        quality: s.quality,
        preset: preset,
        mesh: s.mesh,
        pointCloud: s.pointCloud,
        // The native cloud's provenance must survive this copy: for
        // `fused-voxels` the processing pass KEEPS this cloud (it does not
        // rebuild it from the mesh), and a lost origin would silently
        // downgrade the scan to the inferred statement.
        pointCloudOrigin: s.pointCloudOrigin,
        name: s.name,
        gravityAligned: s.gravityAligned,
        geo: s.geo,
        planes: s.planes,
        loop: s.loop,
        calibration: s.calibration,
        diagnosticsJson: s.diagnosticsJson,
        recordingPath: s.recordingPath,
        processMetricsJson: s.processMetricsJson,
      );

  /// Re-attempt persisting the unsaved scan (its raw artifacts travel with
  /// it, exactly as the first save would have written them). Success →
  /// review, as a normal finish; another failure keeps the unsaved state on
  /// screen — the scan is still not lost.
  Future<void> _retrySave() async {
    final scan = _unsavedScan;
    if (scan == null || _saveBusy) return;
    setState(() => _saveBusy = true);
    try {
      await ScanStore.save(
        scan,
        rawMeshBlob: _unsavedRawMeshBlob,
        rawCloudBlob: _unsavedRawCloudBlob,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _saveBusy = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Scan could not be saved: $e')),
      );
      return;
    }
    if (!mounted) return;
    setState(() {
      _unsavedScan = null;
      _unsavedRawMeshBlob = null;
      _unsavedRawCloudBlob = null;
      _saveBusy = false;
    });
    await _openReview(scan);
  }

  /// Throw the unsaved scan away — with confirmation, because nothing was
  /// ever persisted. The capture session already ended (every finalization
  /// tears it down), so leaving is a plain pop; nothing is saved on this
  /// path.
  Future<void> _discardUnsaved() async {
    final discard = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Discard unsaved scan?'),
        content: const Text(
          'The processed scan was never saved to this device — discarding '
          'deletes it permanently.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Keep scan'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Discard'),
          ),
        ],
      ),
    );
    if (!(discard ?? false)) return;
    if (!mounted) return;
    // The save failed midway: ScanStore.save writes geometry BEFORE
    // scan.json, so a half-written scan directory — and, when the failure
    // came after recording.json, its linked recordings directory — can be
    // stranded on disk (invisible to the library: list() skips directories
    // without scan.json). Nothing was EVER persisted from this session, so
    // delete the half-written directory and unlink this session's
    // recording. A successfully saved checkpoint scan is never touched
    // here: this path only runs while _unsavedScan != null.
    final orphanId = _unsavedScan?.id;
    final orphanRecording = _unsavedScan?.recordingPath;
    // The checkpoint session (if any) is being thrown away with the scan:
    // close it explicitly — a discard must never leave a live session
    // behind the popping route.
    setState(() {
      _unsavedScan = null;
      _unsavedRawMeshBlob = null;
      _unsavedRawCloudBlob = null;
      _checkpointLive = false;
      _checkpointScan = null;
      // Closed by the cancel below: dispose must not repeat it.
      _nativeSessionClosed = true;
    });
    try {
      await _channel.cancel();
    } catch (_) {
      // Nothing was saved; a failed cancel must not block the discard.
    }
    if (orphanId != null) {
      try {
        await ScanStore.delete(orphanId);
      } catch (_) {
        // Best-effort cleanup — the discard itself must still go through.
      }
    }
    await ScanStore.deleteOrphanRecording(orphanRecording);
    // A CHECKPOINT's unsaved scan carries no recordingPath (the checkpoint
    // result never has one), yet the session did record into `_recordDir`:
    // remove that folder too — only now, AFTER the cancel above closed the
    // native writer. On the plain path `orphanRecording` points into the
    // same folder, so this is a calm no-op (the directory is already gone).
    // A checkpoint scan that WAS saved from an earlier Continue keeps its
    // recording: deleteOrphanRecording refuses folders a saved scan still
    // links. A missing folder (recording off, simulate) is a no-op too.
    final recordingDir = _recordDir;
    _recordDir = null;
    await ScanStore.deleteOrphanRecording(
      recordingDir == null
          ? null
          : p.join(recordingDir, 'frames.str1'), // native Recording.kt name
    );
    if (mounted) {
      Navigator.of(context).pop(CaptureScreenResult.discarded);
    }
  }

  /// Export sheet for the UNSAVED scan: the same formats the viewer offers,
  /// driven straight from the in-memory scan — no persistence required, so a
  /// copy can leave the device even though the save failed.
  void _showUnsavedExportSheet() {
    final scan = _unsavedScan;
    if (scan == null) return;
    final cloudOnly = scan.mesh.isEmpty;
    final theme = Theme.of(context);
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: theme.bottomSheetTheme.modalBackgroundColor ??
          theme.colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetContext) {
        final sheetTheme = Theme.of(sheetContext);
        return SafeArea(
          // Scrollable, unlike the viewer's sheet: the format list must fit
          // short screens (a modal sheet is capped at ~9/16 of the height).
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const SizedBox(height: Insets.s),
                const Text(
                  'Export unsaved scan to…',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: Insets.s),
                for (final f in ExportService.offered)
                  ListTile(
                    enabled: !cloudOnly || !ExportService.formatNeedsMesh(f),
                    title: Text(
                      f.label,
                      style: TextStyle(
                        color: cloudOnly && ExportService.formatNeedsMesh(f)
                            ? sheetTheme.colorScheme.onSurface
                                .withValues(alpha: 0.38)
                            : null,
                      ),
                    ),
                    // The plane deliverables' summary line (R20): how many
                    // planes are written and how many were left out as
                    // doubtful; PTS gets its cloud summary instead.
                    subtitle: _exportSummaryText(scan, f),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: (cloudOnly && ExportService.formatNeedsMesh(f))
                        ? null
                        : () {
                            Navigator.of(sheetContext).pop();
                            _exportUnsavedAs(f);
                          },
                  ),
                const SizedBox(height: Insets.s),
              ],
            ),
          ),
        );
      },
    );
  }

  /// Share the unsaved scan's mesh via the system share sheet — the same
  /// [ExportService] path the viewer uses.
  Future<bool?> _askExportIncludeLocation(ExportFormat f) =>
      askExportIncludeLocation(context, f);

  Future<bool?> _askExportIncludeDoubtfulPlanes(ExportFormat f) =>
      askExportIncludeDoubtfulPlanes(context, f);

  /// The summary line under the DXF/IFC rows (R20) and the PTS cloud row:
  /// null for other formats.
  Widget? _exportSummaryText(Scan scan, ExportFormat f) {
    final summary = ExportService.planeExportSummary(scan, f) ??
        ExportService.ptsExportSummary(scan, f);
    return summary == null
        ? null
        : Text(summary, style: const TextStyle(fontSize: 11));
  }

  Future<void> _exportUnsavedAs(ExportFormat format) async {
    final scan = _unsavedScan;
    if (scan == null) return;
    // Location is opt-in for the two formats that can carry the geotag (E57,
    // IFC) — the same ask the viewer makes. A dismissal exports nothing.
    var includeLocation = false;
    if (scan.geo != null &&
        (format == ExportFormat.e57 || format == ExportFormat.ifc)) {
      final choice = await _askExportIncludeLocation(format);
      if (choice == null || !mounted) return;
      includeLocation = choice;
    }
    // Doubtful planes are opt-in too (R20): the CAD/BIM plane deliverables
    // write only firm planes by default — asked in the same place and style
    // as the location ask. A dismissal exports nothing.
    var includeDoubtful = false;
    if (formatCarriesPlaneStanding(format) &&
        ExportService.hasDoubtfulPlanes(scan)) {
      final choice = await _askExportIncludeDoubtfulPlanes(format);
      if (choice == null || !mounted) return;
      includeDoubtful = choice;
    }
    try {
      await _export.shareToTools(
        scan,
        format,
        includeLocation: includeLocation,
        includeDoubtful: includeDoubtful,
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Export failed: $e')),
      );
    }
  }

  /// Nothing has been integrated — finishing would archive an empty scan.
  /// Ask: keep scanning, or discard the session entirely. One-shot: while
  /// the dialog is open, Finish is disabled ([_emptyFinishDialogOpen]) so a
  /// double tap opens exactly one dialog.
  Future<void> _confirmEmptyFinish() async {
    if (_emptyFinishDialogOpen) return;
    _emptyFinishDialogOpen = true;
    try {
      final discard = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Nothing has been captured yet'),
          content: const Text(
            'No geometry has been integrated so far — finishing now would '
            'produce an empty scan. Keep moving to capture, or discard the '
            'session.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('Keep scanning'),
            ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('Discard'),
            ),
          ],
        ),
      );
      if (discard ?? false) await _cancel();
    } finally {
      _emptyFinishDialogOpen = false;
    }
  }

  /// Top-left Close — and the system back gesture while a decision is needed
  /// (see the [PopScope] in [build]). With an unsaved processed scan, route
  /// to the same confirmed discard the unsaved panel offers (no save, no
  /// navigation with geometry in hand). On a live session with geometry,
  /// confirm the discard first; otherwise close immediately as today. (An
  /// errored session closes immediately too: the field is already gone, so
  /// "discard?" would be a lie about something that can still be kept.)
  Future<void> _onCloseTapped() async {
    if (_unsavedScan != null) {
      await _discardUnsaved();
      return;
    }
    final liveScan =
        _phase == CapturePhase.recording || _phase == CapturePhase.paused;
    if (liveScan && _geometryExists) {
      final discard = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Discard scanned geometry?'),
          content: Text(
            _checkpointLive
                ? "Closing now discards this session's new geometry. The "
                    'saved checkpoint scan stays in your library.'
                : 'Closing now discards everything captured in this session.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('Keep scanning'),
            ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('Discard'),
            ),
          ],
        ),
      );
      if (!(discard ?? false)) return;
    }
    await _cancel();
  }

  /// Tear the session down and leave the screen — robustly. Whatever is
  /// stacked above this route goes WITH it: popUntil on the ROOT navigator
  /// removes the capture route and any open dialog above it, so a
  /// backgrounding cancel can never pop just the Close/Discard dialog and
  /// leave a dead "Recording" HUD behind. A thrown native cancel must not
  /// trap the user on a dying session either.
  Future<void> _cancel() async {
    _checkpointLive = false;
    // Closed here and now: dispose must not cancel it a second time.
    _nativeSessionClosed = true;
    final savedScan = _checkpointScan;
    _checkpointScan = null;
    final recordingDir = _recordDir;
    _recordDir = null;
    _elapsedTicker?.cancel();
    _stabiliseTimer?.cancel();
    _clearLiveOverlay();
    await _sub?.cancel();
    try {
      await _channel.cancel();
    } catch (_) {
      // The exit must go through even if the native session is already gone.
    }
    // Recording with no scan ever saved from this session: the STR1
    // directory would sit under recordings/<ts>/ forever — remove it. A
    // saved CHECKPOINT scan does not change that while it does not LINK
    // the recording: a continued session torn down here (backgrounding,
    // Close/back) never reached the finalizing finish, so its recording is
    // still an open `.partial` linked to nothing. (deleteOrphanRecording
    // refuses recordings a saved scan links anyway; the recordingPath
    // check skips linked ones entirely.)
    if (savedScan == null || savedScan.recordingPath == null) {
      await ScanStore.deleteOrphanRecording(
        recordingDir == null
            ? null
            : p.join(recordingDir, 'frames.str1'), // native Recording.kt name
      );
    }
    if (mounted) {
      Navigator.of(context, rootNavigator: true)
          .popUntil((route) => route.isFirst);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _elapsedTicker?.cancel();
    _stabiliseTimer?.cancel();
    _stallTimer?.cancel();
    _sub?.cancel();
    // The native overlay must not outlive this screen either — same
    // fire-and-forget discipline as the session cancel below (dispose
    // cannot await). A no-op when the flag was off.
    _clearLiveOverlay();
    // An open native session must never outlive this screen without the
    // user's decision. The normal paths close it explicitly (finish on
    // Done/Scan again, cancel on Discard/Close, and the PopScope asks before
    // a back gesture leaves a live session), but if this route is torn down
    // anyway — e.g. the navigator itself is disposed while the review is on
    // top — close the native session here, fire-and-forget: dispose cannot
    // await. Covers a live scan, a checkpoint in flight, a live checkpoint
    // session and the unsaved state alike (see [_nativeSessionOpen]).
    if (_nativeSessionOpen) {
      _checkpointLive = false;
      _cancelNativeSession();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // An unsaved processed scan is the one condition the phase machine can't
    // express: the session is over and something is wrong. The chip says so.
    final chip = _unsavedScan != null
        ? CaptureStatusKind.error
        : captureStatusKind(
            _status,
            state: _statusState,
            phase: _phase,
          );
    return PopScope<Object?>(
      // The system back gesture must never silently drop a scan or leave a
      // session running (see the pattern in ReviewScreen): wherever the
      // Close button does more than pop, the pop is intercepted and takes
      // that same path — the same confirmation, in the same words, and on
      // confirm the same cancel. Programmatic pops (the exits below) are
      // not affected by canPop.
      canPop: !_backTakesClosePath,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        // A checkpoint is in flight and nothing is unsaved: Close is
        // disabled then too, so the gesture is held here. Popping now would
        // tear the screen down mid-extraction and lose the scan silently;
        // the review that opens on top asks its own question.
        if (_phase == CapturePhase.finishing && _unsavedScan == null) return;
        _onCloseTapped();
      },
      child: _buildHud(context, chip),
    );
  }

  /// The HUD itself (everything inside the [PopScope] built by [build]).
  Widget _buildHud(BuildContext context, CaptureStatusKind chip) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          // The native AR camera + live depth overlay renders here (Android
          // and iOS — the same `structura/ar_view` view type on both).
          // Elsewhere (simulator / desktop) the honest placeholder stays,
          // since capture needs a real depth-capable device anyway.
          const Positioned.fill(child: _ArSurface()),

          // Fixed dark scrims — theme-independent — keep the HUD readable
          // over any camera feed.
          const Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: _Scrim(height: 160, fromTop: true),
          ),
          const Positioned(
            bottom: 0,
            left: 0,
            right: 0,
            child: _Scrim(height: 260, fromTop: false),
          ),

          // Camera image hidden and nothing measured yet: the native view is
          // one flat dark grey — one calm hint so that doesn't read as a
          // frozen app. IgnorePointer: it must never eat a touch.
          if (_showCameraHint)
            const Positioned.fill(
              child: IgnorePointer(
                child: Center(
                  child: Text(
                    'Point the phone at a surface and move slowly',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Colors.white54, fontSize: 14),
                  ),
                ),
              ),
            ),

          // top chrome: Close, status chip, Details toggle
          SafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.all(Insets.m),
                  child: Row(
                    children: [
                      _HudIconButton(
                        icon: Icons.close,
                        tooltip: 'Close',
                        // Disabled mid-finish; live again in the unsaved
                        // state, where it routes to the confirmed discard.
                        onPressed: _phase == CapturePhase.finishing &&
                                _unsavedScan == null
                            ? null
                            : _onCloseTapped,
                      ),
                      Expanded(
                        child: Center(
                          child: _live ? _StatusChip(kind: chip) : null,
                        ),
                      ),
                      if (_live)
                        _HudIconButton(
                          icon: _detailsOpen ? Icons.info : Icons.info_outline,
                          tooltip:
                              _detailsOpen ? 'Hide details' : 'Show details',
                          onPressed: () =>
                              setState(() => _detailsOpen = !_detailsOpen),
                        ),
                      if (_live && _hasMiniMapData)
                        _HudIconButton(
                          icon: _mapOpen ? Icons.map : Icons.map_outlined,
                          tooltip: _mapOpen ? 'Hide map' : 'Show map',
                          onPressed: () =>
                              setState(() => _mapOpen = !_mapOpen),
                        ),
                    ],
                  ),
                ),
                if (_live && _voxelCapReached)
                  // The scan-area-full marker: the grid is at its hard cap and
                  // every new surface is being refused (Android only — the
                  // cap state arrives in the progress event's
                  // `voxelCapReached`). A visible flag over the camera view,
                  // not just the bottom guidance line: the user can act while
                  // the phone points away from the HUD. IgnorePointer: it
                  // must never eat a touch meant for the camera view. The
                  // HUD column stretches its children, so the Align keeps
                  // the pill hugging the left edge instead of stretching
                  // into a full-width bar (same as the details panel and
                  // the mini-map).
                  const Padding(
                    padding: EdgeInsets.only(bottom: Insets.s),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: IgnorePointer(
                        child: _VoxelCapMarker(),
                      ),
                    ),
                  ),
                if (_live && _mapOpen && _hasMiniMapData)
                  // The mini-map: a small top-down view of the walked path
                  // and the fused grid's footprint (XZ world metres, Y up,
                  // origin at the session start). Right-aligned so it stays
                  // clear of the status chip; the toggle lives in the row
                  // above, and builds without map data (iOS, older Android)
                  // never show either the map or its toggle.
                  Padding(
                    padding: const EdgeInsets.only(bottom: Insets.s),
                    child: Align(
                      alignment: Alignment.topRight,
                      child: Padding(
                        padding: const EdgeInsets.only(right: Insets.m),
                        child: _MiniMap(
                          pathXZ: _walkPath!,
                          extentMeters: _gridExtent,
                        ),
                      ),
                    ),
                  ),
                if (_live && _detailsOpen)
                  Flexible(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: Insets.m),
                      child: Align(
                        alignment: Alignment.topLeft,
                        child: _DetailsPanel(
                          mode: _mode,
                          record: _record,
                          liveSurfacePreview: _liveSurfacePreview,
                          onLiveSurfacePreview: _setLiveSurfacePreview,
                          showCamera: _showCamera,
                          onShowCamera: _setShowCamera,
                          pointOcclusion: _pointOcclusion,
                          pointOcclusionAvailable: _pointOcclusionAvailable,
                          onPointOcclusion: _setPointOcclusion,
                          recordSecondDepth: _recordSecondDepth,
                          recordSecondDepthAvailable: _recordSecondDepthAvailable,
                          onRecordSecondDepth: _setRecordSecondDepth,
                          appliedConfig: _appliedConfig,
                          integrationMode: _integrationMode,
                          rawStatus: _status,
                          counters: _counters,
                          loopDrift: _loopDrift,
                          // Live fitting (Phase 2): the provisional objects
                          // summary and the last fit's moment.
                          liveObjects: _liveVectorize && _liveObjects.isNotEmpty
                              ? liveObjectsSummary(_liveObjects)
                              : null,
                          liveFitAt: _lastLiveFitSeconds != null
                              ? 'at ${formatCaptureElapsed(Duration(seconds: _lastLiveFitSeconds!))} elapsed'
                              : null,
                          // Drift handling (Phase 3): the honest staleness
                          // labels — tracking loss dims everything until the
                          // forced re-fit lands; per-object "updated" labels
                          // disclose region changes between fits.
                          liveStaleNote:
                              _liveVectorize && _liveTrackingLost && _liveObjects.isNotEmpty
                                  ? 'provisional — tracking lost, refitting'
                                  : null,
                          liveUpdatedNote:
                              _liveVectorize && _liveUpdatedIds.isNotEmpty
                                  ? '${_liveUpdatedIds.length} of ${_liveObjects.length} '
                                      'updated since the last fit'
                                  : null,
                          // The aim-to-fit preview's cheap diagnostics: how
                          // many points the last attempt selected, how long it
                          // took (measured wall time — honest, not a score).
                          aimFit: _aimSeen
                              ? '$_aimFitPoints points, '
                                  '${_aimFitMs.toStringAsFixed(1)} ms'
                              : null,
                          // Live coverage for the Details row: the relative
                          // numbers straight from the capture events (the
                          // empty pre-event state shows the placeholder).
                          sectors: _sectors,
                          floorCoverage: _floorCoverage,
                          ceilingCoverage: _ceilingCoverage,
                          cameraYawDeg: _cameraYawDeg,
                          // Absolute coverage (I04): the measured shares +
                          // goals + tracking words + the two warnings, under
                          // the bars. Null until geometry was delivered.
                          absoluteCoverage: _absoluteCoverage,
                          trackingWords: coverageTrackingWords(chip),
                          voxelFill: _voxelFill,
                          voxelCapReached:
                              (_voxelFill != null || _voxelCapReached)
                                  ? _voxelCapReached
                                  : null,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),

          // pre-capture chooser: Room vs Object is EXPLICIT, frame recording
          // is opt-in, and capture starts only on the user's tap. Skipped
          // entirely when a preset was supplied from the setup sheet.
          if (_phase == CapturePhase.choosing)
            SafeArea(
              child: Align(
                alignment: Alignment.bottomCenter,
                child: Padding(
                  padding: const EdgeInsets.only(bottom: Insets.l),
                  child: _ModeChooser(
                    mode: _mode,
                    record: _record,
                    onMode: (m) => setState(() => _mode = m),
                    onRecord: (r) => setState(() => _record = r),
                    onStart: _startCapture,
                  ),
                ),
              ),
            ),

          // bottom HUD: primary metric, guidance, session controls
          if (_live)
            SafeArea(
              child: Align(
                alignment: Alignment.bottomCenter,
                child: Padding(
                  padding: const EdgeInsets.only(
                    left: Insets.m,
                    right: Insets.m,
                    bottom: Insets.l,
                  ),
                  child: _BottomHud(
                    phase: _phase,
                    kind: chip,
                    vertexCount: _vertexCount,
                    elapsedSeconds: _elapsedSeconds,
                    sectors: _live ? _sectors : const [],
                    floorCoverage: _floorCoverage,
                    ceilingCoverage: _ceilingCoverage,
                    cameraYawDeg: _cameraYawDeg,
                    voxelFill: _voxelFill,
                    voxelCapReached: _voxelCapReached,
                    stableCoverageGuidance: _stableGuidance,
                    seamGuidance: _seamGuidance,
                    stabilising: _stabilising,
                    aimLine: _aimHudLine(),
                    processStage: _processStage,
                    errorDetail: _errorDetail,
                    unsaved: _unsavedScan != null,
                    saveBusy: _saveBusy,
                    onPause: _pause,
                    onResume: _resume,
                    onFinish: _finish,
                    onRetry: _startCapture,
                    onClose: _cancel,
                    onRetrySave: _retrySave,
                    onExportUnsaved: _showUnsavedExportSheet,
                    onDiscardUnsaved: _discardUnsaved,
                  ),
                ),
              ),
            ),

          if (_phase == CapturePhase.preparing)
            const Center(child: CircularProgressIndicator()),
        ],
      ),
    );
  }
}

/// The bottom HUD column. Every visible/enable decision derives from [phase]:
/// recording → Pause + Finish; paused → Resume + Finish (clock frozen);
/// starting → both visible but disabled; finishing → the processing
/// indicator, or the unsaved recovery panel while a processed scan awaits
/// persistence; error → the recovery panel.
class _BottomHud extends StatelessWidget {
  const _BottomHud({
    required this.phase,
    required this.kind,
    required this.vertexCount,
    required this.elapsedSeconds,
    this.sectors = const [],
    this.floorCoverage = 0,
    this.ceilingCoverage = 0,
    this.cameraYawDeg = 0,
    this.voxelFill,
    this.voxelCapReached = false,
    this.stableCoverageGuidance,
    this.seamGuidance,
    this.stabilising = false,
    this.aimLine,
    this.processStage,
    this.errorDetail,
    this.unsaved = false,
    this.saveBusy = false,
    required this.onPause,
    required this.onResume,
    required this.onFinish,
    required this.onRetry,
    required this.onClose,
    required this.onRetrySave,
    required this.onExportUnsaved,
    required this.onDiscardUnsaved,
  });

  final CapturePhase phase;
  final CaptureStatusKind kind;
  final int vertexCount;
  final int elapsedSeconds;

  /// Spatial coverage for the compass (see [CaptureEvent.sectorCoverage]).
  /// Empty list: nothing observed yet → no compass, no coverage guidance.
  final List<double> sectors;
  final double floorCoverage;
  final double ceilingCoverage;
  final double cameraYawDeg;

  /// Native voxel-grid fill (0..1) and hard-cap state (see
  /// [CaptureEvent.voxelFill]). While a grid warning is active it REPLACES
  /// the coverage guidance line — one message at a time — because "finish
  /// soon" outranks "keep covering sectors".
  final double? voxelFill;
  final bool voxelCapReached;

  /// The hysteresis-stabilized coverage guidance (see [GuidanceStabilizer]),
  /// computed by the screen's state per event — NOT re-derived here per
  /// build, or the raw per-event flip would read as flicker.
  final String? stableCoverageGuidance;

  /// The one-shot loop-seam line (Phase 3, live fitting on): shown above the
  /// stabilized guidance until the forced re-fit lands, then null. The
  /// voxel-grid warning still outranks it.
  final String? seamGuidance;

  /// True while the stabilising window is open (capture just started,
  /// tracking has not held [kStabilisationDuration] yet): the guidance line
  /// becomes the stabilising instruction and the elapsed clock stays at
  /// 0:00. The one-shot seam line still outranks it — a drift disclosure
  /// must not be suppressed by the transient window.
  final bool stabilising;

  /// The aim-to-fit HUD line, under the guidance: the recognised surface's
  /// class/RMS/extents while aiming, the prompt while nothing is recognised,
  /// null before the first aim-capable snapshot (no line at all then).
  final String? aimLine;
  final ProcessStage? processStage;
  final String? errorDetail;

  /// A processed scan is waiting to be persisted — shown instead of the
  /// finishing indicator (the save failed; Retry/Export/Discard are live).
  final bool unsaved;

  /// True while the unsaved scan's save is in flight.
  final bool saveBusy;

  final VoidCallback onPause;
  final VoidCallback onResume;
  final VoidCallback onFinish;
  final VoidCallback onRetry;
  final VoidCallback onClose;
  final VoidCallback onRetrySave;
  final VoidCallback onExportUnsaved;
  final VoidCallback onDiscardUnsaved;

  @override
  Widget build(BuildContext context) {
    // One guidance line, priority-ordered: an active voxel-grid warning
    // replaces the coverage guidance (one message at a time) — the grid
    // filling up is the most urgent thing the user can act on. The loop-seam
    // line (Phase 3) outranks the ordinary guidance while a seam re-fit is
    // pending; it is one-shot and clears when that fit lands. The
    // stabilising instruction takes the recording slot for the first
    // [kStabilisationDuration] of the session. The stalled-scan sentence
    // lives INSIDE [stableCoverageGuidance] (see [_guidanceCandidate]):
    // below the coverage-gap and live-verdict sentences, never overriding
    // them — and the stabilising slot here outranks it wholesale.
    final guidance = voxelGridWarning(
          voxelFill: voxelFill,
          voxelCapReached: voxelCapReached,
        ) ??
        (phase == CapturePhase.recording
            ? seamGuidance ??
                (stabilising
                    ? kStabilisingGuidance
                    : stableCoverageGuidance ?? captureGuidance(kind))
            : captureGuidance(kind));
    final sessionActive =
        phase == CapturePhase.recording || phase == CapturePhase.paused;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        // Primary metric: actual vertex count + elapsed time. Never a
        // coverage percentage — that estimate is not shown anywhere.
        // Wrap, not Row: at 1.6× text scale on a 360 dp screen the two
        // numbers cannot share one line — the wrap drops the clock to a
        // centred second line instead of clipping it off-screen.
        if (phase != CapturePhase.error)
          Wrap(
            alignment: WrapAlignment.center,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: Insets.s,
            runSpacing: Insets.xs,
            children: [
              // Compass: observed sectors relative to where the phone points
              // now (forward = up). Shows only once something is observed.
              if (sectors.isNotEmpty)
                CoverageCompass(
                  sectors: sectors,
                  cameraYawDeg: cameraYawDeg,
                  floorCoverage: floorCoverage,
                  ceilingCoverage: ceilingCoverage,
                ),
              if (sectors.isNotEmpty) const SizedBox(width: Insets.m),
              Text(
                '${_fmt(vertexCount)} pts',
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 24,
                  fontWeight: FontWeight.w700,
                ),
              ),
              Text(
                formatCaptureElapsed(Duration(seconds: elapsedSeconds)),
                key: const ValueKey('capture_elapsed'),
                style: const TextStyle(
                  color: Colors.white70,
                  fontSize: 20,
                  fontFeatures: [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
        if (guidance != null && phase != CapturePhase.finishing) ...[
          const SizedBox(height: Insets.s),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: Insets.l),
            child: Text(
              guidance,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white70, fontSize: 13),
            ),
          ),
        ],
        // The aim-to-fit line, under the guidance: what the phone is
        // pointing at right now (or the prompt to point it at something).
        // Brighter than the guidance — it is the live recognition feedback.
        if (aimLine != null && phase != CapturePhase.finishing) ...[
          const SizedBox(height: Insets.xs),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: Insets.l),
            child: Text(
              aimLine!,
              key: const ValueKey('capture_aim_line'),
              textAlign: TextAlign.center,
              style: TextStyle(
                color: _hudBlue.withValues(alpha: 0.95),
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
        const SizedBox(height: Insets.s),
        if (phase == CapturePhase.finishing)
          unsaved
              ? _UnsavedPanel(
                  busy: saveBusy,
                  onRetry: onRetrySave,
                  onExport: onExportUnsaved,
                  onDiscard: onDiscardUnsaved,
                )
              : _FinishingIndicator(stage: processStage)
        else if (phase == CapturePhase.error)
          _ErrorPanel(detail: errorDetail, onRetry: onRetry, onClose: onClose)
        else
          // Wrap, not Row: on a 360 dp screen at 1.6× text scale Pause and
          // Finish cannot share one line, and a centred Row clips. When they
          // fit (every normal case) the wrap is pixel-identical; when they
          // don't, Finish drops to a centred second line instead of
          // overflowing off-screen.
          Wrap(
            alignment: WrapAlignment.center,
            spacing: Insets.m,
            runSpacing: Insets.s,
            children: [
              // Exactly one pause/resume control, labelled by phase.
              if (phase == CapturePhase.paused)
                _HudButton(
                  label: 'Resume',
                  icon: Icons.play_arrow,
                  onPressed: onResume,
                )
              else
                _HudButton(
                  label: 'Pause',
                  icon: Icons.pause,
                  onPressed: phase == CapturePhase.recording ? onPause : null,
                ),
              _HudButton(
                label: 'Finish',
                icon: Icons.check,
                prominent: true,
                onPressed: sessionActive ? onFinish : null,
              ),
            ],
          ),
      ],
    );
  }
}

/// A fixed-dark HUD button. [prominent] is the Finish control: solid accent
/// green with dark content so it reads as THE way out of a scan.
class _HudButton extends StatelessWidget {
  const _HudButton({
    required this.label,
    required this.icon,
    required this.onPressed,
    this.prominent = false,
  });

  final String label;
  final IconData icon;
  final VoidCallback? onPressed;
  final bool prominent;

  @override
  Widget build(BuildContext context) {
    return FilledButton.icon(
      onPressed: onPressed,
      icon: Icon(icon, size: 20),
      label: Text(label),
      style: FilledButton.styleFrom(
        backgroundColor:
            prominent ? _hudGreen : Colors.white.withValues(alpha: 0.16),
        foregroundColor: prominent ? Colors.black : Colors.white,
        disabledBackgroundColor: Colors.white.withValues(alpha: 0.10),
        disabledForegroundColor: prominent ? Colors.black38 : Colors.white38,
        padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 14),
        textStyle: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
      ),
    );
  }
}

/// A circular fixed-dark icon button for the top chrome — theme-independent
/// so it stays readable over the camera whether the app theme is light or
/// dark.
class _HudIconButton extends StatelessWidget {
  const _HudIconButton({
    required this.icon,
    required this.tooltip,
    required this.onPressed,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return IconButton(
      tooltip: tooltip,
      onPressed: onPressed,
      style: IconButton.styleFrom(
        backgroundColor: Colors.black.withValues(alpha: 0.55),
        foregroundColor: Colors.white,
        disabledForegroundColor: Colors.white38,
      ),
      icon: Icon(icon),
    );
  }
}

/// The top status chip: icon + text on a fixed dark pill, with a coloured
/// outline as a SECONDARY cue only — never the sole signal.
class _StatusChip extends StatelessWidget {
  const _StatusChip({required this.kind});

  final CaptureStatusKind kind;

  @override
  Widget build(BuildContext context) {
    final (label, icon, color) = _visuals(kind);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: color.withValues(alpha: 0.9)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, color: color, size: 16),
          const SizedBox(width: 6),
          // Flexible, not bare: on a 360 dp screen at 1.6× text scale the
          // label alone exceeds the chip's room, and a min-size Row renders
          // text at intrinsic width — a clipped, overflowing chip. The label
          // wraps instead; the chip stays readable at any scale.
          Flexible(
            child: Text(
              label,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }

  static (String, IconData, Color) _visuals(CaptureStatusKind kind) =>
      switch (kind) {
        CaptureStatusKind.starting => ('Starting', Icons.radar, _hudAmber),
        CaptureStatusKind.recording => (
            'Recording',
            Icons.radio_button_checked,
            _hudGreen,
          ),
        CaptureStatusKind.limitedTracking || CaptureStatusKind.trackingLost => (
            'Limited tracking',
            Icons.location_searching,
            _hudAmber,
          ),
        CaptureStatusKind.waitingForDepth => (
            'Waiting for depth',
            Icons.layers,
            _hudAmber,
          ),
        CaptureStatusKind.paused => (
            'Paused',
            Icons.pause_circle_outline,
            Colors.white,
          ),
        CaptureStatusKind.finishing => (
            'Finishing',
            Icons.hourglass_top,
            _hudAmber,
          ),
        CaptureStatusKind.error => ('Error', Icons.error_outline, _hudRed),
      };
}

/// The scan-area-full marker: a red pill with a box icon and
/// [_scanAreaFullMarker], mirroring [_StatusChip]'s styling so the two read
/// as the same HUD family. Shown while the fused voxel grid is at its hard
/// cap — the grid's own state (`voxelCapReached` in the progress event),
/// never invented on builds that do not report it (iOS, older Android).
class _VoxelCapMarker extends StatelessWidget {
  const _VoxelCapMarker();

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const ValueKey('scan_area_full_marker'),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: _hudRed.withValues(alpha: 0.9)),
      ),
      child: const Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.inventory_2, color: _hudRed, size: 16),
          SizedBox(width: 6),
          Text(
            _scanAreaFullMarker,
            style: TextStyle(
              color: Colors.white,
              fontSize: 13,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}

/// The mini-map: a small top-down card showing the walked path (blue) and
/// the fused grid's footprint (white rectangle), drawn from the progress
/// event's `walkPathXZ` / `gridExtentMeters`. World frame: XZ is the ground
/// plane (Y up), the origin is the session start, and −Z (the phone's
/// initial forward) points UP on the map, so the map reads like a floor
/// plan seen from above with the user starting at its centre heading up.
/// Data arrives only from builds that publish it (Android); the widget is
/// never constructed without at least one path segment.
class _MiniMap extends StatelessWidget {
  const _MiniMap({required this.pathXZ, this.extentMeters});

  /// Flat [x0, z0, x1, z1, …] world metres, even length ≥ 4.
  final List<double> pathXZ;

  /// Flat [minX, minY, minZ, maxX, maxY, maxZ] world metres, or null.
  final List<double>? extentMeters;

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const ValueKey('mini_map'),
      width: 132,
      height: 132,
      decoration: ShapeDecoration(
        color: Colors.black.withValues(alpha: 0.55),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: Colors.white.withValues(alpha: 0.25)),
        ),
      ),
      child: CustomPaint(painter: _MiniMapPainter(pathXZ, extentMeters)),
    );
  }
}

/// Paints the walked path and the grid footprint, uniformly scaled into the
/// card with an 8 px margin and centred. Path always; footprint only when
/// the build sent one.
class _MiniMapPainter extends CustomPainter {
  _MiniMapPainter(this.pathXZ, this.extentMeters);

  final List<double> pathXZ;
  final List<double>? extentMeters;

  @override
  void paint(Canvas canvas, Size size) {
    // World bounds: the path first, widened by the footprint when present.
    var minX = double.infinity, minZ = double.infinity;
    var maxX = double.negativeInfinity, maxZ = double.negativeInfinity;
    for (var i = 0; i + 1 < pathXZ.length; i += 2) {
      minX = math.min(minX, pathXZ[i]);
      maxX = math.max(maxX, pathXZ[i]);
      minZ = math.min(minZ, pathXZ[i + 1]);
      maxZ = math.max(maxZ, pathXZ[i + 1]);
    }
    if (extentMeters != null && extentMeters!.length == 6) {
      minX = math.min(minX, extentMeters![0]);
      minZ = math.min(minZ, extentMeters![2]);
      maxX = math.max(maxX, extentMeters![3]);
      maxZ = math.max(maxZ, extentMeters![5]);
    }
    const margin = 8.0;
    final spanX = (maxX - minX).abs().clamp(1e-6, double.infinity);
    final spanZ = (maxZ - minZ).abs().clamp(1e-6, double.infinity);
    final scale = math.min(
      (size.width - 2 * margin) / spanX,
      (size.height - 2 * margin) / spanZ,
    );
    // Uniform scale, content centred; −Z up means screen y grows with +Z.
    Offset map(double x, double z) => Offset(
          (x - minX) * scale +
              (size.width - spanX * scale) / 2,
          (z - minZ) * scale +
              (size.height - spanZ * scale) / 2,
        );

    if (extentMeters != null && extentMeters!.length == 6) {
      final rect = Rect.fromPoints(
        map(extentMeters![0], extentMeters![2]),
        map(extentMeters![3], extentMeters![5]),
      );
      canvas.drawRect(
        rect,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1
          ..color = Colors.white.withValues(alpha: 0.5),
      );
    }
    // The walked path (a two-point path strokes fine as moveTo+lineTo).
    final line = Path()
      ..moveTo(map(pathXZ[0], pathXZ[1]).dx, map(pathXZ[0], pathXZ[1]).dy);
    for (var i = 2; i + 1 < pathXZ.length; i += 2) {
      final p = map(pathXZ[i], pathXZ[i + 1]);
      line.lineTo(p.dx, p.dy);
    }
    canvas.drawPath(
      line,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..strokeWidth = 2
        ..color = _hudBlue,
    );
    // Where the walk started (white) and where the camera is now (green).
    canvas.drawCircle(
      map(pathXZ[0], pathXZ[1]),
      3,
      Paint()..color = Colors.white.withValues(alpha: 0.9),
    );
    canvas.drawCircle(
      map(pathXZ[pathXZ.length - 2], pathXZ[pathXZ.length - 1]),
      3.5,
      Paint()..color = _hudGreen,
    );
  }

  @override
  bool shouldRepaint(_MiniMapPainter old) =>
      old.pathXZ.length != pathXZ.length ||
      old.extentMeters?.length != extentMeters?.length ||
      !listEquals(old.pathXZ, pathXZ) ||
      !listEquals(old.extentMeters, extentMeters);
}

/// The collapsible technical section: applied config, the RAW native status
/// line, acquisition counters + the throughput line, loop-closure seam. Off
/// by default behind the info toggle — honest diagnostics without stacking
/// them on screen all the time.
class _DetailsPanel extends StatelessWidget {
  const _DetailsPanel({
    required this.mode,
    required this.record,
    required this.liveSurfacePreview,
    required this.onLiveSurfacePreview,
    required this.showCamera,
    required this.onShowCamera,
    required this.pointOcclusion,
    required this.pointOcclusionAvailable,
    required this.onPointOcclusion,
    required this.recordSecondDepth,
    required this.recordSecondDepthAvailable,
    required this.onRecordSecondDepth,
    this.appliedConfig,
    this.integrationMode,
    this.rawStatus,
    this.counters,
    this.loopDrift,
    this.liveObjects,
    this.liveFitAt,
    this.liveStaleNote,
    this.liveUpdatedNote,
    this.aimFit,
    this.sectors,
    this.floorCoverage = 0,
    this.ceilingCoverage = 0,
    this.cameraYawDeg = 0,
    this.absoluteCoverage,
    this.trackingWords = 'tracking ok',
    this.voxelFill,
    this.voxelCapReached,
  });

  final CaptureMode mode;
  final bool record;

  /// The camera-view surface preview (the scanned snapshot drawn as
  /// room-anchored points across the whole camera view) and its Details-panel
  /// switch: toggling applies to the live native view immediately and
  /// persists the choice for future sessions.
  final bool liveSurfacePreview;
  final ValueChanged<bool> onLiveSurfacePreview;

  /// Whether the live camera image is drawn in the capture view at all, and
  /// its Details-panel switch: toggling applies to the live native view
  /// immediately and persists the choice for future sessions. Off (the
  /// default), the view shows one neutral dark grey instead.
  final bool showCamera;
  final ValueChanged<bool> onShowCamera;

  /// Whether the surface preview hides scanned points behind nearer real
  /// objects (faded where the phone's live depth shows a nearer surface),
  /// whether the switch is offered at all (Android only), and its toggle.
  /// The switch is disabled while the surface preview itself is off — there
  /// are no points to hide then.
  final bool pointOcclusion;
  final bool pointOcclusionAvailable;
  final ValueChanged<bool> onPointOcclusion;

  /// Whether captures record the SECOND depth map (CONTRACT v2 items D-1e /
  /// D-2: iOS `recordSmoothedDepth`, Android `recordFullDepth` — one switch,
  /// the platform picks the key), whether the switch is offered at all (the
  /// capture platforms), and its toggle. A start ARGUMENT: the flip
  /// persists and takes effect at the NEXT capture, not in the running
  /// session.
  final bool recordSecondDepth;
  final bool recordSecondDepthAvailable;
  final ValueChanged<bool> onRecordSecondDepth;

  /// The native values ACTUALLY applied at start (mode/voxel/depth/record).
  final String? appliedConfig;

  /// The TSDF integration strategy the native side actually started with
  /// (from the echoed `startInfo`). "VOXEL_CENTER" is the opt-in experimental
  /// flatter-walls integration and gets its own honest line; the default
  /// (RAY_BAND, or a build that sends nothing) stays quiet.
  final String? integrationMode;

  /// The raw native status string, verbatim.
  final String? rawStatus;

  /// Live acquisition counters (acquired · integrated · dropped · failed)
  /// plus the throughput line.
  final String? counters;

  /// Loop-closure seam offset (metres) once the walk returned to start.
  final double? loopDrift;

  /// Live fitting (Phase 2): the provisional objects summary ("N planes
  /// fitted live: G ground, W walls, U other"). Null when the flag is off
  /// or nothing has been fitted yet.
  final String? liveObjects;

  /// The moment of the last live fit ("at 0:42 elapsed"). Null before the
  /// first fit.
  final String? liveFitAt;

  /// Drift handling (Phase 3): the tracking-lost staleness note ("provisional
  /// — tracking lost, refitting") shown while ALL live objects are stale.
  final String? liveStaleNote;

  /// Drift handling (Phase 3): the per-object "updated" disclosure —
  /// "N of M updated since the last fit" — for objects whose inlier count
  /// moved beyond the relative threshold between fits.
  final String? liveUpdatedNote;

  /// The aim-to-fit preview's diagnostics ("N points, X ms" — the last
  /// attempt's selected point count and wall time). Null before the first
  /// aim-capable snapshot: a build without the pose keys shows no row.
  final String? aimFit;

  /// Live relative coverage (see [CoverageBars]): the world-frame sector
  /// scores as sent. Null or empty before the first coverage event — the
  /// row then shows a calm placeholder instead of zero bars.
  final List<double>? sectors;
  final double floorCoverage;
  final double ceilingCoverage;
  final double cameraYawDeg;

  /// Absolute coverage (I04): the measured cell shares, shown under the bars
  /// as `Covered N% · floor goal F% / ceiling goal C% · tracking words` plus
  /// the active scene-size / grid-memory warnings. Null before the first
  /// delivered geometry — nothing measured, nothing shown.
  final CoverageSummary? absoluteCoverage;

  /// The tracking state in words for that line (see [coverageTrackingWords]).
  final String trackingWords;

  /// The delivered fused-grid fill (0..1) and hard-cap state — the memory
  /// warning's only permitted inputs. Null when the build doesn't deliver
  /// them: no memory warning is shown then, never a guess.
  final double? voxelFill;
  final bool? voxelCapReached;

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 420),
      child: Container(
        padding: const EdgeInsets.all(Insets.s),
        decoration: BoxDecoration(
          color: _hudPanel,
          borderRadius: BorderRadius.circular(12),
        ),
        // The panel grew past one small viewport once the camera-image
        // switch joined the two existing ones (and text scale inflates it
        // further): scroll instead of overflowing — no row may be cut off
        // or drawn over the screen edge. Content shorter than the viewport
        // sizes exactly as before.
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _detailLine('Mode', captureModeLabel(mode)),
              if (record) _detailLine('Frames', 'recording for diagnostics'),
              if (integrationMode == 'VOXEL_CENTER')
                _detailLine(
                  'Integration',
                  'flatter walls (experimental)',
                  color: _hudBlue,
                ),
              if (appliedConfig != null)
                _detailLine('Config', appliedConfig!, color: _hudBlue),
              if (rawStatus != null)
                _detailLine('Native', rawStatus!, color: _hudAmber),
              if (counters != null) _detailLine('Counters', counters!),
              if (liveObjects != null)
                _detailLine(
                  'Provisional objects',
                  liveObjects!,
                  color: _hudBlue,
                ),
              if (liveFitAt != null) _detailLine('Live fit', liveFitAt!),
              if (liveStaleNote != null)
                _detailLine('Live objects', liveStaleNote!, color: _hudAmber),
              if (liveUpdatedNote != null)
                _detailLine('Live objects', liveUpdatedNote!, color: _hudBlue),
              if (aimFit != null) _detailLine('Aim fit', aimFit!),
              if (loopDrift != null)
                _detailLine(
                  'Loop closed',
                  'seam ≈ ${(loopDrift! * 100).toStringAsFixed(0)} cm',
                  color: _hudGreen,
                ),
              // Live relative coverage: the compass's numbers as labelled
              // bars. Placeholder until the first coverage event lands.
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: CoverageBars(
                  sectors: sectors,
                  floorCoverage: floorCoverage,
                  ceilingCoverage: ceilingCoverage,
                  cameraYawDeg: cameraYawDeg,
                ),
              ),
              // Absolute coverage (I04): the measured shares, floor/ceiling
              // goals, tracking words and warnings — under the bars, in the
              // same panel scale. Absent until geometry was delivered.
              if (absoluteCoverage != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: CoverageGuidanceLine(
                    summary: absoluteCoverage!,
                    trackingWords: trackingWords,
                    mode: mode,
                    voxelFill: voxelFill,
                    voxelCapReached: voxelCapReached,
                  ),
                ),
              // The camera-image switch, first of the three: the default-OFF
              // master for what the view shows at all. Toggling flips the
              // native background pass live and persists the choice.
              SizedBox(
                width: double.infinity,
                child: SwitchListTile(
                  value: showCamera,
                  onChanged: onShowCamera,
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: const Text(
                    'Show camera image',
                    style: TextStyle(color: Colors.white70, fontSize: 12),
                  ),
                  subtitle: const Text(
                    'Off by default — the view stays one calm dark grey while '
                    'scanning continues as usual.',
                    style: TextStyle(color: Colors.white38, fontSize: 11),
                  ),
                ),
              ),
              // The camera-view surface preview switch: toggles the native
              // whole-view point pass live and persists the choice beside the
              // geotag flag for future sessions.
              SizedBox(
                width: double.infinity,
                child: SwitchListTile(
                  value: liveSurfacePreview,
                  onChanged: onLiveSurfacePreview,
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: const Text(
                    'Show scanned surface in camera view',
                    style: TextStyle(color: Colors.white70, fontSize: 12),
                  ),
                  subtitle: const Text(
                    'Draws the scan so far over the camera image, fixed in '
                    'the room.',
                    style: TextStyle(color: Colors.white38, fontSize: 11),
                  ),
                ),
              ),
              // The occlusion switch, directly under the surface-preview one:
              // Android only, disabled while the preview itself is off.
              if (pointOcclusionAvailable)
                SizedBox(
                  width: double.infinity,
                  child: SwitchListTile(
                    value: pointOcclusion,
                    // The native side fades points only while the preview is
                    // drawn; the control follows that dependency.
                    onChanged: liveSurfacePreview ? onPointOcclusion : null,
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    title: const Text(
                      'Hide points behind nearer objects (experimental)',
                      style: TextStyle(color: Colors.white70, fontSize: 12),
                    ),
                    subtitle: const Text(
                      'Fades scanned points where the phone measures a '
                      'nearer surface in front of them. Off by default; '
                      'points stay visible wherever the depth is uncertain.',
                      style: TextStyle(color: Colors.white38, fontSize: 11),
                    ),
                  ),
                ),
              // The second-depth recording switch (CONTRACT v2 D-1e/D-2): a
              // start argument, so the flip persists and takes effect at the
              // NEXT capture — the subtitle states exactly that.
              if (recordSecondDepthAvailable)
                SizedBox(
                  width: double.infinity,
                  child: SwitchListTile(
                    value: recordSecondDepth,
                    onChanged: onRecordSecondDepth,
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    title: const Text(
                      'Record the second depth map',
                      style: TextStyle(color: Colors.white70, fontSize: 12),
                    ),
                    subtitle: const Text(
                      'iOS: the smoothed depth map. Android: the full depth '
                      'image. For one measurement take; larger recordings. '
                      'Off by default; takes effect on the next capture.',
                      style: TextStyle(color: Colors.white38, fontSize: 11),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
  }

  static Widget _detailLine(String label, String value, {Color? color}) {
    final valueStyle = TextStyle(
      color: color ?? Colors.white38,
      fontSize: 11,
      height: 1.35,
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Text.rich(
        TextSpan(
          children: [
            TextSpan(
              text: '$label  ',
              style: valueStyle.copyWith(
                color: Colors.white60,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.3,
              ),
            ),
            TextSpan(text: value, style: valueStyle),
          ],
        ),
      ),
    );
  }
}

/// Error recovery: what failed, then Retry (a fresh start generation) or
/// Close. Fixed-dark so it stays readable over the camera in any theme.
class _ErrorPanel extends StatelessWidget {
  const _ErrorPanel({
    required this.onRetry,
    required this.onClose,
    this.detail,
  });

  final String? detail;
  final VoidCallback onRetry;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(Insets.m),
      decoration: BoxDecoration(
        color: _hudPanel,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.error_outline, color: _hudRed),
              SizedBox(width: Insets.s),
              Text(
                'Capture failed',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
          const SizedBox(height: Insets.s),
          Text(
            detail ?? 'The capture session ended unexpectedly.',
            textAlign: TextAlign.center,
            style: const TextStyle(
              color: Colors.white70,
              fontSize: 13,
              height: 1.35,
            ),
          ),
          const SizedBox(height: Insets.m),
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  onPressed: onRetry,
                  icon: const Icon(Icons.refresh),
                  label: const Text('Retry'),
                  style: FilledButton.styleFrom(
                    backgroundColor: _hudGreen,
                    foregroundColor: Colors.black,
                  ),
                ),
              ),
              const SizedBox(width: Insets.s),
              Expanded(
                child: OutlinedButton(
                  onPressed: onClose,
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.white,
                    side: const BorderSide(color: Colors.white38),
                  ),
                  child: const Text('Close'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// The UNSAVED recovery panel: the processed scan could not be persisted, so
/// the HUD stays on it instead of navigating away — one failed save must
/// never lose a finished capture. Retry re-attempts the save, Export shares
/// the in-memory mesh, Discard throws it away (with confirmation).
class _UnsavedPanel extends StatelessWidget {
  const _UnsavedPanel({
    required this.onRetry,
    required this.onExport,
    required this.onDiscard,
    this.busy = false,
  });

  final VoidCallback onRetry;
  final VoidCallback onExport;
  final VoidCallback onDiscard;

  /// True while the save attempt is in flight: progress instead of buttons,
  /// so a slow save can't be double-fired.
  final bool busy;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(Insets.m),
      decoration: BoxDecoration(
        color: _hudPanel,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.save_as_outlined, color: _hudAmber),
              SizedBox(width: Insets.s),
              Text(
                'Scan could not be saved',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
          const SizedBox(height: Insets.s),
          const Text(
            'The processed scan is only in memory. Retry the save, export it '
            'to keep a copy, or discard it.',
            textAlign: TextAlign.center,
            style: TextStyle(
              color: Colors.white70,
              fontSize: 13,
              height: 1.35,
            ),
          ),
          const SizedBox(height: Insets.m),
          if (busy)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: Insets.s),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  SizedBox(width: Insets.s),
                  Text(
                    'Saving…',
                    style: TextStyle(color: Colors.white70, fontSize: 13),
                  ),
                ],
              ),
            )
          else
            Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    onPressed: onRetry,
                    icon: const Icon(Icons.refresh),
                    label: const Text('Retry'),
                    style: FilledButton.styleFrom(
                      backgroundColor: _hudGreen,
                      foregroundColor: Colors.black,
                    ),
                  ),
                ),
                const SizedBox(width: Insets.s),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: onExport,
                    icon: const Icon(Icons.ios_share),
                    label: const Text('Export'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.white,
                      side: const BorderSide(color: Colors.white38),
                    ),
                  ),
                ),
                const SizedBox(width: Insets.s),
                Expanded(
                  child: OutlinedButton(
                    onPressed: onDiscard,
                    style: OutlinedButton.styleFrom(
                      foregroundColor: _hudRed,
                      side: const BorderSide(color: Colors.white38),
                    ),
                    child: const Text('Discard'),
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }
}

/// A fixed dark translucent gradient over the camera. Deliberately NOT
/// theme-derived: the camera feed can be any brightness, and the HUD text
/// must stay readable whether the app is light- or dark-themed.
class _Scrim extends StatelessWidget {
  const _Scrim({required this.fromTop, required this.height});

  /// True: dark at the top edge fading down. False: dark at the bottom edge
  /// fading up.
  final bool fromTop;
  final double height;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: SizedBox(
        width: double.infinity,
        height: height,
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: fromTop ? Alignment.topCenter : Alignment.bottomCenter,
              end: fromTop ? Alignment.bottomCenter : Alignment.topCenter,
              colors: [
                Colors.black.withValues(alpha: fromTop ? 0.60 : 0.00),
                Colors.black.withValues(alpha: fromTop ? 0.00 : 0.72),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ModeChooser extends StatelessWidget {
  const _ModeChooser({
    required this.mode,
    required this.record,
    required this.onMode,
    required this.onRecord,
    required this.onStart,
  });

  final CaptureMode mode;
  final bool record;
  final void Function(CaptureMode) onMode;
  final void Function(bool) onRecord;
  final VoidCallback onStart;

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      // Tall content (big text, small screens) scrolls instead of clipping:
      // three options plus the record switch can outgrow the screen at 1.6×
      // text scale, and a clipping Column would throw a RenderFlex overflow.
      // The same discipline the capture setup sheet uses.
      constraints: BoxConstraints(
        maxHeight: MediaQuery.of(context).size.height * 0.7,
      ),
      child: SingleChildScrollView(
        child: Card(
          color: _hudPanel,
          child: Padding(
            padding: const EdgeInsets.all(Insets.l),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text(
                  'What are you scanning?',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: Insets.m),
                // Wrap of choice chips, not a three-segment SegmentedButton:
                // three segments cannot share one row on a narrow screen at
                // large text scales, and SegmentedButton clips instead of
                // wrapping. Chips flow onto a second line; one stays selected.
                Wrap(
                  spacing: Insets.s,
                  runSpacing: Insets.xs,
                  alignment: WrapAlignment.center,
                  children: [
                    for (final m in CaptureMode.values)
                      ChoiceChip(
                        label: Text(captureModeLabel(m)),
                        selected: mode == m,
                        onSelected: (_) => onMode(m),
                        avatar: Icon(
                          switch (m) {
                            CaptureMode.room => Icons.meeting_room_outlined,
                            CaptureMode.object => Icons.category_outlined,
                            CaptureMode.outdoor => Icons.foundation_outlined,
                          },
                          size: 18,
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: Insets.xs),
                Text(
                  switch (mode) {
                    CaptureMode.room =>
                      'Walls, floors, corners · 30 mm voxels · up to 12 m. '
                          'Walk the space slowly.',
                    CaptureMode.object =>
                      'Small objects · 5 mm voxels · up to 2.5 m. '
                          'Circle the object at ~0.5 m.',
                    CaptureMode.outdoor =>
                      'Roads, buildings, bridges, pits, sheet-pile walls · '
                          '50 mm voxels · up to 12 m. Depth from motion is '
                          'range-limited, so distant surfaces are approximate.',
                  },
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white60, fontSize: 12),
                ),
                const SizedBox(height: Insets.s),
                SwitchListTile(
                  value: record,
                  onChanged: onRecord,
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: const Text(
                    'Record frames for diagnostics',
                    style: TextStyle(color: Colors.white70, fontSize: 13),
                  ),
                  subtitle: const Text(
                    'Opt-in. Saves the exact frames the fusion integrates, so a '
                    'bad scan can be replayed and analyzed offline.',
                    style: TextStyle(color: Colors.white38, fontSize: 11),
                  ),
                ),
                const SizedBox(height: Insets.m),
                FilledButton.icon(
                  onPressed: onStart,
                  icon: const Icon(Icons.view_in_ar_outlined),
                  label: const Text('Start scanning'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _FinishingIndicator extends StatelessWidget {
  const _FinishingIndicator({this.stage});

  /// The current processing stage, once native has handed back the raw scan.
  /// Null while the native fuse is still running (before processing starts).
  final ProcessStage? stage;

  @override
  Widget build(BuildContext context) {
    final label = stage?.label ?? 'Reconstructing mesh…';
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const CircularProgressIndicator(),
        const SizedBox(height: Insets.s),
        Text(label, style: const TextStyle(color: Colors.white70)),
      ],
    );
  }
}

/// The native capture surface. On Android this hosts the ARCore GL view
/// (`structura/ar_view` platform view — camera background + depth PiP + the
/// fusion feed). GLSurfaceView is a SurfaceView, so it MUST use hybrid
/// composition (`initExpensiveAndroidView`): the default virtual-display
/// embedding can't host SurfaceView rendering. On iOS the SAME view type is
/// embedded declaratively as a [UiKitView] — the widget owns the native
/// view's creation and lifetime, so no controller lifecycle is needed here.
/// Elsewhere, the honest placeholder: capture needs a real device with a
/// depth API regardless.
class _ArSurface extends StatefulWidget {
  const _ArSurface();

  @override
  State<_ArSurface> createState() => _ArSurfaceState();
}

class _ArSurfaceState extends State<_ArSurface> {
  static int _nextId = 1000;
  AndroidViewController? _controller;
  bool _created = false;
  bool _createScheduled = false;

  /// True only where the native surface is the Android ARCore view — the one
  /// platform whose embedding needs the imperative controller lifecycle
  /// below. iOS embeds its view declaratively; everything else places the
  /// placeholder.
  bool get _usesAndroidView =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_usesAndroidView) return;
    // Create here, not in initState: the controller factory reads
    // Directionality.of(context), which asserts before the first build.
    if (!_createScheduled) {
      _createScheduled = true;
      _create();
    }
  }

  Future<void> _create() async {
    final controller = PlatformViewsService.initExpensiveAndroidView(
      id: _nextId++,
      viewType: 'structura/ar_view',
      layoutDirection: Directionality.of(context),
      creationParams: null,
      creationParamsCodec: const StandardMessageCodec(),
    );
    controller.addOnPlatformViewCreatedListener((_) {
      if (mounted) setState(() => _created = true);
    });
    setState(() => _controller = controller);
    await controller.create();
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_usesAndroidView) {
      // iOS: embed the native capture view directly — the same
      // `structura/ar_view` type Android hosts, created and torn down by the
      // widget itself (no controller lifecycle on this side). No gesture
      // recognizers: the HUD owns every touch, exactly like the Android
      // surface below.
      if (defaultTargetPlatform == TargetPlatform.iOS) {
        return const UiKitView(
          viewType: 'structura/ar_view',
          gestureRecognizers: {},
          hitTestBehavior: PlatformViewHitTestBehavior.opaque,
        );
      }
      return const _ArSurfacePlaceholder();
    }
    final controller = _controller;
    if (controller == null || !_created) {
      return Container(
        color: const Color(0xFF0A0C10),
        child: const Center(
          child: SizedBox(
            width: 26,
            height: 26,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        ),
      );
    }
    return AndroidViewSurface(
      controller: controller,
      gestureRecognizers: const {},
      hitTestBehavior: PlatformViewHitTestBehavior.opaque,
    );
  }
}

class _ArSurfacePlaceholder extends StatelessWidget {
  const _ArSurfacePlaceholder();
  @override
  Widget build(BuildContext context) {
    return Container(
      color: const Color(0xFF0A0C10),
      child: const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.camera_rear, color: Colors.white24, size: 48),
            SizedBox(height: 12),
            Text(
              'AR depth view\n(native plugin surface)',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.white24, height: 1.4),
            ),
          ],
        ),
      ),
    );
  }
}
