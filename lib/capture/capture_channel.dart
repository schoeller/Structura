import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
// Prefixed: this file also declares the channel-level `openAppSettings`.
import 'package:permission_handler/permission_handler.dart' as ph;
import 'package:vector_math/vector_math_64.dart';

import '../model/scan.dart';
import '../vectorize/live_fit.dart' show LivePlaneSeed;
import '../vectorize/live_overlay.dart';
import 'self_test.dart';
import 'synthetic_scan.dart';

/// The Dart side of the native capture bridge.
///
/// Depth capture is platform-specific (ARKit on iOS, ARCore Depth on Android), so
/// only the *capture* is native — a thin plugin on each platform. Everything after
/// (viewer, editing, optimization, export) is shared Dart. This class is the whole
/// contract between the two.
///
/// Mesh/point data comes back as ONE binary blob per event (not per-vertex calls):
/// see [MeshCodec] for the layout. That keeps the channel cheap even at hundreds
/// of thousands of vertices.
class CaptureChannel {
  CaptureChannel._();
  static final CaptureChannel instance = CaptureChannel._();

  static const MethodChannel _method = MethodChannel('structura/capture');
  static const EventChannel _events = EventChannel('structura/capture/events');

  Stream<CaptureEvent>? _stream;

  /// Device-free test mode. When true, capture returns a SYNTHETIC raw scan
  /// (`SyntheticScan`) instead of talking to the native plugin — so the whole
  /// capture→process→view→export pipeline runs on a simulator / plain machine /
  /// in `flutter test`, with no LiDAR device. Off by default (real capture).
  /// The capture UI can flip this on when `querySupport()` reports no sensor, so
  /// the app is demonstrable everywhere and honestly labelled "Simulated".
  bool simulate = false;

  /// Whether this device can do depth capture at all, and at what quality.
  /// Called before showing the capture UI so we can guide the user honestly.
  Future<CaptureSupport> querySupport() async {
    try {
      final Map<Object?, Object?> r =
          await _method.invokeMethod('querySupport') as Map<Object?, Object?>;
      return CaptureSupport(
        supported: r['supported'] as bool? ?? false,
        quality: _qualityFromString(r['quality'] as String?),
        reason: r['reason'] as String?,
        canInstall: r['canInstall'] as bool? ?? false,
      );
    } on PlatformException catch (e) {
      return CaptureSupport(
        supported: false,
        quality: CaptureQuality.unknown,
        reason: e.message,
        canInstall: false,
      );
    } on MissingPluginException {
      return const CaptureSupport(
        supported: false,
        quality: CaptureQuality.unknown,
        reason: 'Capture plugin not available on this platform build.',
      );
    }
  }

  /// Launch the Play Store page for Google Play Services for AR (Android).
  /// Returns true when ARCore is already usable; false when an install/update
  /// was requested (or the platform can't do it) — re-query [querySupport]
  /// when the user comes back.
  Future<bool> requestArCoreInstall() async {
    try {
      return await _method.invokeMethod('requestInstall') == 'INSTALLED';
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  // ── camera / location access ───────────────────────────────────────────────
  //
  // iOS asks through the app's OWN native code: `requestAccess` with
  // {"kind": "camera" | "location"} on this channel, answered with
  // {"status": "granted" | "denied"}. Every other platform asks through
  // permission_handler. Either way a native problem (a missing or failing
  // method, an answer that isn't the agreed map) falls back to the
  // permission_handler request, so a scan is never blocked by a problem on
  // the bridge. Never called from a build path in a way that could throw:
  // both requests answer false rather than raising.

  /// Ask for camera access, showing the system prompt when needed.
  Future<bool> requestCameraAccess() =>
      _requestAccess('camera', () => ph.Permission.camera.request());

  /// Ask for location access ("when in use"), for the geotag.
  Future<bool> requestLocationAccess() => _requestAccess(
        'location',
        () => ph.Permission.locationWhenInUse.request(),
      );

  /// The one access request, per [kind] ('camera' | 'location' — the
  /// native values). Never throws: false means "not granted".
  Future<bool> _requestAccess(
    String kind,
    Future<ph.PermissionStatus> Function() permissionHandlerRequest,
  ) async {
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS) {
      try {
        final r = await _method.invokeMethod<Object?>('requestAccess', {
          'kind': kind,
        });
        final status = r is Map ? r['status'] : null;
        if (status == 'granted') return true;
        if (status == 'denied') return false;
        // Any other answer (null, a missing/unknown status, wrong types) is
        // not the contract: go on to the permission_handler request.
      } on MissingPluginException {
        // An iOS build without the native method — fall through.
      } on PlatformException {
        // The native request itself failed — fall through.
      }
    }
    try {
      return (await permissionHandlerRequest()).isGranted;
    } catch (_) {
      // No permission plugin answering on this platform build.
      return false;
    }
  }

  /// Open the system settings page for this app, where a refused camera or
  /// location access can be allowed. Never throws: on a platform with no way
  /// to open settings it simply does nothing.
  Future<void> openAppSettings() async {
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS) {
      try {
        final opened = await _method.invokeMethod<Object?>('openAppSettings');
        if (opened == true) return;
      } on MissingPluginException {
        // An iOS build without the native method — fall through.
      } on PlatformException {
        // Fall through to the plugin.
      }
    }
    try {
      await ph.openAppSettings();
    } catch (_) {
      // No settings page to open on this platform build.
    }
  }

  /// Run the staged on-device fusion self-test (`ScanFusionSelfTest`): the
  /// real TSDF + Surface-Nets + codec pipeline against a synthetic analytic
  /// cube, with per-stage error against ground truth. This is what turns
  /// "unusable, unknown why" into a named failing stage. Android capture
  /// build only — any other platform (or a crashed engine) yields a
  /// [SelfTestOutcome] with [SelfTestOutcome.error] set. Runs for a few
  /// seconds; don't call it from a build path.
  Future<SelfTestOutcome> runSelfTest() async {
    try {
      final Map<Object?, Object?> r =
          await _method.invokeMethod('runSelfTest') as Map<Object?, Object?>;
      final deviceRaw = r['device'] as String?;
      final device = deviceRaw == null
          ? null
          : DeviceDiagnostics.fromJson(
              (jsonDecode(deviceRaw) as Map).cast<String, dynamic>(),
            );
      final reportRaw = r['report'] as String?;
      final error = r['error'] as String?;
      if (error != null || reportRaw == null) {
        return SelfTestOutcome(
          error: error ?? 'Self-test returned no report.',
          device: device,
        );
      }
      return SelfTestOutcome(
        report: SelfTestReport.fromJson(reportRaw),
        device: device,
        durationMs: (r['durationMs'] as num?)?.toInt() ?? 0,
      );
    } on PlatformException catch (e) {
      return SelfTestOutcome(error: e.message ?? 'Self-test failed.');
    } on MissingPluginException {
      return const SelfTestOutcome(
        error: 'Self-test needs the Android capture build.',
      );
    }
  }

