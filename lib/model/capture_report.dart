import 'dart:convert';

import 'package:vector_math/vector_math_64.dart' show Vector3;

import '../mesh/colour_neutralise.dart' show ColourNeutralisation;
import '../mesh/regularize.dart'
    show RoomMeasurements, WallSpan, measureRoom, scanPlanesFromObjects;
import '../mesh/straighten.dart' show straightenedKey;
import '../vectorize/coverage_verdict.dart' show kVerdictMinSectorCoverage;
import '../vectorize/plane_objects.dart';
import '../vectorize/persistence.dart';
import 'scan.dart';

/// The typed, honest post-capture report behind the review screen's Report
/// tab: every value is either MEASURED (from the scan's geometry or the
/// native pipeline diagnostics) or absent (null → the UI shows "—").
///
/// Parsing is deliberately tolerant: old `scan.json` files carry no
/// diagnostics at all, and field shapes can drift — a missing or mistyped
/// field degrades to null, it never throws.
class CaptureReport {
  const CaptureReport({
    required this.quality,
    this.simulated = false,
    this.preset,
    this.camera,
    this.session,
    this.frames,
    this.depth,
    this.pointCount,
    this.pointCloudOrigin,
    this.pointCloudCount,
    this.triangleCount,
    this.planeCount,
    this.keyframeCount,
    this.dimensionsMeters,
    this.approximateDimensions = true,
    this.geoAccuracyMeters,
    this.voxelFill,
    this.voxelCapReached,
    this.roomMeasurements,
    this.vectorRows = const <VectorObjectRow>[],
    this.vectorSummary,
    this.loopDriftMeters,
    this.loopPathMeters,
    this.calibration,
    this.scaleFit,
    this.loopSeam,
    this.depthAvailability,
    this.liveFitActive = false,
    this.liveFitEnoughSeconds,
    this.colourNeutralised = false,
    this.colourCbOffset,
    this.colourCrOffset,
    this.recommendations = const <String>[],
    this.coverageShares,
  });

  /// The capture quality the scan actually achieved.
  final CaptureQuality quality;

  /// True when the geometry came from the sensorless simulation path
  /// (`SyntheticScan` ids are prefixed `sim-`). The [Scan] model itself
  /// carries `lidar` for these — the id prefix is the only durable marker.
  final bool simulated;

  /// The capture preset the scan was made with (Room / Object / Outdoor),
  /// when known — from the [Scan] itself, or derived from the diagnostics'
  /// `settings.mode` for older scans. Null when neither is available.
  final ScanPreset? preset;

  /// The camera config the native side actually applied, when reported.
  final CaptureCameraInfo? camera;

  /// Wall-clock session timings from the native side, when reported.
  final CaptureSessionStats? session;

  /// Per-frame pipeline counters, when reported.
  final CaptureFrameCounters? frames;

  /// Depth statistics accumulated during fusion, when reported.
  final CaptureDepthStats? depth;

  /// Mesh vertices (points) — null when the mesh is empty.
  final int? pointCount;

  /// Where the scan's SAVED point cloud comes from (see [PointCloudOrigin]).
  /// Null when unknown — old saved files and pre-processing scans carry no
  /// statement; the UI then shows "—", never a guess.
  final PointCloudOrigin? pointCloudOrigin;

  /// The saved cloud's own point count (the exported cloud's size), when a
  /// cloud exists; null when the scan carries none. For a processed scan
  /// this equals [pointCount] (the cloud IS the mesh's vertices).
  final int? pointCloudCount;

  /// Mesh triangles (`indices.length ~/ 3`) — null when the mesh is empty.
  final int? triangleCount;

  /// Structural planes ARCore tracked during the capture.
  final int? planeCount;

  /// Posed colour keyframes, when the scan model carries one. The [Scan]
  /// class has no such field yet, so this is null today — reported as a bare
  /// count, never phrased as proof of colour quality.
  final int? keyframeCount;

  /// Mesh bounding-box X/Y/Z in metres (point-cloud extents for cloud-only
  /// scans). Null when there is no geometry to measure.
  final Vector3? dimensionsMeters;

  /// True when the dimensions come from depth-from-motion (or unknown)
  /// capture — the UI must call them approximate.
  final bool approximateDimensions;

  /// GPS horizontal accuracy in metres, when the scan is geotagged; null
  /// otherwise. The stored record cannot distinguish "geotagging off" from
  /// "fix unavailable" — the UI labels both "No geotag".
  final double? geoAccuracyMeters;

  /// Native voxel-grid occupancy against the capture's hard cap (0..1),
  /// computed from the diagnostics' `voxels` and `settings.voxelCap` when
  /// BOTH are present. Null when either is missing (old files, iOS) — never
  /// guessed.
  final double? voxelFill;

  /// True when the diagnostics report the fused grid reached its hard cap:
  /// new geometry stopped being added. Null when the build didn't report it.
  final bool? voxelCapReached;

  /// Room-accuracy measurements of the CURRENT mesh against the tracked
  /// structural planes (per-plane inliers/RMS/max residual, floor & ceiling
  /// tilt, right-angle errors, wall-to-wall spans) — via `measureRoom` when
  /// there is geometry AND at least one plane. Null when not computable —
  /// never invented.
  final RoomMeasurements? roomMeasurements;

  /// One row per fitted vector object (the `vectorizePlanes` pass), in the
  /// objects' own order — class, provisional/final, inliers, extent covered
  /// and the fit residual in RMS mm. Empty when the scan carries no fit
  /// (flag OFF, old scans) — the Accuracy section then looks exactly as
  /// before. Wording is honest: "fit residual", never "accuracy".
  final List<VectorObjectRow> vectorRows;

  /// "N vector objects (planes): G ground, W walls, S sheet-pile candidates,
  /// U unclassified" — null when there are no vector objects. Road-tagged
  /// planes add "R road" to the counts when present. A class whose objects
  /// do not all stand firm appends its split — "15 walls (6 firm, 9
  /// doubtful)" — so the line never overstates what was measured.
  final String? vectorSummary;

