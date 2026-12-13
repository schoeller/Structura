import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/model/capture_report.dart';
import 'package:structura/model/scan.dart';
import 'package:structura/review/review_bundle.dart';

/// Absolute coverage in the report (I04): the `coverage` process-metrics key
/// parses into the three shares (+ floor/ceiling goals) and renders as text;
/// an OLD report without the key loads exactly as before; the live-fit
/// verdict contradiction is REPORTED, never changed. No real IO: the bundle
/// builder encodes in-memory only.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Scan scanWithMetrics(Map<String, dynamic> metrics) => Scan(
        id: 'scan-cov',
        createdAt: DateTime.utc(2026, 12, 13),
        quality: CaptureQuality.lidar,
        mesh: MeshData(
          positions: Float32List.fromList([0, 0, 0, 1, 0, 0, 0, 1, 0]),
          indices: Uint32List.fromList([0, 1, 2]),
        ),
        processMetricsJson: jsonEncode(metrics),
      );

  const fullCoverage = {
    'covered': 0.42,
    'wellObserved': 0.18,
    'stale': 0.03,
    'floorGoal': 0.71,
    'ceilingGoal': 0.34,
  };

  group('CaptureReport coverage shares', () {
    test('the named coverage key parses into the three shares + goals', () {
      final r = CaptureReport.fromScan(
        scanWithMetrics({'coverage': fullCoverage}),
      );
      expect(r.coverageShares, isNotNull);
      expect(
        r.coverageSummary,
        'covered 42% · well-observed 18% · stale 3%',
      );
      expect(r.coverageGoalsSummary, 'floor goal 71% / ceiling goal 34%');
    });

    test('an old report without the key loads as before — no row, no throw',
        () {
      final r = CaptureReport.fromScan(scanWithMetrics({'preset': 'room'}));
      expect(r.coverageShares, isNull);
      expect(r.coverageSummary, isNull);
      expect(r.coverageGoalsSummary, isNull);
      expect(r.coverageVerdictNote, isNull);
      // The rest of the report is untouched.
      expect(r.quality, CaptureQuality.lidar);
      expect(r.pointCount, 3);
    });

    test('a scan with no metrics at all loads as before', () {
      final r = CaptureReport.fromScan(
        Scan(
          id: 'old',
          createdAt: DateTime.utc(2025, 1, 1),
          quality: CaptureQuality.lidar,
          mesh: MeshData(
            positions: Float32List.fromList([0, 0, 0, 1, 0, 0, 0, 1, 0]),
            indices: Uint32List.fromList([0, 1, 2]),
          ),
        ),
      );
      expect(r.coverageShares, isNull);
    });

    test('a partial or mistyped key is not half-claimed', () {
      CoverageShares? sharesOf(Object coverage) =>
          CaptureReport.fromScan(
            scanWithMetrics({'coverage': coverage}),
          ).coverageShares;
      expect(
        sharesOf({
          'covered': 0.5,
        }),
        isNull,
      ); // partial: not a measurement
      expect(sharesOf('garbage'), isNull); // mistyped
    });
  });

  group('verdict contradiction is reported, not changed', () {
    CaptureReport reportWith(Object coverage) => CaptureReport.fromScan(
          scanWithMetrics({
            'liveVectorize': true,
            'liveFitEnoughSeconds': 42,
            'coverage': coverage,
          }),
        );

    test('"enough" at a covered share at/above the bar: no note', () {
      // covered 0.42 ≥ the verdict's own minimum-coverage bar (0.3).
      final r = reportWith(fullCoverage);
      expect(r.coverageVerdictNote, isNull);
      // Below the verdict's own minimum-coverage bar (0.3):
      final low = reportWith({
        ...fullCoverage,
        'covered': 0.12,
      });
      expect(
        low.coverageVerdictNote,
        'The live fit judged the scan complete while only 12% of the stored '
        'cells hold data — the verdict stands; the shares above are the '
        'measurement.',
      );
    });

    test('no live-fit "enough" → no contradiction note', () {
      final r = CaptureReport.fromScan(
        scanWithMetrics({
          'coverage': {...fullCoverage, 'covered': 0.12},
        }),
      );
      expect(r.coverageVerdictNote, isNull);
    });
  });

  group('the bundle report.json coverage key', () {
    test('present only for scans that recorded shares', () async {
      final zip = await buildReviewBundle(
        ReviewBundleRequest(scan: scanWithMetrics({'coverage': fullCoverage})),
        clock: () => DateTime.utc(2026, 12, 13),
      );
      final text = String.fromCharCodes(
        _zipFiles(zip)['report.json']!,
      );
      final report = jsonDecode(text) as Map<String, dynamic>;
      expect(report['coverage'], {
        'covered': 0.42,
        'wellObserved': 0.18,
        'stale': 0.03,
        'floorGoal': 0.71,
        'ceilingGoal': 0.34,
      });
    });

    test('absent for a scan without shares — byte-identical to before', () async {
      final zip = await buildReviewBundle(
        ReviewBundleRequest(scan: scanWithMetrics({'preset': 'room'})),
        clock: () => DateTime.utc(2026, 12, 13),
      );
      final text = String.fromCharCodes(
        _zipFiles(zip)['report.json']!,
      );
      final report = jsonDecode(text) as Map<String, dynamic>;
      expect(report.containsKey('coverage'), isFalse);
    });
  });
}

/// The zip's file entries, by path (the archive package decodes in memory).
Map<String, List<int>> _zipFiles(List<int> zipBytes) {
  final out = <String, List<int>>{};
  final archive = ZipDecoder().decodeBytes(zipBytes);
  for (final f in archive) {
    out[f.name] = f.content as List<int>;
  }
  return out;
}