  /// Start a live capture session. [mode] is an EXPLICIT Room/Object choice
  /// made before capture starts (the native side logs the values it actually
  /// applies and echoes them as a `startInfo` event). [record] opts into the
  /// STR1 frame recording under [recordDir] for deterministic replay.
  /// [flatWalls] opts a Room scan into the experimental flatter-walls
  /// integration (native VOXEL_CENTER); sent ONLY when non-null so existing
  /// callers keep an unchanged wire format, and the native side honours it
  /// for Room alone. [distanceWeight] overrides the far-depth distance
  /// weight's on/off for this scan (the native default is ON; `false`
  /// integrates every pixel at full weight) — same rule, sent ONLY when
  /// non-null. [liveVectorize] opts a Room scan into the experimental
  /// live object fitting (Phase 2: native streams decimated point snapshots
  /// ~1 Hz; Dart refits planes live) — same rule, sent ONLY when non-null;
  /// the native side then adds the `live*` keys to progress events.
  /// [recordSmoothedDepth] (iOS) / [recordFullDepth] (Android) turn on the
  /// second-depth recording of CONTRACT v2 (STR1 v6's second-depth section)
  /// — one Details-panel switch picks the platform's key; each travels ONLY
  /// when requested (default off = the native default), so flag-off
  /// captures keep the exact wire of today.
  Future<void> start({
    required CaptureMode mode,
    double? voxelSizeMeters,
    double? minDepthMeters,
    double? maxDepthMeters,
    bool record = false,
    String? recordDir,
    bool? flatWalls,
    bool? distanceWeight,
    bool? liveVectorize,
    bool? recordSmoothedDepth,
    bool? recordFullDepth,
  }) {
    if (simulate) return Future<void>.value();
    return _method.invokeMethod('start', {
      'mode': mode.name,
      if (voxelSizeMeters != null) 'voxelSize': voxelSizeMeters,
      if (minDepthMeters != null) 'minDepth': minDepthMeters,
      if (maxDepthMeters != null) 'maxDepth': maxDepthMeters,
      'record': record,
      if (recordDir != null) 'recordDir': recordDir,
      if (flatWalls != null) 'flatWalls': flatWalls,
      if (distanceWeight != null) 'distanceWeight': distanceWeight,
      if (liveVectorize != null) 'liveVectorize': liveVectorize,
      // The second-depth recording of CONTRACT v2 (item D-1e): iOS records
      // its SMOOTHED depth (`recordSmoothedDepth`, STR1 v6 second-depth
      // section), Android the FULL depth image (`recordFullDepth`). Each key
      // travels ONLY when requested (default off = the native default), so
      // flag-off captures keep the exact wire of today.
      if (recordSmoothedDepth != null) 'recordSmoothedDepth': recordSmoothedDepth,
      if (recordFullDepth != null) 'recordFullDepth': recordFullDepth,
    });
  }

  /// Pause without discarding accumulated geometry.
  Future<void> pause() =>
      simulate ? Future<void>.value() : _method.invokeMethod('pause');

