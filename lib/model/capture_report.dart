import 'dart:convert';

import 'package:vector_math/vector_math_64.dart' show Vector3;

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
    this.triangleCount,
    this.planeCount,
    this.keyframeCount,
    this.dimensionsMeters,
    this.approximateDimensions = true,
    this.geoAccuracyMeters,
    this.voxelFill,
    this.voxelCapReached,
    this.recommendations = const <String>[],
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

  /// Actionable advice derived from the measured facts — never invented
  /// scores. Exactly one of: at least one triggered recommendation, or the
  /// single all-clear line [allClearMessage].
  final List<String> recommendations;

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

  /// The measured voxel-grid fill as a percentage ("82%"), or null when the
  /// diagnostics carried no voxel count + cap pair.
  String? get voxelFillSummary =>
      voxelFill == null ? null : formatRatio01(voxelFill);

  /// "GPS · ±N m" for a geotagged scan, "No geotag" otherwise.
  String get geoSummary => geoAccuracyMeters == null
      ? 'No geotag'
      : 'GPS · ±${_fmtAccuracy(geoAccuracyMeters!)} m';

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
    return CaptureReport(
      quality: scan.quality,
      simulated: scan.id.startsWith('sim-'),
      preset: scan.preset ?? base.preset,
      camera: base.camera,
      session: base.session,
      frames: base.frames,
      depth: base.depth,
      pointCount: m.isEmpty ? null : m.vertexCount,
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
      recommendations: recommendationsFor(
        session: base.session,
        frames: base.frames,
        meshPresent: !m.isEmpty,
        voxelCapReached: base.voxelCapReached ?? false,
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
  /// invented percentages.
  static List<String> recommendationsFor({
    required CaptureSessionStats? session,
    required CaptureFrameCounters? frames,
    required bool meshPresent,
    bool voxelCapReached = false,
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

    return out.isEmpty ? <String>[allClearMessage] : out;
  }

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