  /// How far apart the walk's two ends were when the tracker closed the loop
  /// (metres), and the distance walked before closure. Non-null ONLY when a
  /// loop was actually closed — an open scan was never loop-checked.
  final double? loopDriftMeters;
  final double? loopPathMeters;

  /// The provable-scale calibration record, when the user measured a known
  /// length in the viewer. Null until then — the scale status says so.
  final ScanCalibration? calibration;

  /// The scale fit over the recorded spans ([Scan.spans]): control spans
  /// fit the factor, withheld check spans are compared against it. Null
  /// when the scan carries no spans at all (old scans, nothing measured).
  final ScaleFit? scaleFit;

  /// The loop-seam measurement computed FROM STORED POSES
  /// ([Scan.loopPoses]), with its method stated. Null today on every real
  /// scan — no build writes poses yet (iPhone data seam, see
  /// [Scan.loopPoses]) — and built for the moment one does.
  final LoopSeamMeasurement? loopSeam;

  /// Depth-available time as a share of tracked time (depthMs / trackingMs,
  /// both > 0) — a MEASURED ratio, labelled as such, never a coverage score.
  /// Null when either side was not reported.
  final double? depthAvailability;

  /// True when the scan was captured with the experimental live object
  /// fitting on (Phase 2 `liveVectorize`, read from processMetricsJson).
  /// False for flag-off scans and every scan captured before the feature.
  final bool liveFitActive;

  /// The scan's FIRST elapsed second at which the live fit judged the scan
  /// complete ("enough"), when it ever did. Null while absent — including
  /// "live fitting was on but never judged the scan complete".
  final int? liveFitEnoughSeconds;

  /// True when the scan's saved vertex colours were neutralised by the
  /// opt-in ESTIMATE (the measured warm cast cancelled; see
  /// lib/mesh/colour_neutralise.dart) — read from the scan's process
  /// metrics. False for "as seen" scans and every scan captured before the
  /// feature: absent means the colours are exactly as the camera saw them.
  final bool colourNeutralised;

  /// The measured chroma cast (YCbCr units from neutral, centred 128) that
  /// the neutralisation removed — recorded next to the flag so the report
  /// states the applied estimate. Null when the flag is absent (or the
  /// offsets never rode the metrics).
  final double? colourCbOffset;
  final double? colourCrOffset;

  /// The one-line colour note for the Report tab and the PDF: what was done
  /// and the assumption it rests on. Null for "as seen" scans — the surfaces
  /// then show no colour row at all, exactly as before the feature.
  String? get colourSummary {
    if (!colourNeutralised) return null;
    final applied = colourCbOffset != null && colourCrOffset != null
        ? ColourNeutralisation(
            castCb: colourCbOffset!,
            castCr: colourCrOffset!,
          )
        : ColourNeutralisation.measured;
    return applied.note;
  }

  /// Actionable advice derived from the measured facts — never invented
  /// scores. Exactly one of: at least one triggered recommendation, or the
  /// single honest all-clear line [noProblemsMessage] /
  /// [noSessionStatsMessage] (see [recommendationsFor]).
  final List<String> recommendations;

  /// Absolute coverage (I04): the three measured shares of the stored cells
  /// (covered / well-observed / stale, each 0..1), read from the capture
  /// session's `coverage` process-metrics key. Null for scans captured
  /// before the feature (and when nothing was measured) — the report then
  /// shows no coverage row at all, exactly as before.
  final CoverageShares? coverageShares;

  /// The one line shown when no measured trigger fired AND the session
  /// reported statistics — a calm statement about what was checked, not a
  /// claim that everything is perfect.
  static const String noProblemsMessage =
      'No tracking or grid problems recorded.';

  /// The one line shown when the scan carries no session statistics at all
  /// (old files, iOS diagnostics without counters): nothing was measured, so
  /// no all-clear may be claimed.
  static const String noSessionStatsMessage =
      'No session statistics recorded for this scan.';

  /// The loop line for a scan whose walk never closed a circuit (or that
  /// carries no loop record at all).
  static const String noLoopCheckMessage =
      'No loop check performed (scan did not return to its start).';

  /// The scale line when no reference calibration was measured.
  static const String scaleNotCheckedMessage =
      'Scale not checked — measure a known length in the viewer to verify.';

  /// The accuracy-check verdict when fewer than two check spans were
  /// withheld from the scale fit (none recorded, or only one): the plan
  /// (I03) says the report states the accuracy is NOT checked rather than
  /// showing a number.
  static const String accuracyNotCheckedMessage =
      'Accuracy not checked — fewer than two check spans withheld.';

  /// The Accuracy note when a live-fit scan never reached "enough" — the
  /// honest counterpart of [liveFitSummary]'s reached case.
  static const String liveFitNeverCompleteMessage =
      'Live fit never judged the scan complete.';

  /// The provisional-live-objects disclosure (Phase 3): the objects drawn
  /// LIVE during the scan were provisional and were discarded at finish —
  /// the vector rows are the authoritative post-capture re-fit. Static so
  /// the Report tab, the PDF and the tests share the exact wording.
  static const String liveObjectsProvisionalNote =
      'Objects shown live during capture were provisional — the vector rows '
      'above are the final re-fit.';

  /// Footnote for the Frames section when the diagnostics carry no pipeline
  /// counters (iOS records session stats but not the per-frame counters).
  static const String androidCountersNote =
      'Some pipeline counters are only recorded on Android.';

  /// True for the calm check-mark lines (never rendered as a warning).
  static bool isCalmLine(String line) =>
      line == allClearMessage ||
      line == noProblemsMessage ||
      line == noSessionStatsMessage;

  /// The one line shown when no measured trigger fired.
  static const String allClearMessage =
      'No issues detected in the capture session.';

  /// The recommendation printed when the diagnostics report the fused grid
  /// hit its hard voxel cap: geometry after that point was silently dropped
  /// by the native grid, so the review must say what that means.
  static const String voxelCapRecommendation =
      'The scan reached the grid limit — some later surfaces may be missing. '
      'Scan a smaller area next time.';