  /// Probe for a live checkpoint session AND — only when [unpause] is true —
  /// resume a session the USER paused. Returns true when a live checkpoint
  /// session exists (a [checkpoint] was taken and neither finish nor cancel
  /// has closed it) and the ARCore session is currently running; false when
  /// there is none to continue — idle, finished, cancelled, or paused.
  ///
  /// The two jobs are kept apart by the `unpause` argument (always sent; the
  /// native side reads `argument<Boolean>("unpause") == true`):
  ///   - `unpause: false` (the default) is a PURE PROBE. It answers whether
  ///     the session can be continued and changes nothing — in particular it
  ///     never re-runs a session the user paused. This is what the
  ///     "Continue scanning" gate is decided on.
  ///   - `unpause: true` is the explicit user Resume: on a paused session it
  ///     raises the ordinary unpause request, so the pre-checkpoint
  ///     pause/resume flow keeps working.
  Future<bool> resume({bool unpause = false}) async {
    if (simulate) return false;
    try {
      return await _method.invokeMethod<bool>('resume', {'unpause': unpause}) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// Stop + finalize. Native fuses everything, closes the recording and the
  /// ARCore session, and returns the completed scan plus the RAW wire blobs
  /// (the exact STM1/STC1 bytes the native packers produced) so the caller
  /// can retain raw artifacts for comparison before processing rewrites the
  /// geometry.
  ///
  /// Throws a typed [CaptureFailure] for named native outcomes (empty capture,
  /// extraction/packing failure, finish-in-progress, watchdog timeout,
  /// cancellation) so the UI can say exactly what happened.
  Future<CaptureFinish> finish({
    Duration timeout = const Duration(seconds: 70),
  }) =>
      _finalize('finish', timeout);

  /// Checkpoint: deliver the current scan exactly like [finish] — same result
  /// map (mesh, point cloud, planes, loop, diagnostics) and the same typed
  /// failure codes — BUT the native capture session stays alive: the ARCore
  /// session is not closed, the recording stays open and the fused grid keeps
  /// accepting frames. A later [finish] finalizes the whole (continued) scan;
  /// [cancel] discards it. An iOS checkpoint with an open recorder instead
  /// takes the existing not-implemented fallback to [finish], closing it BEFORE
  /// the first scan save. Only one checkpoint may be live: a checkpoint (or
  /// finish) racing an unsettled extraction throws
  /// [CaptureFailureCode.finishInProgress].
  Future<CaptureFinish> checkpoint({
    Duration timeout = const Duration(seconds: 70),
  }) =>
      _finalize('checkpoint', timeout);

  /// Shared body of [finish] and [checkpoint].
  Future<CaptureFinish> _finalize(String method, Duration timeout) async {
    if (simulate) {
      // A realistic noisy raw scan, so the rest of the pipeline runs for real.
      final scan = SyntheticScan.room();
      return CaptureFinish(scan: scan);
    }
    final Map<Object?, Object?> r;
    try {
      r = (await (_method.invokeMethod<Object?>(method)).timeout(
        timeout,
        onTimeout: () => throw TimeoutException(
          'Native fusion did not answer within ${timeout.inSeconds}s.',
        ),
      ))! as Map<Object?, Object?>;
    } on MissingPluginException {
      // No checkpoint support — or an iOS checkpoint whose open recorder must
      // be closed before its first save: ending the session is the honest
      // fallback. The scan is kept and Continue is not offered because
      // resume() reports no live session there.
      if (method == 'checkpoint') return _finalize('finish', timeout);
      rethrow;
    } on PlatformException catch (e) {
      throw CaptureFailure.fromPlatform(e);
    }
    final meshBlob = r['mesh'] as Uint8List?;
    final cloudBlob = r['pointCloud'] as Uint8List?;
    final planesRaw = r['planes'] as String?;
    final planes = planesRaw == null
        ? const <ScanPlaneInfo>[]
        : (jsonDecode(planesRaw) as List)
            .map(
              (e) => ScanPlaneInfo.fromJson((e as Map).cast<String, dynamic>()),
            )
            .toList();
    final loopRaw = r['loop'] as String?;
    final loop = loopRaw == null
        ? null
        : ScanLoopInfo.fromJson(jsonDecode(loopRaw) as Map<String, dynamic>);
    final quality = _qualityFromString(r['quality'] as String?);
    final cloud = cloudBlob != null ? MeshCodec.decodeCloud(cloudBlob) : null;
    final (origin, diagnosticsJson, _) = _resolveCloudOrigin(
      r: r,
      inferred: quality == CaptureQuality.lidar
          ? PointCloudOrigin.lastFrameDepth
          : PointCloudOrigin.fusedDepth,
      cloud: cloud,
      diagnosticsJson: r['diagnostics'] as String?,
    );
    final scan = Scan(
      id: r['id'] as String? ??
          DateTime.now().microsecondsSinceEpoch.toString(),
      createdAt: DateTime.now(),
      quality: quality,
      mesh: meshBlob != null ? MeshCodec.decodeMesh(meshBlob) : _emptyMesh(),
      pointCloud: cloud,
      // Where the NATIVE cloud comes from: the plugin's `pointCloudOrigin`
      // key when it says `fused-voxels` for a non-empty cloud (the fused
      // voxel points ARE the scan's geometry and keep their arrays), else
      // the inference of today (iOS packs the LAST camera frame's
      // sceneDepth, quality 'lidar' there; Android the fused TSDF surface).
      pointCloudOrigin: origin,
      gravityAligned: r['gravityAligned'] as bool? ?? false,
      planes: planes,
      loop: loop,
      diagnosticsJson: diagnosticsJson,
      recordingPath: r['recordingPath'] as String?,
    );
    return CaptureFinish(
      scan: scan,
      rawMeshBlob: meshBlob,
      rawCloudBlob: cloudBlob,
      sessionClosed: method == 'finish',
    );
  }

  /// Deterministically replay a recorded STR1 session through the SHARED
  /// production fusion ([FusionReplay] native-side), with optional ablation
  /// overrides applied to the grid and every packet. The outcome carries the
  /// full report (counts, applied recipe, provenance settings, mesh/cloud
  /// SHA-256 digests) and the decoded geometry when the replay surfaced one.
  ///
  /// Throws a typed [CaptureFailure] for native failures (missing/corrupt
  /// recording, unknown overrides). [timeout] bounds the whole replay —
  /// diagnostics must never wedge on a huge recording.
  Future<ReplayOutcome> replayRecording(
    String path, {
    Map<String, Object?> overrides = const {},
    Duration timeout = const Duration(seconds: 120),
  }) async {
    Map<Object?, Object?> r;
    try {
      r = (await (_method.invokeMethod<Object?>('replayRecording', {
        'path': path,
        ...overrides,
      })).timeout(
        timeout,
        onTimeout: () => throw TimeoutException(
          'Replay did not answer within ${timeout.inSeconds}s.',
        ),
      ))! as Map<Object?, Object?>;
    } on PlatformException catch (e) {
      return ReplayOutcome(error: CaptureFailure.fromPlatform(e).explanation);
    } on MissingPluginException {
      return const ReplayOutcome(
        error: 'Replay needs the Android capture build.',
      );
    } on TimeoutException catch (e) {
      return ReplayOutcome(error: e.message ?? 'replay timed out');
    }
    final meshBlob = r['mesh'] as Uint8List?;
    final reportRaw = r['replay'] as String?;
    final report = reportRaw == null
        ? null
        : jsonDecode(reportRaw) as Map<String, dynamic>;
    final cloud = (r['pointCloud'] as Uint8List?) != null
        ? MeshCodec.decodeCloud(r['pointCloud'] as Uint8List)
        : null;
    final (origin, diagnosticsJson, annotations) = _resolveCloudOrigin(
      r: r,
      // Replay runs the shared production fusion (Android only) — without a
      // `pointCloudOrigin` key the cloud is the fused TSDF surface, exactly
      // what this path has always stated.
      inferred: PointCloudOrigin.fusedDepth,
      cloud: cloud,
      diagnosticsJson: reportRaw,
    );
    // The notes the scan's diagnostics carry land in the report too (review
    // finding N4): the replay report and the scan must never disagree about
    // why the origin statement differs from the plugin's claim.
    if (report != null && annotations != null) {
      report.addAll(annotations);
    }
    return ReplayOutcome(
      report: report,
      scan: Scan(
        id: r['id'] as String? ?? 'replay',
        createdAt: DateTime.now(),
        quality: _qualityFromString(r['quality'] as String?),
        mesh: meshBlob != null ? MeshCodec.decodeMesh(meshBlob) : _emptyMesh(),
        pointCloud: cloud,
        pointCloudOrigin: origin,
        gravityAligned: true,
        diagnosticsJson: diagnosticsJson,
      ),
    );
  }

  /// Discard the session entirely.
  Future<void> cancel() =>
      simulate ? Future<void>.value() : _method.invokeMethod('cancel');

  /// Whether a [setLiveOverlay] failure was already logged — the log-once
  /// guard below keeps a broken native overlay from spamming the console at
  /// ~1 Hz (one line per fit would be noise, not diagnostics).
  bool _liveOverlayFaultLogged = false;

  /// Toggle the whole-camera-view surface preview: the scanned snapshot drawn
  /// as room-anchored points over the camera image (native
  /// `drawWorldPoints`). Sent after every successful [start] (the native side
  /// re-arms its default ON at start) and whenever the user flips the
  /// Details-panel switch mid-session.
  ///
  /// Never throws into the UI: [MissingPluginException] (iOS, or an older
  /// Android build without the method) and [PlatformException] are both
  /// swallowed — a cosmetic preview toggle must never disturb a live capture
  /// — and it is a no-op in simulate mode (there is no native view).
  Future<void> setLiveSurfacePreview(bool enabled) async {
    if (simulate) return;
    try {
      await _method.invokeMethod('setLiveSurfacePreview', {'enabled': enabled});
    } on MissingPluginException {
      // iOS / old builds: no preview method — silence is the contract.
    } on PlatformException {
      // The preview is cosmetic: a failure never disturbs the capture.
    }
  }

  /// Toggle the live camera image in the capture view (native
  /// `drawCameraBackground`, Android; hidden by default). Sent after every
  /// successful [start] (the native side re-arms its default HIDDEN at
  /// start) and whenever the user flips the Details-panel switch
  /// mid-session.
  ///
  /// Never throws into the UI: [MissingPluginException] (iOS, or an older
  /// Android build without the method) and [PlatformException] are both
  /// swallowed — a cosmetic image toggle must never disturb a live capture
  /// — and it is a no-op in simulate mode (there is no native view).
  Future<void> setShowCamera(bool enabled) async {
    if (simulate) return;
    try {
      await _method.invokeMethod('setShowCamera', {'enabled': enabled});
    } on MissingPluginException {
      // iOS / old builds: no camera-image method — silence is the contract.
    } on PlatformException {
      // The image is cosmetic: a failure never disturbs the capture.
    }
  }

  /// Toggle the occlusion of the camera-view surface preview: scanned points
  /// are faded out wherever the phone's live depth shows a nearer real
  /// surface (native `drawWorldPoints`, Android only, default OFF). Sent
  /// after every successful [start] (the native side re-arms its default OFF
  /// at start) and whenever the user flips the Details-panel switch.
  ///
  /// Never throws into the UI: [MissingPluginException] (iOS, which has no
  /// implementation, or an older Android build without the method) and
  /// [PlatformException] are both swallowed — an experimental cosmetic toggle
  /// must never disturb a live capture — and it is a no-op in simulate mode
  /// (there is no native view).
  Future<void> setPointOcclusion(bool enabled) async {
    if (simulate) return;
    try {
      await _method.invokeMethod('setPointOcclusion', {'enabled': enabled});
    } on MissingPluginException {
      // iOS / old builds: no occlusion method — silence is the contract.
    } on PlatformException {
      // The occlusion is experimental and cosmetic: a failure is swallowed.
    }
  }

  /// Push one live-overlay frame (Phase 3) to the native capture view: the
  /// provisional objects' outlines, class codes and opacities in the scan
  /// world frame — see lib/vectorize/live_overlay.dart for the exact wire
  /// contract. Empty points CLEARS the native overlay.
  ///
  /// Never throws into the UI: [MissingPluginException] (iOS, or an older
  /// Android build without the overlay method) is silent — the HUD works
  /// without the overlay — and a [PlatformException] (e.g.
  /// `invalid-overlay`) is logged exactly ONCE per process, then swallowed.
  /// A no-op in simulate mode (there is no native view to draw on).
  Future<void> setLiveOverlay(LiveOverlayPayload payload) async {
    if (simulate) return;
    try {
      await _method.invokeMethod('setLiveOverlay', payload.toChannelArgs());
    } on MissingPluginException {
      // iOS / old builds: no overlay method — silence is the contract.
    } on PlatformException catch (e) {
      if (!_liveOverlayFaultLogged) {
        _liveOverlayFaultLogged = true;
        debugPrint('setLiveOverlay failed (logged once): $e');
      }
    }
  }

  /// Live events during capture (coverage %, incremental mesh, frame count). In
  /// [simulate] mode, a synthetic coverage ramp drives the progress ring so the
  /// capture screen behaves exactly as it would with a real sensor.
  Stream<CaptureEvent> events() {
    if (simulate) return _simulatedEvents();
    return _stream ??= _events
        .receiveBroadcastStream()
        .map((dynamic e) => CaptureEvent.fromMap(e as Map<Object?, Object?>))
        .handleError((Object err) {
      if (kDebugMode) debugPrint('capture event error: $err');
    });
  }

  /// A coverage ramp 0→1 over ~3.5s, ~6 updates/sec, mimicking a live scan.
  Stream<CaptureEvent> _simulatedEvents() async* {
    const steps = 20;
    for (var i = 1; i <= steps; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 175));
      final t = i / steps;
      yield CaptureEvent(
        coverage: t,
        frameCount: i * 10,
        vertexCount: (t * 12000).round(),
      );
    }
  }

