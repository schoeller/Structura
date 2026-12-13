import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:archive/archive.dart' show ZipDecoder;
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/model/capture_report.dart';
import 'package:structura/model/scan.dart';
import 'package:structura/review/review_bundle.dart';
import 'package:structura/storage/scan_store.dart';

/// Minimum accuracy assurance (review plan I03): user-measured spans with a
/// role — CONTROL spans fit the scan's scale, CHECK spans are withheld from
/// the fit and only test it — plus the loop-seam measurement computed from
/// stored iPhone poses. Measurement only: nothing here changes geometry.
///
/// All expected values below are computed INDEPENDENTLY in the test from
/// hand-derived numbers, never from the code under test.
void main() {
  // The synthetic scan has a known +5% scale error: the scan measures only
  // 1/1.05 of the true length, so the correcting factor is exactly 1.05.
  //
  // Control spans (consistent, both give factor 1.05):
  //   f = Σ(tape·scan)/Σ(scan²) = (2.1·2.0 + 3.15·3.0)/(2.0² + 3.0²)
  //     = 13.65/13 = 1.05 exactly.
  // Check spans (withheld, carrying measurement noise):
  //   tape 2.000, scan 1.900 → predicted 1.05·1.900 = 1.995
  //     → diff +0.005 m, rel +0.25%.
  //   tape 4.000, scan 4.200 → predicted 1.05·4.200 = 4.410
  //     → diff −0.410 m, rel −10.25%.
  //   RMS = sqrt((0.005² + 0.410²)/2) metres.
  final control1 = MeasuredSpan(
    tapeMeters: 2.100,
    scanMeters: 2.000,
    role: SpanRole.control,
    createdAt: DateTime(2026, 12, 13, 9),
  );
  final control2 = MeasuredSpan(
    tapeMeters: 3.150,
    scanMeters: 3.000,
    role: SpanRole.control,
    createdAt: DateTime(2026, 12, 13, 9, 1),
  );
  final check1 = MeasuredSpan(
    tapeMeters: 2.000,
    scanMeters: 1.900,
    role: SpanRole.check,
    createdAt: DateTime(2026, 12, 13, 9, 2),
    label: 'door leaf',
  );
  final check2 = MeasuredSpan(
    tapeMeters: 4.000,
    scanMeters: 4.200,
    role: SpanRole.check,
    createdAt: DateTime(2026, 12, 13, 9, 3),
  );
  const expectedFactor = 1.05;
  final expectedDiffs = [0.005, -0.410]; // tape − fitted scan, hand-derived
  final expectedRelPct = [0.25, -10.25];
  final expectedRms = math.sqrt(
    (expectedDiffs[0] * expectedDiffs[0] +
            expectedDiffs[1] * expectedDiffs[1]) /
        2,
  );

  // A walk out and back along one line: poses at 0, 2 and (nearly) 0 m.
  // The seam gap is the distance between the closure position (0.12, 0, 0)
  // and the loop's first pose (0, 0, 0) → 0.12 m. Path = 2.0 + 1.88 = 3.88.
  final poses = [
    const LoopSeamPose(x: 0, y: 0, z: 0),
    const LoopSeamPose(x: 2, y: 0, z: 0),
    const LoopSeamPose(x: 0.12, y: 0, z: 0),
    // A non-normal pose (tracking degraded) is excluded.
    const LoopSeamPose(x: 0.5, y: 0, z: 0, trackingNormal: false),
  ];

  Scan scanWith(List<MeasuredSpan> spans, {List<LoopSeamPose>? poses}) {
    final mesh = MeshData(
      positions: Float32List.fromList([0, 0, 0, 1, 0, 0, 0, 1, 0]),
      indices: Uint32List.fromList([0, 1, 2]),
    );
    return Scan(
      id: 'spans-1',
      createdAt: DateTime(2026, 12, 13, 9),
      quality: CaptureQuality.depthFromMotion,
      mesh: mesh,
      spans: spans,
      loopPoses: poses,
    );
  }

  group('scale fit over control and check spans (I03)', () {
    test('control spans fit the known scale factor', () {
      final fit = ScaleFit.fromSpans([control1, control2, check1, check2]);
      expect(fit.factor, closeTo(expectedFactor, 1e-12));
      expect(fit.controlCount, 2);
      expect(fit.checks.length, 2);
      expect(fit.checked, isTrue);
    });

    test('each withheld check span reports the hand-derived residual', () {
      final fit = ScaleFit.fromSpans([control1, control2, check1, check2]);
      for (var i = 0; i < fit.checks.length; i++) {
        final c = fit.checks[i];
        expect(
          c.differenceMeters,
          closeTo(expectedDiffs[i], 1e-9),
          reason: 'check span $i difference',
        );
        expect(
          c.relativePercent,
          closeTo(expectedRelPct[i], 1e-9),
          reason: 'check span $i relative percent',
        );
        // Signed: the tape length minus what the fitted scale predicts.
        expect(
          c.expectedMeters,
          closeTo(expectedFactor * c.span.scanMeters, 1e-9),
        );
      }
    });

    test('RMS of the check differences matches the hand-derived value', () {
      final fit = ScaleFit.fromSpans([control1, control2, check1, check2]);
      expect(fit.rmsMeters, closeTo(expectedRms, 1e-9));
    });

    test('control spans carry their own (zero here) fit residual', () {
      final fit = ScaleFit.fromSpans([control1, control2, check1, check2]);
      expect(fit.all.length, 4);
      for (final c in fit.all.where((c) => c.span.role == SpanRole.control)) {
        expect(c.differenceMeters, closeTo(0, 1e-9));
      }
    });

    test('no control span → identity fit; checks then measure the raw error',
        () {
      final fit = ScaleFit.fromSpans([check1, check2]);
      expect(fit.factor, 1.0);
      expect(fit.checked, isTrue);
      // tape − scan directly.
      expect(fit.checks[0].differenceMeters, closeTo(0.100, 1e-9));
    });
  });

  group('verdict: fewer than two check spans is NOT a number', () {
    test('zero check spans → not checked', () {
      final r = CaptureReport.fromScan(scanWith([control1, control2]));
      expect(r.accuracyVerdict, CaptureReport.accuracyNotCheckedMessage);
      expect(r.accuracyVerdict, contains('not checked'));
    });

    test('one check span → not checked', () {
      final r = CaptureReport.fromScan(scanWith([control1, check1]));
      expect(r.accuracyVerdict, CaptureReport.accuracyNotCheckedMessage);
    });

    test('two check spans → the count and the RMS, no invented claim', () {
      final r = CaptureReport.fromScan(
        scanWith([control1, control2, check1, check2]),
      );
      expect(
        r.accuracyVerdict,
        'Checked with 2 withheld spans: '
        'RMS ${(expectedRms * 100).toStringAsFixed(1)} cm.',
      );
    });

    test('no spans at all → the one honest not-checked row', () {
      final r = CaptureReport.fromScan(scanWith(const []));
      expect(r.scaleFit, isNull);
      expect(r.accuracySpanRows, [
        ('Accuracy check', CaptureReport.accuracyNotCheckedMessage),
      ]);
    });
  });

  group('report text (Report tab rows, shared with the PDF)', () {
    test('spans with role, tape, scan, signed difference and percent', () {
      final r = CaptureReport.fromScan(
        scanWith([control1, control2, check1, check2]),
      );
      final rows = r.accuracySpanRows;
      String valueOf(String label, [int index = 0]) => [
            for (final row in rows)
              if (row.$1 == label) row.$2,
          ][index];
      int countOf(String label) => [
            for (final row in rows)
              if (row.$1 == label) row.$2,
          ].length;
      expect(valueOf('Scale fit'), '×1.0500 from 2 control spans');
      expect(countOf('Control span'), 2);
      expect(
          valueOf('Control span', 0),
          'tape 2.100 m · scan 2.000 m · '
          'diff +0.000 m (+0.000%)');
      expect(
          valueOf('Control span', 1),
          'tape 3.150 m · scan 3.000 m · '
          'diff +0.000 m (+0.000%)');
      expect(
          valueOf('Check span (withheld)'),
          'tape 2.000 m · scan 1.900 m · '
          'diff +0.005 m (+0.250%) (door leaf)');
      // The over-measuring check span shows the negative sign.
      expect(
        valueOf('Check span (withheld)', 1),
        contains('diff -0.410 m (-10.250%)'),
      );
      expect(valueOf('Accuracy check'), r.accuracyVerdict);
    });

    test('old scan: calibration only, no spans → not checked, scale unchanged',
        () {
      final old = scanWith(const [])
        ..calibration = ScanCalibration(
          referenceMeters: 2.5,
          measuredMeters: 2.4,
          factor: 2.5 / 2.4,
          createdAt: DateTime(2026),
        );
      final r = CaptureReport.fromScan(old);
      // The pre-existing scale status wording is untouched.
      expect(r.scaleStatus, contains('Scale checked against your reference'));
      expect(r.accuracyVerdict, CaptureReport.accuracyNotCheckedMessage);
      expect(r.accuracySpanRows.length, 1);
    });
  });

  group('loop-seam measurement from stored poses (I03)', () {
    test('gap, walked path and pose count from stored poses', () {
      final seam = LoopSeamMeasurement.fromPoses(poses);
      expect(seam, isNotNull);
      expect(seam!.gapMeters, closeTo(0.12, 1e-12));
      expect(seam.pathMeters, closeTo(3.88, 1e-12));
      expect(seam.poseCount, 3);
    });

    test('the method is stated in the summary', () {
      final seam = LoopSeamMeasurement.fromPoses(poses)!;
      expect(seam.summary, contains(LoopSeamMeasurement.methodName));
      expect(seam.summary, contains('12 cm'));
      expect(seam.summary, contains('3.9 m'));
      expect(
        LoopSeamMeasurement.methodName,
        'first vs last stored camera pose (iPhone poses)',
      );
    });

    test('fewer than two normal poses → no seam measurement', () {
      expect(LoopSeamMeasurement.fromPoses(const []), isNull);
      expect(
        LoopSeamMeasurement.fromPoses([
          const LoopSeamPose(x: 0, y: 0, z: 0),
          const LoopSeamPose(x: 1, y: 0, z: 0, trackingNormal: false),
        ]),
        isNull,
      );
    });

    test('the report carries the seam line when poses are stored', () {
      final r = CaptureReport.fromScan(scanWith(const [], poses: poses));
      expect(r.loopSeam, isNotNull);
      expect(r.loopSeamSummary, contains(LoopSeamMeasurement.methodName));
    });

    test('no stored poses → no seam line, report unchanged', () {
      final r = CaptureReport.fromScan(scanWith(const []));
      expect(r.loopSeam, isNull);
      expect(r.loopSeamSummary, isNull);
    });
  });

  group('persistence and old-scan compatibility', () {
    test('span JSON without a role reads as control (all usable)', () {
      final s = MeasuredSpan.fromJson({
        'tapeMeters': 2.0,
        'scanMeters': 1.9,
        'createdAt': '2026-12-13T09:00:00.000',
      });
      expect(s.role, SpanRole.control);
      // Unknown role string degrades to control too, never throws.
      expect(
        MeasuredSpan.fromJson({
          'tapeMeters': 2.0,
          'scanMeters': 1.9,
          'role': 'future-role',
          'createdAt': '2026-12-13T09:00:00.000',
        }).role,
        SpanRole.control,
      );
    });

    test('scan.json round-trip preserves spans and stored poses', () async {
      final tmp = await Directory.systemTemp.createTemp('spans-store');
      ScanStore.setOverrideRoot(tmp);
      addTearDown(() {
        ScanStore.setOverrideRoot(null);
        tmp.delete(recursive: true);
      });
      final scan = scanWith([control1, check1], poses: poses);
      await ScanStore.save(scan);
      final loaded = await ScanStore.load('spans-1');
      expect(loaded, isNotNull);
      expect(loaded.spans.length, 2);
      expect(loaded.spans[0].role, SpanRole.control);
      expect(loaded.spans[0].tapeMeters, 2.100);
      expect(loaded.spans[0].scanMeters, 2.000);
      expect(loaded.spans[1].role, SpanRole.check);
      expect(loaded.spans[1].label, 'door leaf');
      expect(loaded.loopPoses, isNotNull);
      expect(loaded.loopPoses!.length, poses.length);
      expect(loaded.loopPoses![2].x, closeTo(0.12, 1e-12));
      expect(loaded.loopPoses![3].trackingNormal, isFalse);
    });

    test('a scan saved before the feature loads with no spans, no poses',
        () async {
      final tmp = await Directory.systemTemp.createTemp('spans-store-old');
      ScanStore.setOverrideRoot(tmp);
      addTearDown(() {
        ScanStore.setOverrideRoot(null);
        tmp.delete(recursive: true);
      });
      await ScanStore.save(scanWith(const []));
      final loaded = await ScanStore.load('spans-1');
      expect(loaded, isNotNull);
      expect(loaded.spans, isEmpty);
      expect(loaded.loopPoses, isNull);
    });
  });

  group('review bundle: report.json accuracy block and measurements.json', () {
    test('spans, fit, withheld count and verdict travel in the bundle',
        () async {
      final bytes = await buildReviewBundle(
        ReviewBundleRequest(scan: scanWith([control1, control2, check1])),
      );
      final archive = ZipDecoder().decodeBytes(bytes);
      String textOf(String path) =>
          utf8.decode(archive.findFile(path)!.content as List<int>);

      final report = json.decode(textOf('report.json')) as Map<String, dynamic>;
      final accuracy = report['accuracy'] as Map<String, dynamic>;
      expect((accuracy['spans'] as List).length, 3);
      expect(
        accuracy['verdict'],
        CaptureReport.accuracyNotCheckedMessage, // only one check span
      );
      final fitBlock = accuracy['scaleFit'] as Map<String, dynamic>;
      expect(fitBlock['factor'], closeTo(expectedFactor, 1e-12));
      expect(fitBlock['controlSpans'], 2);
      expect(fitBlock['withheldCheckSpans'], 1);
      expect(fitBlock.containsKey('rmsMeters'), isFalse); // not stated
      expect(accuracy['loopSeam'], isNull);

      final measurements =
          json.decode(textOf('measurements.json')) as Map<String, dynamic>;
      final list = measurements['measurements'] as List;
      expect(
        [
          for (final e in list)
            if ((e as Map)['kind'] == 'span') e['role'],
        ],
        ['control', 'control', 'check'],
      );
      final fitEntry =
          list.firstWhere((e) => (e as Map)['kind'] == 'scaleFit') as Map;
      expect(fitEntry['checked'], isFalse);
    });

    test('two withheld check spans state the RMS in the bundle', () async {
      final bytes = await buildReviewBundle(
        ReviewBundleRequest(
          scan: scanWith([control1, control2, check1, check2]),
        ),
      );
      final archive = ZipDecoder().decodeBytes(bytes);
      final report = json.decode(
        utf8.decode(archive.findFile('report.json')!.content as List<int>),
      ) as Map<String, dynamic>;
      final accuracy = report['accuracy'] as Map<String, dynamic>;
      final fitBlock = accuracy['scaleFit'] as Map<String, dynamic>;
      expect(fitBlock['withheldCheckSpans'], 2);
      expect(fitBlock['rmsMeters'], closeTo(expectedRms, 1e-9));
      expect(accuracy['verdict'], contains('Checked with 2 withheld spans'));
    });

    test('a spanless scan carries an empty accuracy block, not a number',
        () async {
      final bytes = await buildReviewBundle(
        ReviewBundleRequest(scan: scanWith(const [])),
      );
      final archive = ZipDecoder().decodeBytes(bytes);
      final report = json.decode(
        utf8.decode(archive.findFile('report.json')!.content as List<int>),
      ) as Map<String, dynamic>;
      final accuracy = report['accuracy'] as Map<String, dynamic>;
      expect(accuracy['spans'], isEmpty);
      expect(accuracy['verdict'], CaptureReport.accuracyNotCheckedMessage);
      // measurements.json: no span entries; hint still offered when there
      // is no calibration either.
      final measurements = json.decode(
        utf8.decode(
          archive.findFile('measurements.json')!.content as List<int>,
        ),
      ) as Map<String, dynamic>;
      expect(measurements['measurements'], isEmpty);
      expect(measurements.containsKey('hint'), isTrue);
    });
  });
}