  /// The honest technology line for this scan's quality.
  String get technologyLabel => simulated
      ? 'Simulated'
      : switch (quality) {
          CaptureQuality.lidar => 'LiDAR',
          CaptureQuality.depthFromMotion =>
            'Depth from motion — approximate geometry',
          CaptureQuality.unknown => 'Unknown',
        };

  /// "Captured as Room / Object / Outdoor" — the preset label the Report tab
  /// and the PDF both print. Null when the preset is unknown (old scans
  /// without diagnostics to derive it from); the UI shows "—" instead.
  String? get presetCaption => preset?.capturedAsLabel;

  /// The honest one-sentence provenance of the saved point cloud — the VALUE
  /// under the "Point cloud" label, e.g. "Derived from the processed mesh
  /// (67,884 points), no confidence values." (label + value read as one
  /// sentence in the PDF). Null when the origin is unknown (old saved files,
  /// no cloud) — nothing is printed rather than a guess. Wording shared by
  /// the PDF report and the tests.
  String? get pointCloudSummary {
    final origin = pointCloudOrigin;
    if (origin == null) return null;
    final count = pointCloudCount ?? 0;
    // Confidence is present only when the cloud itself carries it — which
    // the saved clouds of every current pipeline path do not (only the
    // archived iOS raw cloud does).
    final confidence = origin == PointCloudOrigin.lastFrameDepth;
    final t = origin.sentence(count: count, confidence: confidence);
    return '${t[0].toUpperCase()}${t.substring(1)}.';
  }

  /// The measured voxel-grid fill as a percentage ("82%"), or null when the
  /// diagnostics carried no voxel count + cap pair.
  String? get voxelFillSummary =>
      voxelFill == null ? null : formatRatio01(voxelFill);

  /// "GPS · ±N m" for a geotagged scan, "No geotag" otherwise.
  String get geoSummary => geoAccuracyMeters == null
      ? 'No geotag'
      : 'GPS · ±${_fmtAccuracy(geoAccuracyMeters!)} m';

  /// The live-fit (Phase 2) note for the Accuracy section: "Live fit judged
  /// the scan complete after m:ss." when the scan reached "enough", or the
  /// honest "never" line when it did not. Null when the scan was not
  /// captured with live fitting (flag off, old scans) — no row is shown.
  String? get liveFitSummary {
    if (!liveFitActive) return null;
    final s = liveFitEnoughSeconds;
    if (s == null) return liveFitNeverCompleteMessage;
    return 'Live fit judged the scan complete after ${formatClock(s * 1000)}.';
  }

  /// The provisional-live-objects row ([liveObjectsProvisionalNote]) when
  /// the scan was captured with live fitting; null otherwise — no row is
  /// shown, exactly like [liveFitSummary].
  String? get liveProvisionalSummary =>
      liveFitActive ? liveObjectsProvisionalNote : null;

  /// The absolute-coverage row (I04): the three measured shares as text —
  /// "covered 42% · well-observed 18% · stale 3%". Null when the scan
  /// carries no coverage shares (flag-era scans, nothing measured) — no row
  /// is shown, exactly as before the feature. Wording shared by the Report
  /// tab, the bundle's report.json and the tests.
  String? get coverageSummary {
    final c = coverageShares;
    if (c == null) return null;
    return 'covered ${formatRatio01(c.covered)} · '
        'well-observed ${formatRatio01(c.wellObserved)} · '
        'stale ${formatRatio01(c.stale)}';
  }

  /// The floor/ceiling goals row (I04): "floor goal 71% / ceiling goal 34%"
  /// — the same goals the capture guidance shows. Null with [coverageShares].
  String? get coverageGoalsSummary {
    final c = coverageShares;
    if (c == null) return null;
    return 'floor goal ${formatRatio01(c.floorGoal)} / '
        'ceiling goal ${formatRatio01(c.ceilingGoal)}';
  }

  /// The honesty note when the existing live-fit verdict CONTRADICTS the
  /// measured shares: the fit judged the scan complete while the covered
  /// share sits below the verdict's own minimum-coverage bar
  /// ([kVerdictMinSectorCoverage], reused as the comparison bar — named
  /// reuse, not a new threshold). The verdict is NOT changed; the report
  /// states the disagreement and lets the shares speak. Null when there is
  /// no live-fit "enough", no shares, or no contradiction.
  String? get coverageVerdictNote {
    final c = coverageShares;
    if (c == null) return null;
    if (liveFitEnoughSeconds == null) return null;
    if (c.covered >= kVerdictMinSectorCoverage) return null;
    return 'The live fit judged the scan complete while only '
        '${formatRatio01(c.covered)} of the stored cells hold data — the '
        'verdict stands; the shares above are the measurement.';
  }

  static String _fmtAccuracy(double m) => m >= 10
      ? m.toStringAsFixed(0)
      : m.toStringAsFixed(m < 1 ? 2 : 1);

  // ── factories ─────────────────────────────────────────────────────────────