  static CaptureQuality _qualityFromString(String? s) => switch (s) {
        'lidar' => CaptureQuality.lidar,
        'depthFromMotion' => CaptureQuality.depthFromMotion,
        _ => CaptureQuality.unknown,
      };

  static MeshData _emptyMesh() =>
      MeshData(positions: Float32List(0), indices: Uint32List(0));
}

/// Explicit capture scope, chosen BEFORE capture starts. The native side logs
/// the values it actually applies — the HUD shows those, never the request.
///
/// [outdoor] is for large outdoor structures (roads, buildings, bridges,
/// pits, sheet-pile walls): coarse 50 mm voxels and a 0.5 m near cut-off,
/// but the SAME maximum depth room uses — ARCore depth-from-motion has a
/// limited range and no absolute scale, so outdoor scans stay approximate
/// and never claim a longer reach than the sensor delivers.
enum CaptureMode { room, object, outdoor }

// ── what the user reads when access is refused ──────────────────────────────
//
// ONE place for the Settings path, so the camera message and the two geotag
// messages can never name it differently. The path is chosen per platform:
// iOS lists each permission under Privacy, Android puts them all on the
// app's own Permissions page.

/// Label of the action that opens the system settings for this app.
const String openSettingsActionLabel = 'Open Settings';

/// iOS: Settings → Privacy → Camera → Structura.
const String _iosCameraSettingsPath = 'Settings → Privacy → Camera → Structura';

/// iOS: Settings → Privacy → Location Services → Structura.
const String _iosLocationSettingsPath =
    'Settings → Privacy → Location Services → Structura';

/// Android: one page lists every permission the app asks for.
const String _androidPermissionsSettingsPath =
    'Settings → Apps → Structura → Permissions';

/// Any other platform (web, desktop) has no menu path universal enough to
/// quote; name the page without pretending to know its location.
const String _otherSettingsPath = 'the settings for Structura';

String _settingsPath(String iosPath) {
  if (kIsWeb) return _otherSettingsPath;
  return switch (defaultTargetPlatform) {
    TargetPlatform.iOS => iosPath,
    TargetPlatform.android => _androidPermissionsSettingsPath,
    _ => _otherSettingsPath,
  };
}

/// Where camera access is granted, written as the menu path the user follows.
String cameraSettingsPath() => _settingsPath(_iosCameraSettingsPath);

/// Where location access is granted, written as the menu path the user follows.
String locationSettingsPath() => _settingsPath(_iosLocationSettingsPath);

/// The saved cloud's provenance from a finish / checkpoint / replay result
/// map (CONTRACT v2 section 1): the NEW optional string key
/// `pointCloudOrigin` — `fused-voxels` says the cloud IS the scan's
/// geometry (the plugin's fused voxel points, which keep their own
/// confidence, sample count and class arrays) and is accepted only for a
/// NON-EMPTY cloud; the three wire names Dart already knows and any other
/// value behave exactly as today (no key): the caller's inference wins.
///
/// When `fused-voxels` is refused (empty or missing cloud) the note that
/// the plugin's key was refused is written INTO the diagnostics JSON —
/// [diagnosticsJson] re-encoded with one added `pointCloudOriginRefused`
/// entry, or a fresh diagnostics object when there was none — so the audit
/// trail shows why the origin statement differs from the plugin's claim.
/// When the plugin's `diagnostics` was NOT a JSON object, its raw text is
/// kept beside the note (`pointCloudOriginRefusedRawDiagnostics`) instead
/// of being dropped (review finding N3).
///
/// A cloud blob that carries the sample-count/class arrays (flags `0x4` /
/// `0x8`) WITHOUT the `pointCloudOrigin` key is handled exactly as today —
/// the origin is inferred, and the arrays cannot survive processing because
/// no scan of today's origins may keep them — but it leaves a
/// `pointCloudArraysWithoutOrigin` note in the diagnostics, so the audit
/// trail says why a plugin's arrays were not honoured (review finding N5).
/// The key's sibling case — a PRESENT key that is not honoured
/// (`fused-voxels` on an empty cloud, one of today's other wire names, an
/// unknown or non-string value) — behaves as today too and leaves its own
/// note beside the arrays (`pointCloudOriginRefused` /
/// `pointCloudOriginNotFusedVoxels`), so every drop of 0x4/0x8 arrays is
/// explained in the diagnostics (review finding N8).
///
/// Returns `(origin, diagnosticsJson, annotations)`: the resolved origin,
/// the diagnostics JSON to persist, and the notes ADDED here as a map —
/// `replayRecording` merges the same notes into [ReplayOutcome.report] so
/// the replay report and the scan's diagnostics never disagree (review
/// finding N4).
(PointCloudOrigin, String?, Map<String, String>?) _resolveCloudOrigin({
  required Map<Object?, Object?> r,
  required PointCloudOrigin inferred,
  required PointCloud? cloud,
  required String? diagnosticsJson,
}) {
  if (r['pointCloudOrigin'] != null) {
    final named = r['pointCloudOrigin'].toString();
    final nonEmpty = cloud != null && !cloud.isEmpty;
    if (named == PointCloudOrigin.fusedVoxels.wireName && nonEmpty) {
      return (PointCloudOrigin.fusedVoxels, diagnosticsJson, null);
    }
    if (named == PointCloudOrigin.fusedVoxels.wireName) {
      const note = "plugin key pointCloudOrigin='fused-voxels' refused: "
          'the cloud is empty; origin inferred instead';
      final (encoded, added) = _noteDiagnostics(
        diagnosticsJson,
        'pointCloudOriginRefused',
        note,
      );
      return (inferred, encoded, added);
    }
    // The three wire names of today (which no plugin writes — the contract
    // reserves the key for `fused-voxels`), unknown values and non-strings:
    // behave as today, the inference of the calling path wins — but beside
    // the 0x4/0x8 arrays that is no longer a silent drop: the diagnostics
    // say why the arrays were not honoured (review finding N8, the N5
    // note's sibling for a PRESENT key).
    if (cloud != null && (cloud.hasSampleCount || cloud.hasPointClass)) {
      final note = "plugin key pointCloudOrigin='$named' beside the "
          'sample-count/class arrays (flags 0x4/0x8): only '
          "'fused-voxels' keeps them — origin inferred, arrays not honoured";
      final (encoded, added) = _noteDiagnostics(
        diagnosticsJson,
        'pointCloudOriginNotFusedVoxels',
        note,
      );
      return (inferred, encoded, added);
    }
  } else if (cloud != null &&
      (cloud.hasSampleCount || cloud.hasPointClass)) {
    const note = 'the cloud blob carried the sample-count/class arrays '
        '(flags 0x4/0x8) without a pointCloudOrigin key: the origin was '
        "inferred and the arrays are not honoured — only a scan the plugin "
        "names 'fused-voxels' keeps them";
    final (encoded, added) = _noteDiagnostics(
      diagnosticsJson,
      'pointCloudArraysWithoutOrigin',
      note,
    );
    return (inferred, encoded, added);
  }
  return (inferred, diagnosticsJson, null);
}

/// Writes one diagnostic note INTO a diagnostics JSON payload: beside the
/// keys of a JSON object, or as a fresh object when there was none. When
/// the payload is NOT a JSON object (corrupt, or another JSON shape), its
/// raw text is kept beside the note under `<key>RawDiagnostics` instead of
/// being dropped. Returns the re-encoded JSON and the notes actually added.
(String, Map<String, String>) _noteDiagnostics(
  String? diagnosticsJson,
  String key,
  String note,
) {
  final prior = _tryDecodeJsonObject(diagnosticsJson);
  final annotated = <String, dynamic>{
    ...?prior,
    key: note,
    if (prior == null &&
        diagnosticsJson != null &&
        diagnosticsJson.trim().isNotEmpty)
      '${key}RawDiagnostics': diagnosticsJson,
  };
  return (jsonEncode(annotated), {key: note});
}

