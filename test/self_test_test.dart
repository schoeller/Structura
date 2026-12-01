import 'package:flutter_test/flutter_test.dart';
import 'package:structura/capture/self_test.dart';

/// Guards the self-test wire format — the JSON `ScanFusionSelfTest.kt` emits
/// must parse into what the diagnostics screen renders. If these drift, the
/// screen goes blank or shows the wrong verdict, which is exactly the
/// "unusable, unknown why" failure mode the self-test exists to prevent.
void main() {
  // Same shape the Kotlin Report.toJson() emits (including integer-looking
  // numbers, which org.json / dart:convert hand back as ints).
  const passedJson = '{"passed":true,"voxelMm":5,"vertices":1234,"triangles":2200,'
      '"stages":['
      '{"name":"orbit-pose","rmsMm":0.0,"maxMm":0.0,"pass":true,"detail":"camera pose placement error"},'
      '{"name":"mesh-extraction","rmsMm":5.2,"maxMm":7.5,"pass":true,"detail":"1234 verts vs analytic cube"}'
      ']}';
  const failedJson = '{"passed":false,"voxelMm":5,"vertices":0,"triangles":0,'
      '"stages":[{"name":"fusion-integration","rmsMm":0,"maxMm":0,"pass":false,'
      '"detail":"no mesh extracted"}]}';

  test('report parses stages, verdict, and integer/num fields', () {
    final r = SelfTestReport.fromJson(passedJson);
    expect(r.passed, true);
    expect(r.voxelMm, 5.0);
    expect(r.vertices, 1234);
    expect(r.triangles, 2200);
    expect(r.stages, hasLength(2));
    expect(r.stages.first.name, 'orbit-pose');
    expect(r.stages.last.rmsMm, 5.2);
    expect(r.stages.every((s) => s.pass), true);
  });

  test('failed report keeps the failing stage readable', () {
    final r = SelfTestReport.fromJson(failedJson);
    expect(r.passed, false);
    expect(r.stages.single.pass, false);
    expect(r.stages.single.name, 'fusion-integration');
  });

  test('missing fields degrade to safe defaults, not throws', () {
    final r = SelfTestReport.fromJson('{"passed":true,"stages":[]}');
    expect(r.passed, true);
    expect(r.stages, isEmpty);
    final s = SelfTestStage.fromJson(const {});
    expect(s.name, '?');
    expect(s.pass, false);
  });

  test('device diagnostics parse with defaults for missing entries', () {
    final d = DeviceDiagnostics.fromJson(const {
      'model': 'Google Pixel 7a',
      'android': 'Android 17 (API 37)',
      'arcoreSupported': true,
      'depthModeSupported': true,
    });
    expect(d.model, 'Google Pixel 7a');
    expect(d.arcoreSupported, true);
    expect(d.depthModeSupported, true);

    final empty = DeviceDiagnostics.fromJson(const {});
    expect(empty.model, 'unknown');
    expect(empty.arcoreSupported, false);
  });

  test('outcome error state is distinct from a ran report', () {
    const err = SelfTestOutcome(error: 'Self-test needs the Android capture build.');
    expect(err.ran, false);
    expect(err.report, isNull);

    const ok = SelfTestOutcome(
      report: SelfTestReport(passed: true, voxelMm: 5, vertices: 1, triangles: 1, stages: []),
      device: DeviceDiagnostics(),
      durationMs: 4200,
    );
    expect(ok.ran, true);
    expect(ok.durationMs, 4200);
  });
}