  /// Build the report for a finished scan. Never throws: unparsable or
  /// missing diagnostics degrade to a geometry-only report.
  factory CaptureReport.fromScan(Scan scan) {
    Map<String, dynamic>? diag;
    final raw = scan.diagnosticsJson;
    if (raw != null) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) diag = Map<String, dynamic>.from(decoded);
      } catch (_) {
        diag = null; // corrupt diagnostics still render a report
      }
    }
    final base = CaptureReport.fromJson(diag ?? const {});
    final m = scan.mesh;
    final cloud = scan.pointCloud;
    // Room-accuracy measurements run over the CURRENT mesh and planes —
    // exactly what the straightened scan ships. Not computable (null) when
    // there is no geometry or no plane to measure against.
    final room = !m.isEmpty && scan.planes.isNotEmpty
        ? measureRoom(m, scan.planes, gravityAligned: scan.gravityAligned)
        : null;
    // Vector-object rows (flag ON only): one row per fitted object, plus the
    // summary line. When the scan was straightened, each object's residual
    // is RE-MEASURED against the same plane on the straightened mesh — the
    // objects and that mesh agree by construction (owner decision D4), so
    // the number shows what snapping did to the fit.
    final wasStraightened = _isStraightened(scan);
    final objects = scan.primitives ?? const <PrimitiveObject>[];
    List<double?>? rmsAfter;
    if (objects.isNotEmpty && wasStraightened && !m.isEmpty) {
      rmsAfter = [
        for (final o in objects)
          _remeasureObjectRmsMm(m, o, scan.gravityAligned),
      ];
    }
    final vectorRows = [
      for (var i = 0; i < objects.length; i++)
        VectorObjectRow(
          cls: objects[i].cls,
          provisional: objects[i].provisional,
          inliers: objects[i].inlierCount,
          extentCovered: objects[i].extentCovered,
          rmsMmAsScanned: objects[i].rmsMm,
          rmsMmAfterStraightening:
              rmsAfter != null && i < rmsAfter.length ? rmsAfter[i] : null,
          standingMarker: planeStandingMarker(objects[i]),
        ),
    ];
    final loop = scan.loop;
    final loopClosed = loop != null && loop.closed;
    final trackingMs = base.session?.trackingMs;
    final depthMs = base.session?.depthMs;
    final depthUsable =
        trackingMs != null && trackingMs > 0 && depthMs != null && depthMs > 0
            ? depthMs / trackingMs
            : null;
    final metrics = _decodeMetrics(scan.processMetricsJson);
    return CaptureReport(
      quality: scan.quality,
      simulated: scan.id.startsWith('sim-'),
      preset: scan.preset ?? base.preset,
      camera: base.camera,
      session: base.session,
      frames: base.frames,
      depth: base.depth,
      pointCount: m.isEmpty ? null : m.vertexCount,
      pointCloudOrigin: scan.pointCloudOrigin,
      pointCloudCount:
          cloud != null && !cloud.isEmpty ? cloud.count : null,
      triangleCount: m.isEmpty ? null : m.triangleCount,
      planeCount: scan.planes.length,
      keyframeCount: base.keyframeCount,
      dimensionsMeters: !m.isEmpty
          ? m.dimensions()
          : (cloud != null && !cloud.isEmpty ? cloud.dimensions() : null),
      approximateDimensions: scan.quality != CaptureQuality.lidar,
      geoAccuracyMeters: scan.geo?.horizontalAccuracy,
      voxelFill: base.voxelFill,
      voxelCapReached: base.voxelCapReached,
      roomMeasurements: room,
      vectorRows: vectorRows,
      vectorSummary: vectorSummaryFor(objects),
      loopDriftMeters: loopClosed ? loop.driftMeters : null,
      loopPathMeters: loopClosed ? loop.pathMeters : null,
      calibration: scan.calibration,
      scaleFit:
          scan.spans.isEmpty ? null : ScaleFit.fromSpans(scan.spans),
      loopSeam: scan.loopPoses == null
          ? null
          : LoopSeamMeasurement.fromPoses(scan.loopPoses!),
      depthAvailability: depthUsable,
      liveFitActive: metrics['liveVectorize'] == true,
      liveFitEnoughSeconds: _int(metrics['liveFitEnoughSeconds']),
      colourNeutralised: metrics['colourNeutralised'] == true,
      colourCbOffset: _double(metrics['colourCbOffset']),
      colourCrOffset: _double(metrics['colourCrOffset']),
      coverageShares: CoverageShares.fromMetrics(metrics),
      recommendations: recommendationsFor(
        session: base.session,
        frames: base.frames,
        meshPresent: !m.isEmpty,
        voxelCapReached: base.voxelCapReached ?? false,
        roomMeasurements: room,
        loop: loop,
        calibration: scan.calibration,
      ),
    );
  }

  /// Parse ONLY the diagnostics JSON object (the `diagnostics` entry the
  /// native side reported at finish). Every field is optional; wrong-typed
  /// values become null instead of throwing.
  factory CaptureReport.fromJson(Map<String, dynamic> j) => CaptureReport(
        quality: CaptureQuality.unknown,
        preset: ScanPreset.fromDiagnostics(j),
        camera: CaptureCameraInfo.fromJson(_map(j['cameraConfig'])),
        session: CaptureSessionStats.fromJson(_map(j['sessionStats'])),
        frames: CaptureFrameCounters.fromJson(_map(j['counters'])),
        depth: CaptureDepthStats.fromJson(_map(j['depthStats'])),
        voxelFill: _voxelFillFrom(j),
        voxelCapReached: _bool(j['voxelCapReached']),
      );

  static Map<String, dynamic>? _map(Object? v) =>
      v is Map ? Map<String, dynamic>.from(v) : null;

  /// Decode the Dart-side process metrics JSON (the keys [ScanProcessor]
  /// and the capture screen write) tolerantly — corrupt or absent reads as
  /// an empty map, never throws.
  static Map<String, dynamic> _decodeMetrics(String? raw) {
    if (raw == null) return const {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (_) {
      // Corrupt metrics degrade to absent.
    }
    return const {};
  }

  static int? _int(Object? v) => v is num ? v.toInt() : null;

  static double? _double(Object? v) => v is num ? v.toDouble() : null;

  static bool? _bool(Object? v) => v is bool ? v : null;

  /// Voxel-grid fill (0..1) from the diagnostics' `voxels` count and
  /// `settings.voxelCap`, when both are present and the cap is positive.
  /// Anything missing or mistyped → null; never throws.
  static double? _voxelFillFrom(Map<String, dynamic> j) {
    final voxels = _int(j['voxels']);
    final cap = _map(j['settings'])?['voxelCap'];
    final capValue = _int(cap);
    if (voxels == null || capValue == null || capValue <= 0) return null;
    return (voxels / capValue).clamp(0.0, 1.0);
  }

  // ── recommendations ───────────────────────────────────────────────────────

  /// Pure function: advice derived strictly from measured values. Each rule
  /// fires exactly when its trigger is present in the data — no scores, no
  /// invented percentages. The new accuracy rules (loop drift, floor tilt,
  /// off-square corner, unchecked scale) fire only from measured room
  /// values; the all-clear fallback names what was actually checked.
  static List<String> recommendationsFor({
    required CaptureSessionStats? session,
    required CaptureFrameCounters? frames,
    required bool meshPresent,
    bool voxelCapReached = false,
    RoomMeasurements? roomMeasurements,
    ScanLoopInfo? loop,
    ScanCalibration? calibration,
  }) {
    final out = <String>[];

    if (voxelCapReached) {
      out.add(voxelCapRecommendation);
    }

    final lost = session?.trackingLostTransitions ?? 0;
    if (lost > 0) {
      out.add(
        'Tracking was lost $lost ${lost == 1 ? 'time' : 'times'} — move more '
        'slowly and keep textured surfaces in view.',
      );
    }

    final trackingMs = session?.trackingMs;
    final depthMs = session?.depthMs;
    if (trackingMs != null && trackingMs > 0 && depthMs != null) {
      final fraction = depthMs / trackingMs;
      if (fraction < 0.5) {
        out.add(
          'Depth was available for only ${(fraction * 100).round()}% of the '
          'tracked time — scan surfaces more slowly and from closer.',
        );
      }
    }

    final dropped =
        (frames?.droppedQueueFull ?? 0) + (frames?.droppedNoBuffer ?? 0);
    if (dropped > 0) {
      out.add(
        'The device dropped $dropped frames; a smaller Room/Object choice or '
        'slower movement helps.',
      );
    }

    final failed = frames?.failedFrames ?? 0;
    if (failed > 0) {
      out.add(
        '$failed ${failed == 1 ? 'frame' : 'frames'} failed to integrate — '
        'areas that look hollow were not fused.',
      );
    }

    if (!meshPresent) {
      out.add(
        'The scan produced no surface — capture again, moving slowly with '
        'surfaces in view.',
      );
    }

    // ── accuracy triggers, each tied to one measured value ─────────────────
    if (loop != null && loop.closed && loop.driftMeters > 0.10) {
      out.add(loopDriftRecommendation(loop.driftMeters));
    }
    final floorTilt = roomMeasurements?.floorTiltDeg;
    if (floorTilt != null && floorTilt > 2) {
      out.add(floorTiltRecommendation(floorTilt));
    }
    final angleErrors = roomMeasurements?.rightAngleErrorsDeg ?? const [];
    if (angleErrors.isNotEmpty) {
      var worst = 0.0;
      for (final e in angleErrors) {
        if (e > worst) worst = e;
      }
      if (worst > 5) out.add(rightAngleRecommendation(worst));
    }
    if (calibration == null && meshPresent) {
      out.add(scaleNotCheckedMessage);
    }

    if (out.isNotEmpty) return out;
    // The honest fallback: a calm all-clear only where something was actually
    // measured — never a blanket "no issues" over an unmeasured session.
    return <String>[
      session == null ? noSessionStatsMessage : noProblemsMessage,
    ];
  }

  // ── accuracy wording (shared by the Report tab, the PDF and the tests) ────

  /// Loop closure: the seam offset in context of the walk length.
  static String loopDriftRecommendation(double driftMeters) =>
      'The scan’s ends were ${(driftMeters * 100).round()} cm apart after a '
      'full loop — walls near the start/end seam may be doubled.';

  /// A floor recorded measurably off level.
  static String floorTiltRecommendation(double tiltDeg) =>
      'The floor plane is ${tiltDeg.toStringAsFixed(1)}° off level — check '
      'that the scan is upright.';

  /// A wall corner measurably off square.
  static String rightAngleRecommendation(double errorDeg) =>
      'One wall corner is ${errorDeg.toStringAsFixed(1)}° off square.';

  /// "Returned to start: ends were X cm apart after Y m walked." for a closed
  /// loop, or the honest no-check line for an open scan.
  String get loopSummary => loopDriftMeters == null
      ? noLoopCheckMessage
      : 'Returned to start: ends were ${(loopDriftMeters! * 100).toStringAsFixed(0)} cm '
          'apart after ${(loopPathMeters ?? 0).toStringAsFixed(1)} m walked.';

  /// The scale status: the real measured error from the calibration record,
  /// or the explicit "not checked" line — never an invented number.
  String get scaleStatus {
    final c = calibration;
    if (c == null) return scaleNotCheckedMessage;
    final ref = c.referenceMeters;
    final meas = c.measuredMeters;
    final errPct = ref > 0 && meas > 0
        ? (meas / ref - 1) * 100
        : (c.factor > 0 ? (1 / c.factor - 1) * 100 : 0.0);
    final sign = errPct >= 0 ? '+' : '';
    return 'Scale checked against your reference: '
        'measured error $sign${errPct.toStringAsFixed(1)}% (corrected)';
  }

  /// The accuracy-check verdict (plan I03): when fewer than two check spans
  /// were withheld from the fit, the report states the accuracy is NOT
  /// checked — never a number off a single withheld span. With two or more,
  /// it reports how many were withheld and the RMS of their differences.
  String get accuracyVerdict {
    final fit = scaleFit;
    if (fit == null || !fit.checked) return accuracyNotCheckedMessage;
    return 'Checked with ${fit.checks.length} withheld spans: '
        'RMS ${(fit.rmsMeters! * 100).toStringAsFixed(1)} cm.';
  }

  /// "+0.012" / "-0.030" — a signed difference in metres, three decimals,
  /// explicit sign (the plan asks for the signed check difference).
  static String _signed3(double v) =>
      '${v >= 0 ? '+' : ''}${v.toStringAsFixed(3)}';

  /// The span/seam rows for the Accuracy section — the SAME rows the Report
  /// tab shows (and the PDF prints once wired, like every other Accuracy
  /// row). Per span: role, tape length, scan length, and for withheld check
  /// spans the signed difference and the relative difference in percent;
  /// then the verdict row ([accuracyVerdict]). Scans with no spans produce
  /// exactly one honest "not checked" row, so old scans change nothing
  /// except that one line. No accuracy is claimed beyond these numbers.
  List<(String, String)> get accuracySpanRows {
    final fit = scaleFit;
    final rows = <(String, String)>[];
    if (fit == null) {
      rows.add(('Accuracy check', accuracyNotCheckedMessage));
      return rows;
    }
    if (fit.controlCount > 0) {
      final fitRow = (
        'Scale fit',
        '×${fit.factor.toStringAsFixed(4)} from ${fit.controlCount} '
            'control ${fit.controlCount == 1 ? 'span' : 'spans'}',
      );
      rows.add(fitRow);
    }
    // Every span shows its role, its tape length and its scan length; the
    // difference is each span's residual under the fitted scale (±0.000 for
    // a single control span — it defines the fit).
    for (final s in fit.all) {
      final role = s.span.role == SpanRole.control
          ? 'Control span'
          : 'Check span (withheld)';
      final label = s.span.label == null ? '' : ' (${s.span.label})';
      final row = (
        role,
        'tape ${s.span.tapeMeters.toStringAsFixed(3)} m · '
            'scan ${s.span.scanMeters.toStringAsFixed(3)} m · '
            'diff ${_signed3(s.differenceMeters)} m '
            '(${_signed3(s.relativePercent)}%)$label',
      );
      rows.add(row);
    }
    rows.add(('Accuracy check', accuracyVerdict));
    return rows;
  }

  /// The loop-seam line for the report: the gap with its method stated, or
  /// null when no seam was measurable from stored data (the usual case —
  /// no build stores poses yet; see [Scan.loopPoses]).
  String? get loopSeamSummary => loopSeam?.summary;

  /// "Walls flat within X mm RMS (N planes, M points)" — the worst per-plane
  /// RMS residual across all measured structural planes, with the plane and
  /// inlier counts. Null when no plane was measurable.
  String? get wallFlatnessSummary {
    final m = roomMeasurements;
    if (m == null || m.planes.isEmpty) return null;
    var worst = 0.0;
    var points = 0;
    for (final p in m.planes) {
      points += p.inliers;
      if (p.rmsResidualMeters > worst) worst = p.rmsResidualMeters;
    }
    return 'Walls flat within ${(worst * 1000).toStringAsFixed(1)} mm RMS '
        '(${m.planes.length} planes, ${CaptureReport.formatCount(points)} points)';
  }

  /// "worst X° over N corner pairs", or "no near-square corner pairs found"
  /// when no vertical pair landed within the squareness tolerance. Null when
  /// rooms were not measured at all.
  String? get rightAngleSummary {
    final m = roomMeasurements;
    if (m == null) return null;
    final errs = m.rightAngleErrorsDeg;
    if (errs.isEmpty) return 'no near-square corner pairs found';
    var worst = 0.0;
    for (final e in errs) {
      if (e > worst) worst = e;
    }
    return 'worst ${worst.toStringAsFixed(1)}° over ${errs.length} '
        '${errs.length == 1 ? 'corner pair' : 'corner pairs'}';
  }

  /// One entry per opposing wall pair: "2.00 m ± 9 mm" — the plane-to-plane
  /// distance with the fit uncertainty of the two planes it came from.
  List<String> get wallSpanSummaries => [
        for (final s in roomMeasurements?.wallToWall ?? const <WallSpan>[])
          '${s.meters.toStringAsFixed(2)} m ± '
              '${(s.fitUncertaintyMeters * 1000).toStringAsFixed(0)} mm',
      ];

  // ── formatting (shared by the Report tab and its tests) ───────────────────

  /// "—" is the single honest stand-in for "not measured".
  static const String unavailable = '—';

  /// Milliseconds → "1:05" clock time (session duration).
  static String formatClock(int? ms) {
    if (ms == null) return unavailable;
    final totalSeconds = (ms / 1000).round();
    final m = totalSeconds ~/ 60;
    final s = totalSeconds % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  /// Milliseconds → seconds ("12.3 s"), falling back to raw ms under 1 s.
  static String formatSeconds(int? ms) {
    if (ms == null) return unavailable;
    if (ms < 1000) return '$ms ms';
    return '${(ms / 1000).toStringAsFixed(1)} s';
  }

  /// Thousands separators: 1234567 → "1,234,567".
  static String formatCount(int? n) {
    if (n == null) return unavailable;
    final digits = n.abs().toString();
    final buf = StringBuffer();
    for (var i = 0; i < digits.length; i++) {
      buf.write(digits[i]);
      final remaining = digits.length - i - 1;
      if (remaining > 0 && remaining % 3 == 0) buf.write(',');
    }
    return n < 0 ? '-$buf' : buf.toString();
  }

  /// Metres → two decimals ("2.50 m").
  static String formatMeters(double? m) =>
      m == null ? unavailable : '${m.toStringAsFixed(2)} m';

  /// X/Y/Z metres → "1.00 × 2.00 × 3.00 m".
  static String formatDimensions(Vector3? d) => d == null
      ? unavailable
      : '${d.x.toStringAsFixed(2)} × '
          '${d.y.toStringAsFixed(2)} × '
          '${d.z.toStringAsFixed(2)} m';

  /// A 0..1 ratio → whole percent ("82%"); null → "—".
  static String formatRatio01(double? ratio) =>
      ratio == null ? unavailable : '${(ratio * 100).round()}%';

  /// Degrees → one decimal + "°" ("2.0°"); null → "—".
  static String formatDegrees(double? deg) =>
      deg == null ? unavailable : '${deg.toStringAsFixed(1)}°';
}

/// The camera configuration the native side reported applying at start.
class CaptureCameraInfo {
  const CaptureCameraInfo({
    this.cameraId,
    this.cpuWidth,
    this.cpuHeight,
  });

  final String? cameraId;
  final int? cpuWidth;
  final int? cpuHeight;

  /// Null when the section is absent from the diagnostics (old files), so
  /// the UI can show "—" instead of an empty shell.
  static CaptureCameraInfo? fromJson(Map<String, dynamic>? j) => j == null
      ? null
      : CaptureCameraInfo(
          cameraId: j['cameraId'] is String
              ? j['cameraId'] as String
              : CaptureReport._int(j['cameraId'])?.toString(),
          cpuWidth: CaptureReport._int(j['cpuWidth']),
          cpuHeight: CaptureReport._int(j['cpuHeight']),
        );

  /// "640×480 · camera 0", with whatever parts are actually known.
  String? get summary {
    final parts = <String>[
      if (cpuWidth != null && cpuHeight != null) '$cpuWidth×$cpuHeight',
      if (cameraId != null) 'camera $cameraId',
    ];
    return parts.isEmpty ? null : parts.join(' · ');
  }
}

/// Wall-clock session timings reported by the native capture pipeline.
/// Null fields mean the build did not report them — never guess a zero.
class CaptureSessionStats {
  const CaptureSessionStats({
    this.durationMs,
    this.trackingMs,
    this.trackingLostTransitions,
    this.depthMs,
    this.freshDepthFrames,
  });

  /// Null when the section is absent from the diagnostics (old files).
  static CaptureSessionStats? fromJson(Map<String, dynamic>? j) => j == null
      ? null
      : CaptureSessionStats(
          durationMs: CaptureReport._int(j['durationMs']),
          trackingMs: CaptureReport._int(j['trackingMs']),
          trackingLostTransitions:
              CaptureReport._int(j['trackingLostTransitions']),
          depthMs: CaptureReport._int(j['depthMs']),
          freshDepthFrames: CaptureReport._int(j['freshDepthFrames']),
        );

  final int? durationMs;
  final int? trackingMs;
  final int? trackingLostTransitions;
  final int? depthMs;
  final int? freshDepthFrames;
}

/// Per-frame counters from the native pipeline ([ScanFusion]'s snapshot).
class CaptureFrameCounters {
  const CaptureFrameCounters({
    this.acquired,
    this.fresh,
    this.submitted,
    this.integrated,
    this.droppedQueueFull,
    this.droppedNoBuffer,
    this.failedFrames,
  });

  /// Null when the section is absent from the diagnostics (old files).
  static CaptureFrameCounters? fromJson(Map<String, dynamic>? j) => j == null
      ? null
      : CaptureFrameCounters(
          acquired: CaptureReport._int(j['acquired']),
          fresh: CaptureReport._int(j['fresh']),
          submitted: CaptureReport._int(j['submitted']),
          integrated: CaptureReport._int(j['integrated']),
          droppedQueueFull: CaptureReport._int(j['droppedQueueFull']),
          droppedNoBuffer: CaptureReport._int(j['droppedNoBuffer']),
          failedFrames: CaptureReport._int(j['failedFrames']),
        );

  final int? acquired;
  final int? fresh;
  final int? submitted;
  final int? integrated;
  final int? droppedQueueFull;
  final int? droppedNoBuffer;
  final int? failedFrames;
}

/// Depth statistics accumulated over integrated frames.
class CaptureDepthStats {
  const CaptureDepthStats({
    this.meanDepthMeters,
    this.maxDepthMeters,
    this.confidenceGated,
    this.framesNoConfidence,
  });

  /// Null when the section is absent from the diagnostics (old files).
  static CaptureDepthStats? fromJson(Map<String, dynamic>? j) => j == null
      ? null
      : CaptureDepthStats(
          meanDepthMeters: CaptureReport._double(j['meanDepthMeters']),
          maxDepthMeters: CaptureReport._double(j['maxDepthMeters']),
          confidenceGated: CaptureReport._int(j['confidenceGated']),
          framesNoConfidence: CaptureReport._int(j['framesNoConfidence']),
        );

  final double? meanDepthMeters;
  final double? maxDepthMeters;
  final int? confidenceGated;
  final int? framesNoConfidence;
}

// ── vector objects (Phase 1 plane fits) ──────────────────────────────────────

/// One fitted vector object's Accuracy-section row — the SAME object the
/// Report tab and the PDF render, so the two cannot drift apart.
class VectorObjectRow {
  const VectorObjectRow({
    required this.cls,
    required this.provisional,
    required this.inliers,
    required this.extentCovered,
    required this.rmsMmAsScanned,
    this.rmsMmAfterStraightening,
    this.standingMarker,
  });

  /// Semantic class of the object.
  final VectorClass cls;

  /// True when the fit is provisional (not authoritative yet) — labelled
  /// provisional in every surface that shows it.
  final bool provisional;

  /// Mesh vertices assigned to this plane by the fitter.
  final int inliers;

  /// 0..1 share of the outline's bounding rectangle that has inliers.
  final double extentCovered;

  /// RMS signed-distance residual of the fit, millimetres ("fit residual").
  final double rmsMmAsScanned;

  /// The same plane's residual re-measured on the STRAIGHTENED mesh, when
  /// the scan was straightened; null otherwise. The objects and that mesh
  /// agree by construction (owner decision D4), so this is what snapping
  /// did to the fit — reported as a measurement, never as "accuracy".
  final double? rmsMmAfterStraightening;

  /// "doubtful — <reason>" when the object's recorded support is thin, null
  /// when there is nothing to flag (firm object, or a provisional one — the
  /// live refits carry no standing). Derived at display time from the
  /// object's own facts; never persisted.
  final String? standingMarker;

  /// The row label ("Vector plane: Wall") — one row per object.
  String get label => 'Vector plane: ${vectorClassLabel(cls)}';

  /// The row value: state, then the standing marker when the object stands
  /// doubtful, then inliers, extent covered and the honest fit residual
  /// "as scanned" and — when present — after straightening.
  String get value {
    final state = provisional ? 'provisional' : 'final';
    final marker = standingMarker;
    var text = '$state · '
        '${marker == null ? '' : '$marker · '}'
        '${CaptureReport.formatCount(inliers)} inliers · '
        '${(extentCovered.clamp(0.0, 1.0) * 100).round()}% extent · '
        'fit residual ${rmsMmAsScanned.toStringAsFixed(1)} mm as scanned';
    final after = rmsMmAfterStraightening;
    if (after != null) {
      text += ', ${after.toStringAsFixed(1)} mm after straightening';
    }
    return text;
  }
}

/// The summary line: "N vector objects (planes): G ground, W walls, C
/// ceilings, S sheet-pile candidates, U unclassified" — road-tagged planes
/// add "R road" between ground and walls when present. A class whose
/// objects do not ALL stand firm appends its split — "15 walls (6 firm,
/// 9 doubtful)" — because one bare number would overstate what was
/// measured; provisional live objects count as "provisional", never graded.
/// Null for an empty list.
String? vectorSummaryFor(List<PrimitiveObject> objects) {
  if (objects.isEmpty) return null;
  final tallies = <VectorClass, _StandingTally>{};
  for (final o in objects) {
    tallies.putIfAbsent(o.cls, _StandingTally.new).add(o);
  }
  String classCount(int n, String label, _StandingTally? tally) =>
      '$n $label${tally?.splitSuffix ?? ''}';
  final counts = [
    classCount(
      tallies[VectorClass.ground]?.total ?? 0,
      'ground',
      tallies[VectorClass.ground],
    ),
    if (tallies[VectorClass.road] != null)
      classCount(
        tallies[VectorClass.road]!.total,
        'road',
        tallies[VectorClass.road],
      ),
    classCount(
      tallies[VectorClass.wall]?.total ?? 0,
      'walls',
      tallies[VectorClass.wall],
    ),
    if (tallies[VectorClass.ceiling] != null)
      classCount(
        tallies[VectorClass.ceiling]!.total,
        'ceilings',
        tallies[VectorClass.ceiling],
      ),
    classCount(
      tallies[VectorClass.sheetPile]?.total ?? 0,
      'sheet-pile candidates',
      tallies[VectorClass.sheetPile],
    ),
    classCount(
      tallies[VectorClass.unclassifiedPlane]?.total ?? 0,
      'unclassified',
      tallies[VectorClass.unclassifiedPlane],
    ),
  ];
  return '${objects.length} vector objects (planes): ${counts.join(', ')}';
}

/// Per-class firm/doubtful/provisional tally behind the summary line's
/// split suffix.
class _StandingTally {
  int total = 0;
  int firm = 0;
  int doubtful = 0;
  int provisional = 0;

  void add(PrimitiveObject o) {
    total++;
    switch (planeStanding(o)) {
      case PlaneStanding.firm:
        firm++;
      case PlaneStanding.doubtful:
        doubtful++;
      case null:
        provisional++;
    }
  }

  /// " (6 firm, 9 doubtful)" — shown whenever the class is not all-firm,
  /// because a bare count would overstate the measurement. All-firm classes
  /// keep the bare count (nothing to flag).
  String get splitSuffix {
    if (firm == total) return '';
    final parts = [
      if (firm > 0) '$firm firm',
      if (doubtful > 0) '$doubtful doubtful',
      if (provisional > 0) '$provisional provisional',
    ];
    return parts.isEmpty ? '' : ' (${parts.join(', ')})';
  }
}

/// Was the scan straightened? The straighten record lives in the scan's
/// processMetricsJson (see straighten.dart); absent or corrupt → false.
bool _isStraightened(Scan scan) {
  final raw = scan.processMetricsJson;
  if (raw == null) return false;
  try {
    final decoded = jsonDecode(raw);
    return decoded is Map && decoded[straightenedKey] == true;
  } catch (_) {
    return false;
  }
}

/// Re-measure [o]'s RMS residual (millimetres) on [mesh]: the vertices
/// within `measureRoom`'s inlier band of the object's plane AND inside its
/// outline footprint, exactly the same rule the room measurement uses. Null
/// when the object's plane is degenerate or no vertex qualifies. Deterministic.
double? _remeasureObjectRmsMm(MeshData mesh, PrimitiveObject o, bool gravity) {
  final planes = scanPlanesFromObjects([o]);
  if (planes.isEmpty || mesh.isEmpty) return null;
  final r = measureRoom(mesh, planes, gravityAligned: gravity);
  return r.planes.isEmpty ? null : r.planes.first.rmsResidualMeters * 1000.0;
}

/// The absolute-coverage shares (I04) a capture session measured over its
/// stored cells, stored under the process metrics' named `coverage` key and
/// surfaced by the Report tab and the bundle's report.json. Parsing is
/// tolerant: an absent, mistyped or partial key reads as null shares — an
/// old report (or a corrupt one) loads exactly as before, never throws.
class CoverageShares {
  const CoverageShares({
    required this.covered,
    required this.wellObserved,
    required this.stale,
    required this.floorGoal,
    required this.ceilingGoal,
  });

  /// Cells with at least one observation, over the stored cells (0..1).
  final double covered;

  /// Cells observed in at least two delivered batches, over the stored
  /// cells (0..1).
  final double wellObserved;

  /// Cells currently stale (tracking lost since, or long unrefreshed), over
  /// the stored cells (0..1).
  final double stale;

  /// Floor layer seen over its footprint extent (0..1); same for the
  /// ceiling layer (see [CoverageSummary]).
  final double floorGoal;
  final double ceilingGoal;

  /// Parse the metrics map's `coverage` entry: {"covered": 0..1,
  /// "wellObserved": 0..1, "stale": 0..1, "floorGoal": 0..1,
  /// "ceilingGoal": 0..1}. All five numbers must be present and numeric — a
  /// partial record is not a measurement, so it reads as absent rather than
  /// half-claimed.
  static CoverageShares? fromMetrics(Map<String, dynamic> metrics) =>
      fromJson(metrics['coverage']);

  static CoverageShares? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final covered = _share(raw['covered']);
    final wellObserved = _share(raw['wellObserved']);
    final stale = _share(raw['stale']);
    final floorGoal = _share(raw['floorGoal']);
    final ceilingGoal = _share(raw['ceilingGoal']);
    if (covered == null ||
        wellObserved == null ||
        stale == null ||
        floorGoal == null ||
        ceilingGoal == null) {
      return null;
    }
    return CoverageShares(
      covered: covered,
      wellObserved: wellObserved,
      stale: stale,
      floorGoal: floorGoal,
      ceilingGoal: ceilingGoal,
    );
  }

  /// One share: a finite num clamped into 0..1; anything else → null.
  static double? _share(Object? v) {
    if (v is! num) return null;
    final d = v.toDouble();
    if (d.isNaN || d.isInfinite) return null;
    return d.clamp(0.0, 1.0).toDouble();
  }

  /// The bundle's report.json shape — the named `coverage` key verbatim.
  Map<String, double> toJson() => {
        'covered': covered,
        'wellObserved': wellObserved,
        'stale': stale,
        'floorGoal': floorGoal,
        'ceilingGoal': ceilingGoal,
      };
}