/// Tolerant decode of a diagnostics/report string that should be a JSON
/// object; null when absent or not an object (the note then starts a fresh
/// diagnostics object rather than corrupting a non-JSON payload).
Map<String, dynamic>? _tryDecodeJsonObject(String? raw) {
  if (raw == null) return null;
  try {
    final v = jsonDecode(raw);
    return v is Map<String, dynamic> ? v : null;
  } on FormatException {
    return null;
  }
}

/// The refusal message before a scan: what is needed, where to allow it, how
/// to continue. Shown with an "Open Settings" action
/// ([openSettingsActionLabel] → [CaptureChannel.openAppSettings]).
String cameraAccessRequiredMessage() =>
    'Camera access is required to scan. Allow access in ${cameraSettingsPath()}, '
    'then try again.';

/// The refusal message when geotagging was switched on without location
/// access.
String locationAccessDeniedMessage() =>
    'Location access was not allowed — geotagging stays off. Allow it in '
    '${locationSettingsPath()}.';

/// Map a [CaptureMode] to the scan-model preset enum ([ScanPreset] lives in
/// `model/scan.dart`, which this file already imports — the reverse import
/// would be a cycle, so the mappers live on this side of the boundary).
extension CaptureModeAsPreset on CaptureMode {
  ScanPreset get asScanPreset => switch (this) {
        CaptureMode.room => ScanPreset.room,
        CaptureMode.object => ScanPreset.object,
        CaptureMode.outdoor => ScanPreset.outdoor,
      };
}

/// Named native failure outcomes for finish/cancel/replay. The Android plugin
/// answers with matching PlatformException codes; [fromPlatform] maps them.
enum CaptureFailureCode {
  captureEmpty,
  extractEmpty,
  extractFailed,
  packFailed,
  finishInProgress,
  finishTimeout,
  cancelled,
  replayFailed,
  replayUnsupported,
  unknown,
}

class CaptureFailure implements Exception {
  const CaptureFailure({required this.code, required this.message});

  factory CaptureFailure.fromPlatform(PlatformException e) {
    final code = switch (e.code) {
      'no-frames' => CaptureFailureCode.captureEmpty,
      'extract-empty' => CaptureFailureCode.extractEmpty,
      'extract-failed' => CaptureFailureCode.extractFailed,
      'pack-failed' => CaptureFailureCode.packFailed,
      'finish-in-progress' => CaptureFailureCode.finishInProgress,
      'finish-timeout' => CaptureFailureCode.finishTimeout,
      'cancelled' => CaptureFailureCode.cancelled,
      'replay-failed' => CaptureFailureCode.replayFailed,
      _ => CaptureFailureCode.unknown,
    };
    return CaptureFailure(code: code, message: e.message ?? e.code);
  }

  final CaptureFailureCode code;
  final String message;

  /// One honest line for the HUD/snackbar.
  String get explanation => switch (code) {
        CaptureFailureCode.captureEmpty =>
          'No depth frames were captured — move the phone while surfaces are tracked, then try again.',
        CaptureFailureCode.extractEmpty =>
          'The fused field produced no surface — the scan covered too little.',
        CaptureFailureCode.extractFailed =>
          'Mesh reconstruction failed: $message',
        CaptureFailureCode.packFailed => 'Point-cloud packing failed: $message',
        CaptureFailureCode.finishInProgress =>
          'Still finishing the previous scan — wait for it to settle.',
        CaptureFailureCode.finishTimeout =>
          'Reconstruction took too long and was abandoned: $message',
        CaptureFailureCode.cancelled => 'Capture cancelled.',
        CaptureFailureCode.replayFailed => 'Replay failed: $message',
        CaptureFailureCode.replayUnsupported => message,
        CaptureFailureCode.unknown => message,
      };

  @override
  String toString() => 'CaptureFailure(${code.name}): $message';
}

/// What `finish()` hands back: the raw (pre-processing) scan plus the exact
/// wire blobs the native packers produced — kept so raw artifacts can be
/// archived for comparison against the processed result.
class CaptureFinish {
  const CaptureFinish({
    required this.scan,
    this.rawMeshBlob,
    this.rawCloudBlob,
    this.sessionClosed = false,
  });

  final Scan scan;

  /// Raw STM1 bytes as returned by the native packer (null in simulate mode).
  final Uint8List? rawMeshBlob;

  /// Raw STC1 bytes (surface-only cloud) as returned by the native packer.
  final Uint8List? rawCloudBlob;

  /// Whether this result came from `finish`, including a checkpoint's fallback
  /// to it. The review's Done action must not finish that native session twice.
  final bool sessionClosed;
}

class ReplayOutcome {
  const ReplayOutcome({this.report, this.scan, this.error});

  /// The native replay report: counts, applied recipe, provenance settings,
  /// SHA-256 mesh/cloud digests, failure code when nothing surfaced.
  final Map<String, dynamic>? report;

  /// The replayed geometry (empty mesh when the replay produced no surface).
  final Scan? scan;

  /// Set when the replay could not run at all.
  final String? error;

  bool get ran => error == null;
}

/// STR1 format constants mirrored from the native writer (Recording.kt).
class RecordingFormat {
  static const String fileExtension = '.str1';
  static const String partialName = '.str1.partial';
}

/// What capture this device can do, surfaced before the user starts.
class CaptureSupport {
  const CaptureSupport({
    required this.supported,
    required this.quality,
    this.reason,
    this.canInstall = false,
  });
  final bool supported;
  final CaptureQuality quality;

  /// Human-readable reason when [supported] is false (no ToF, ARCore missing…).
  final String? reason;

  /// True when the blocker is a missing/outdated ARCore the user can fix —
  /// the UI can offer an install/update button ([CaptureChannel.requestArCoreInstall]).
  final bool canInstall;
}

/// A live update during a capture session.
class CaptureEvent {
  CaptureEvent({
    required this.coverage,
    required this.frameCount,
    required this.vertexCount,
    this.keyframes = 0,
    this.incrementalMesh,
    this.status,
    this.state,
    this.loopClosed = false,
    this.driftMeters,
    this.pathMeters,
    this.frameMsAvg = 0,
    this.frameMsMax = 0,
    this.acquired,
    this.fresh,
    this.staleSkipped,
    this.submitted,
    this.integrated,
    this.droppedQueueFull,
    this.droppedNoBuffer,
    this.failedFrames,
    this.queueLatencyMs,
    this.acquireMs,
    this.copyMs,
    this.recordMs,
    this.depthIntervalMs,
    this.startInfo,
    this.integrationMode,
    this.appliedConfig,
    this.sectorCoverage,
    this.floorCoverage,
    this.ceilingCoverage,
    this.cameraYawDeg,
    this.voxelFill,
    this.voxelCapReached,
    this.walkPathXZ,
    this.gridExtentMeters,
    this.liveSeq,
    this.livePointCount,
    this.livePoints,
    this.livePlaneCount,
    this.livePlanes,
    this.cameraPosition,
    this.cameraForward,
    this.liveFeatureCount,
    this.liveFeaturePoints,
  });

  /// 0..1 rough scanned-coverage estimate (drives the progress ring).
  final double coverage;
  final int frameCount;
  final int vertexCount;

  /// How many posed color keyframes have been captured so far. More keyframes →
  /// more of the final mesh gets real color (vs. neutral grey). Surfaced so the
  /// capture UI can nudge the user to cover the space ("keep moving to colour it").
  final int keyframes;

  /// Per-frame fusion time (ms): the average since capture start (EMA) and the
  /// worst frame. The measurement behind the compute-acceleration decision —
  /// if avg approaches the ~33 ms frame budget on slow devices, the next step
  /// is docs/COMPUTE-ACCELERATION.md's ladder (SoA store → GPU compute).
  final double frameMsAvg;
  final double frameMsMax;

  /// Optional incremental mesh preview (decimated) for the live overlay.
  final MeshData? incrementalMesh;

