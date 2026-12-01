import 'dart:convert';

/// Models for the on-device fusion self-test (`ScanFusionSelfTest.kt`).
///
/// The self-test runs the REAL TSDF fusion + Surface-Nets + codec pipeline
/// against a synthetic analytic cube (no ARCore involved) and reports
/// per-stage error against ground truth. On the channel it travels as two
/// JSON blobs — one staged report, one device capability check — so this
/// file owns the parsing and the UI stays declarative.

/// One staged check inside a [SelfTestReport]: what was measured, the error
/// in millimetres, and whether it met its gate.
class SelfTestStage {
  const SelfTestStage({
    required this.name,
    required this.rmsMm,
    required this.maxMm,
    required this.pass,
    required this.detail,
  });

  factory SelfTestStage.fromJson(Map<String, dynamic> j) => SelfTestStage(
        name: j['name'] as String? ?? '?',
        rmsMm: (j['rmsMm'] as num?)?.toDouble() ?? -1,
        maxMm: (j['maxMm'] as num?)?.toDouble() ?? -1,
        pass: j['pass'] as bool? ?? false,
        detail: j['detail'] as String? ?? '',
      );

  final String name;
  final double rmsMm;
  final double maxMm;
  final bool pass;
  final String detail;
}

/// Full staged report. [passed] is the AND of all stage gates.
class SelfTestReport {
  const SelfTestReport({
    required this.passed,
    required this.voxelMm,
    required this.vertices,
    required this.triangles,
    required this.stages,
  });

  factory SelfTestReport.fromJson(String json) {
    final j = jsonDecode(json) as Map<String, dynamic>;
    return SelfTestReport(
      passed: j['passed'] as bool? ?? false,
      voxelMm: (j['voxelMm'] as num?)?.toDouble() ?? 0,
      vertices: (j['vertices'] as num?)?.toInt() ?? 0,
      triangles: (j['triangles'] as num?)?.toInt() ?? 0,
      stages: [
        for (final s in (j['stages'] as List? ?? const []))
          SelfTestStage.fromJson((s as Map).cast<String, dynamic>()),
      ],
    );
  }

  final bool passed;
  final double voxelMm;
  final int vertices;
  final int triangles;
  final List<SelfTestStage> stages;
}

/// On-device capability checks shown next to the fusion stages, so a red
/// stage can be read as "fusion broken" vs "device never could".
class DeviceDiagnostics {
  const DeviceDiagnostics({
    this.model = 'unknown',
    this.android = 'unknown',
    this.arcoreSupported = false,
    this.depthModeSupported = false,
  });

  factory DeviceDiagnostics.fromJson(Map<String, dynamic> j) => DeviceDiagnostics(
        model: j['model'] as String? ?? 'unknown',
        android: j['android'] as String? ?? 'unknown',
        arcoreSupported: j['arcoreSupported'] as bool? ?? false,
        depthModeSupported: j['depthModeSupported'] as bool? ?? false,
      );

  final String model;
  final String android;
  final bool arcoreSupported;
  final bool depthModeSupported;
}

/// What the `runSelfTest` channel call resolves to. [error] is null when the
/// pipeline actually ran; otherwise it says why it couldn't (non-Android
/// build, ARCore unavailable, engine threw).
class SelfTestOutcome {
  const SelfTestOutcome({this.report, this.device, this.durationMs = 0, this.error});

  final SelfTestReport? report;
  final DeviceDiagnostics? device;
  final int durationMs;
  final String? error;

  bool get ran => error == null;
}