  /// Native capture-state line (AR session/tracking/depth) for the HUD. Null
  /// when nothing has changed — the HUD keeps showing the last status.
  final String? status;

  /// Typed native capture state that travels beside [status] (a [CaptureState]
  /// name from the Android plugin: "starting", "recording", "waitingForDepth",
  /// "trackingLost", "paused", "error", or "busy" for non-fatal notices).
  /// Null when the native build doesn't send one (iOS, older Android plugin) —
  /// the HUD then derives the chip from [status] instead, so a reworded native
  /// string can never silently break the chip.
  final String? state;

  /// Loop closure detected (360° walk returned to its start) — fires once.
  final bool loopClosed;

  /// Start↔current distance at closure, metres — the seam offset estimate.
  final double? driftMeters;

  /// Walking distance accumulated before closure, metres.
  final double? pathMeters;

  // ── milestone-8 counters (null when the build doesn't send them) ─────────
  final int? acquired;
  final int? fresh;
  final int? staleSkipped;
  final int? submitted;
  final int? integrated;
  final int? droppedQueueFull;
  final int? droppedNoBuffer;
  final int? failedFrames;
  final double? queueLatencyMs;

  // ── capture-throughput timings in ms (null when the build doesn't send them)
  /// GL thread: acquiring depth + confidence + CPU camera images from ARCore.
  final double? acquireMs;

  /// GL thread: copying every plane into pooled buffers.
  final double? copyMs;

  /// Fusion worker: appending one packet to the opt-in recording (0 when not
  /// recording). Runs on the same worker as integration, so a slow disk drops
  /// frames just like slow fusion does.
  final double? recordMs;

  /// Interval between genuinely fresh depth images — ARCore's real depth
  /// update rate on this device, independent of the render rate.
  final double? depthIntervalMs;

  /// The native values ACTUALLY applied at start (mode/voxel/depth/record) —
  /// shown once by the HUD so the session config is never assumed.
  final Map<Object?, Object?>? startInfo;

  /// The TSDF integration strategy the native side actually started with (the
  /// `IntegrationMode` name: "RAY_BAND", or "VOXEL_CENTER" for the opt-in
  /// experimental flatter-walls Room integration). Null when the build
  /// doesn't send it (iOS, older Android) — the HUD then stays quiet.
  final String? integrationMode;

  /// One-line summary of the applied capture config, emitted right after start.
  final String? appliedConfig;

  // ── spatial coverage (null when the native side does not send it) ───────
  /// Eight relative wall-coverage scores (0..1) per 45° sector of the WORLD
  /// frame fixed at scan start: bearing 0° = the phone's initial facing,
  /// increasing clockwise. Relative to the scan itself — never a percentage
  /// of the room.
  final List<double>? sectorCoverage;

  /// Relative floor / ceiling coverage (0..1), same meaning.
  final double? floorCoverage;
  final double? ceilingCoverage;

  /// Bearing (0..360) of the camera's current forward direction, in the same
  /// frame as [sectorCoverage] — lets the UI show gaps relative to the user.
  final double? cameraYawDeg;

  // ── native voxel-grid headroom (null when the build doesn't send them) ───
  /// How full the fused voxel grid is (0..1) — occupancy against the hard
  /// cap the capture preset configured. Null on iOS and older Android builds
  /// that don't report it; the HUD simply stays quiet then.
  final double? voxelFill;

  /// True once the grid hit its hard cap: new geometry is no longer being
  /// added, so the scan should be finished. Null when unreported.
  final bool? voxelCapReached;

  // ── mini-map payloads (null when the build doesn't send them — iOS,
  //    older Android builds — the HUD then simply never draws a map) ────────
  /// Walked path: flat [x0, z0, x1, z1, …] world metres (Y up, origin at
  /// the session start), sampled by the native side on a 5 cm cadence.
  /// Null or odd-length → no map path.
  final List<double>? walkPathXZ;

  /// Fused-grid bounds: flat [minX, minY, minZ, maxX, maxY, maxZ] world
  /// metres. Null or not exactly 6 → no map rectangle.
  final List<double>? gridExtentMeters;

  // ── live object fitting (Phase 2; null when the build doesn't send them,
  //    i.e. iOS, flag OFF, or older Android builds — the HUD then simply
  //    never live-fits and behaviour is byte-identical to before) ────────────
  /// Monotonic sequence number of the live snapshot. Events whose
  /// [liveSeq] is not greater than the last accepted one are stale and are
  /// dropped ([LiveSeqGate]).
  final int? liveSeq;

  /// How many XYZ points [livePoints] carries (as the native side counted).
  final int? livePointCount;

  /// Decimated snapshot positions: a float32 little-endian view of the
  /// XYZ triples packed in the `livePoints` byte array.
  final Float32List? livePoints;

  /// How many ARCore planes [livePlanes] carries (as the native side counted).
  final int? livePlaneCount;

  /// The ARCore planes seen now (normal + centre), for the live fit's seeds.
  final List<LivePlaneSeed>? livePlanes;

  // ── aim-to-fit preview (null when the build doesn't send them — iOS,
  //    older Android builds, or liveVectorize off; the HUD then simply never
  //    aims and behaviour is unchanged) ──────────────────────────────────────
  /// Camera position at the snapshot (world frame, XYZ metres) — the origin
  /// of the aim ray for lib/vectorize/live_aim.dart.
  final List<double>? cameraPosition;

  /// Camera forward direction at the snapshot (world frame, XYZ; normalised
  /// by the consumer) — the direction of the aim ray.
  final List<double>? cameraForward;

  /// How many XYZ points [liveFeaturePoints] carries (as the native side
  /// counted).
  final int? liveFeatureCount;

  /// Sparse feature positions: a float32 little-endian view of the XYZ
  /// triples packed in the `liveFeaturePoints` byte array — the aim fit's
  /// high-trust input.
  final Float32List? liveFeaturePoints;

  factory CaptureEvent.fromMap(Map<Object?, Object?> m) {
    final blob = m['preview'] as Uint8List?;
    final startInfo = m['startInfo'] as Map<Object?, Object?>?;
    return CaptureEvent(
      coverage: (m['coverage'] as num?)?.toDouble() ?? 0,
      frameCount: (m['frameCount'] as num?)?.toInt() ?? 0,
      vertexCount: (m['vertexCount'] as num?)?.toInt() ?? 0,
      keyframes: (m['keyframes'] as num?)?.toInt() ?? 0,
      incrementalMesh: blob != null ? MeshCodec.decodeMesh(blob) : null,
      status: m['status'] as String?,
      state: m['state'] as String?,
      loopClosed: m['loopClosed'] as bool? ?? false,
      driftMeters: (m['driftMeters'] as num?)?.toDouble(),
      pathMeters: (m['pathMeters'] as num?)?.toDouble(),
      frameMsAvg: (m['frameMsAvg'] as num?)?.toDouble() ?? 0,
      frameMsMax: (m['frameMsMax'] as num?)?.toDouble() ?? 0,
      acquired: (m['acquired'] as num?)?.toInt(),
      fresh: (m['fresh'] as num?)?.toInt(),
      staleSkipped: (m['staleSkipped'] as num?)?.toInt(),
      submitted: (m['submitted'] as num?)?.toInt(),
      integrated: (m['integrated'] as num?)?.toInt(),
      droppedQueueFull: (m['droppedQueueFull'] as num?)?.toInt(),
      droppedNoBuffer: (m['droppedNoBuffer'] as num?)?.toInt(),
      failedFrames: (m['failedFrames'] as num?)?.toInt(),
      queueLatencyMs: (m['queueLatencyMs'] as num?)?.toDouble(),
      acquireMs: (m['acquireMs'] as num?)?.toDouble(),
      copyMs: (m['copyMs'] as num?)?.toDouble(),
      recordMs: (m['recordMs'] as num?)?.toDouble(),
      depthIntervalMs: (m['depthIntervalMs'] as num?)?.toDouble(),
      startInfo: startInfo,
      integrationMode: startInfo?['integrationMode'] as String?,
      appliedConfig: m['appliedConfig'] as String?,
      sectorCoverage: (m['sectorCoverage'] as List<Object?>?)
          ?.map((v) => (v as num).toDouble())
          .toList(),
      floorCoverage: (m['floorCoverage'] as num?)?.toDouble(),
      ceilingCoverage: (m['ceilingCoverage'] as num?)?.toDouble(),
      cameraYawDeg: (m['cameraYawDeg'] as num?)?.toDouble(),
      voxelFill: (m['voxelFill'] as num?)?.toDouble(),
      voxelCapReached: m['voxelCapReached'] as bool?,
      walkPathXZ: _doubleListFrom(m['walkPathXZ']),
      gridExtentMeters: _doubleListFrom(m['gridExtentMeters']),
      liveSeq: (m['liveSeq'] as num?)?.toInt(),
      livePointCount: (m['livePointCount'] as num?)?.toInt(),
      livePoints: _livePointsView(m['livePoints']),
      livePlaneCount: (m['livePlaneCount'] as num?)?.toInt(),
      livePlanes: _livePlanesFrom(m['livePlanes']),
      cameraPosition: _vec3From(m['cameraPosition']),
      cameraForward: _vec3From(m['cameraForward']),
      liveFeatureCount: _intOrNull(m['liveFeatureCount']),
      liveFeaturePoints: _livePointsView(m['liveFeaturePoints']),
    );
  }

  /// Decode the `livePoints` byte array into a float32 little-endian VIEW of
  /// the XYZ triples (no copy on the aligned fast path). Anything malformed
  /// (wrong type, not a whole number of 4-byte floats, too short) reads as
  /// null — a bad snapshot must never throw on the event thread.
  static Float32List? _livePointsView(Object? raw) {
    if (raw is! Uint8List) return null;
    final floats = raw.length ~/ 4;
    if (floats < 3 || raw.length % 4 != 0) return null;
    if (raw.offsetInBytes % 4 == 0) {
      return Float32List.view(raw.buffer, raw.offsetInBytes, floats);
    }
    // Misaligned backing buffer: copy instead of throwing.
    final out = Float32List(floats);
    final bd = ByteData.sublistView(raw);
    for (var i = 0; i < floats; i++) {
      out[i] = bd.getFloat32(i * 4, Endian.little);
    }
    return out;
  }

  /// Decode the `livePlanes` list of {nx, ny, nz, cx, cy, cz} maps. Entries
  /// that are not maps are skipped; missing numbers read as 0 — tolerant by
  /// contract, like every other channel parser here.
  static List<LivePlaneSeed>? _livePlanesFrom(Object? raw) {
    if (raw is! List) return null;
    final out = <LivePlaneSeed>[];
    for (final entry in raw) {
      if (entry is! Map) continue;
      out.add(
        LivePlaneSeed(
          normal: Vector3(
            (entry['nx'] as num?)?.toDouble() ?? 0,
            (entry['ny'] as num?)?.toDouble() ?? 0,
            (entry['nz'] as num?)?.toDouble() ?? 0,
          ),
          centre: Vector3(
            (entry['cx'] as num?)?.toDouble() ?? 0,
            (entry['cy'] as num?)?.toDouble() ?? 0,
            (entry['cz'] as num?)?.toDouble() ?? 0,
          ),
        ),
      );
    }
    return out;
  }

  /// Decode an XYZ triple (the aim ray's pose keys) tolerantly: not a list,
  /// or shorter than three entries → null; non-num entries read as 0 — a
  /// malformed pose must never throw on the event thread.
  static List<double>? _vec3From(Object? raw) {
    if (raw is! List || raw.length < 3) return null;
    double at(int i) => raw[i] is num ? (raw[i] as num).toDouble() : 0.0;
    return [at(0), at(1), at(2)];
  }

  /// Tolerant double-list read for the mini-map keys: not a List → null
  /// (wrong-typed values degrade instead of throwing on the event thread).
  static List<double>? _doubleListFrom(Object? raw) {
    if (raw is! List) return null;
    return raw.map((v) => v is num ? v.toDouble() : 0.0).toList();
  }

  /// Tolerant int read for the aim keys: not a num → null (the pre-existing
  /// scalar keys cast strictly; these are new and opt-in, so wrong-typed
  /// values degrade instead of throwing on the event thread).
  static int? _intOrNull(Object? v) => v is num ? v.toInt() : null;
}

/// Stale-snapshot gate for the live fit stream: the native side repeats the
/// last snapshot's `liveSeq` on ordinary progress events, so an event whose
/// [CaptureEvent.liveSeq] is not GREATER than the last accepted one is stale
/// and must be dropped (the newest input wins; nothing older re-fits).
/// Events without a liveSeq pass through — the gate only guards the live
/// stream. Reset per session (and per continued checkpoint, in case the
/// native sequence restarts).
class LiveSeqGate {
  int _lastSeq = -1;

  /// True when [e] carries a liveSeq greater than the last accepted one (or
  /// no liveSeq at all, i.e. not a live snapshot). Accepting records the seq.
  bool accepts(CaptureEvent e) {
    final seq = e.liveSeq;
    if (seq == null) return true;
    if (seq <= _lastSeq) return false;
    _lastSeq = seq;
    return true;
  }

  /// Session restart (or checkpoint continue): forget the last sequence.
  void reset() => _lastSeq = -1;
}

/// Binary layout for mesh/cloud blobs crossing the channel.
///
/// Little-endian. A tiny header then packed buffers. This is intentionally simple
/// (no protobuf dep) and symmetric with the native encoders in the plugins.
///
/// MESH blob:
///   magic  u32  0x53544D31 ('STM1')
///   vCount u32
///   iCount u32
///   flags  u32   bit0 = has normals, bit1 = has colors
///   positions  vCount*3  f32
///   normals    vCount*3  f32   (if bit0)
///   colors     vCount*4  u8    (if bit1)
///   indices    iCount    u32
///
/// CLOUD blob:
///   magic  u32  0x53544331 ('STC1')
///   pCount u32
///   flags  u32   bit0 = has colors, bit1 = has confidence
///   positions  pCount*3  f32
///   colors     pCount*4  u8    (if bit0)
///   confidence pCount     f32   (if bit1)
class MeshCodec {
  static const int meshMagic = 0x53544D31;
  static const int cloudMagic = 0x53544331;

  /// Encode a mesh as an STM1 blob — symmetric with the native encoders and
  /// [decodeMesh]. Used by scan persistence.
  static Uint8List encodeMesh(MeshData m) {
    final hasNormals = m.normals.isNotEmpty;
    final hasColors = m.colors.isNotEmpty;
    final size = 16 +
        m.positions.length * 4 +
        (hasNormals ? m.normals.length * 4 : 0) +
        (hasColors ? m.colors.length : 0) +
        m.indices.length * 4;
    final b = ByteData(size);
    var o = 0;
    void u32(int v) {
      b.setUint32(o, v, Endian.little);
      o += 4;
    }

    void f32(double v) {
      b.setFloat32(o, v, Endian.little);
      o += 4;
    }

    void u8(int v) {
      b.setUint8(o, v);
      o += 1;
    }

    u32(meshMagic);
    u32(m.vertexCount);
    u32(m.indices.length);
    u32((hasNormals ? 0x1 : 0x0) | (hasColors ? 0x2 : 0x0));
    for (final v in m.positions) {
      f32(v);
    }
    if (hasNormals) {
      for (final v in m.normals) {
        f32(v);
      }
    }
    if (hasColors) {
      for (final c in m.colors) {
        u8(c);
      }
    }
    for (final i in m.indices) {
      u32(i);
    }
    return b.buffer.asUint8List();
  }

  /// Encode a point cloud as an STC1 blob — symmetric with [decodeCloud].
  ///
  /// STC1 layout (little-endian): header (magic u32, point count u32, flags
  /// u32), then positions (f32 x, y, z per point), colours (flag `0x1`, 4
  /// bytes RGBA per point), confidence (flag `0x2`, f32 per point), sample
  /// count (flag `0x4`, u32 per point) and classification (flag `0x8`, u8
  /// per point) — the section order of the contract, with the two new
  /// sections appended AFTER the historical ones. A cloud without the new
  /// arrays encodes byte-identically to the historical writer: its flags
  /// stay inside `0x0`–`0x3`.
  static Uint8List encodeCloud(PointCloud c) {
    final hasColors = c.colors.isNotEmpty;
    final hasConf = c.confidence.isNotEmpty;
    final hasSamples = c.sampleCount != null;
    final hasClass = c.pointClass != null;
    final size = 12 +
        c.positions.length * 4 +
        (hasColors ? c.colors.length : 0) +
        (hasConf ? c.confidence.length * 4 : 0) +
        (hasSamples ? c.sampleCount!.length * 4 : 0) +
        (hasClass ? c.pointClass!.length : 0);
    final b = ByteData(size);
    var o = 0;
    void u32(int v) {
      b.setUint32(o, v, Endian.little);
      o += 4;
    }

    void f32(double v) {
      b.setFloat32(o, v, Endian.little);
      o += 4;
    }

    void u8(int v) {
      b.setUint8(o, v);
      o += 1;
    }

    u32(cloudMagic);
    u32(c.count);
    u32(
      (hasColors ? 0x1 : 0x0) |
          (hasConf ? 0x2 : 0x0) |
          (hasSamples ? 0x4 : 0x0) |
          (hasClass ? 0x8 : 0x0),
    );
    for (final v in c.positions) {
      f32(v);
    }
    if (hasColors) {
      for (final col in c.colors) {
        u8(col);
      }
    }
    if (hasConf) {
      for (final cf in c.confidence) {
        f32(cf);
      }
    }
    if (hasSamples) {
      for (final s in c.sampleCount!) {
        u32(s);
      }
    }
    if (hasClass) {
      for (final cl in c.pointClass!) {
        u8(cl);
      }
    }
    return b.buffer.asUint8List();
  }

  static MeshData decodeMesh(Uint8List blob) {
    final bd = ByteData.sublistView(blob);
    var o = 0;
    final magic = bd.getUint32(o, Endian.little);
    o += 4;
    if (magic != meshMagic) {
      throw const FormatException('bad mesh blob magic');
    }
    final vCount = bd.getUint32(o, Endian.little);
    o += 4;
    final iCount = bd.getUint32(o, Endian.little);
    o += 4;
    final flags = bd.getUint32(o, Endian.little);
    o += 4;
    final hasNormals = flags & 0x1 != 0;
    final hasColors = flags & 0x2 != 0;
    // Bounded allocation: the buffers below are sized straight from the u32
    // counts, so check the blob against them BEFORE allocating — a truncated
    // blob, or one declaring 0xFFFFFFFF vertices, must not become a
    // multi-gigabyte allocation.
    _checkBlobLength(
      blob,
      'mesh',
      16 +
          vCount * 12 +
          (hasNormals ? vCount * 12 : 0) +
          (hasColors ? vCount * 4 : 0) +
          iCount * 4,
      '$vCount vertices, $iCount indices, flags $flags',
    );

    final positions = Float32List(vCount * 3);
    for (var i = 0; i < positions.length; i++) {
      positions[i] = bd.getFloat32(o, Endian.little);
      o += 4;
    }
    Float32List normals = Float32List(0);
    if (hasNormals) {
      normals = Float32List(vCount * 3);
      for (var i = 0; i < normals.length; i++) {
        normals[i] = bd.getFloat32(o, Endian.little);
        o += 4;
      }
    }
    Uint8List colors = Uint8List(0);
    if (hasColors) {
      colors = Uint8List(vCount * 4);
      for (var i = 0; i < colors.length; i++) {
        colors[i] = bd.getUint8(o);
        o += 1;
      }
    }
    final indices = Uint32List(iCount);
    for (var i = 0; i < iCount; i++) {
      indices[i] = bd.getUint32(o, Endian.little);
      o += 4;
    }
    return MeshData(
      positions: positions,
      indices: indices,
      normals: normals,
      colors: colors,
    );
  }

  static PointCloud decodeCloud(Uint8List blob) {
    final bd = ByteData.sublistView(blob);
    var o = 0;
    final magic = bd.getUint32(o, Endian.little);
    o += 4;
    if (magic != cloudMagic) {
      throw const FormatException('bad cloud blob magic');
    }
    final pCount = bd.getUint32(o, Endian.little);
    o += 4;
    final flags = bd.getUint32(o, Endian.little);
    o += 4;
    // The four known sections are colours (0x1), confidence (0x2), sample
    // count (0x4) and classification (0x8). A bit outside 0xF declares a
    // section this build cannot read — and its byte length cannot be
    // checked — so the blob is refused by name before anything is decoded.
    if (flags & ~0xF != 0) {
      throw FormatException(
        'unsupported cloud blob flags 0x${flags.toRadixString(16)}: this '
        'build reads bits 0x1 (colours), 0x2 (confidence), 0x4 (sample '
        'count) and 0x8 (classification) only',
      );
    }
    final hasColors = flags & 0x1 != 0;
    final hasConf = flags & 0x2 != 0;
    final hasSamples = flags & 0x4 != 0;
    final hasClass = flags & 0x8 != 0;
    // Same bounded-allocation check as [decodeMesh]: confidence and sample
    // count are one f32/u32 per point, colours four bytes, class one byte.
    _checkBlobLength(
      blob,
      'cloud',
      12 +
          pCount * 12 +
          (hasColors ? pCount * 4 : 0) +
          (hasConf ? pCount * 4 : 0) +
          (hasSamples ? pCount * 4 : 0) +
          (hasClass ? pCount : 0),
      '$pCount points, flags $flags',
    );

    final positions = Float32List(pCount * 3);
    for (var i = 0; i < positions.length; i++) {
      positions[i] = bd.getFloat32(o, Endian.little);
      o += 4;
    }
    Uint8List colors = Uint8List(0);
    if (hasColors) {
      colors = Uint8List(pCount * 4);
      for (var i = 0; i < colors.length; i++) {
        colors[i] = bd.getUint8(o);
        o += 1;
      }
    }
    Float32List conf = Float32List(0);
    if (hasConf) {
      conf = Float32List(pCount);
      for (var i = 0; i < pCount; i++) {
        conf[i] = bd.getFloat32(o, Endian.little);
        o += 4;
      }
    }
    final Uint32List? samples;
    if (hasSamples) {
      final s = Uint32List(pCount);
      for (var i = 0; i < pCount; i++) {
        s[i] = bd.getUint32(o, Endian.little);
        o += 4;
      }
      samples = s;
    } else {
      samples = null;
    }
    final Uint8List? classes;
    if (hasClass) {
      final cl = Uint8List(pCount);
      for (var i = 0; i < pCount; i++) {
        cl[i] = bd.getUint8(o);
        o += 1;
      }
      classes = cl;
    } else {
      classes = null;
    }
    return PointCloud(
      positions: positions,
      colors: colors,
      confidence: conf,
      sampleCount: samples,
      pointClass: classes,
    );
  }

  /// Guards the allocation the header counts ask for: every typed buffer in
  /// [decodeMesh]/[decodeCloud] is sized straight from the u32 counts, so a
  /// truncated blob — or a hostile one declaring 0xFFFFFFFF vertices — must
  /// fail here, with a typed and descriptive error, instead of becoming a
  /// multi-gigabyte allocation that ends in an out-of-memory. [needed] is
  /// the exact byte length a well-formed blob with these counts and flags
  /// must have; [detail] names them for the message.
  static void _checkBlobLength(
    Uint8List blob,
    String kind,
    int needed,
    String detail,
  ) {
    if (blob.length < needed) {
      throw FormatException(
        'truncated $kind blob: the header declares $detail, which needs '
        '$needed bytes, but the blob holds ${blob.length}',
      );
    }
  }
}
