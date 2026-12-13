import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/capture/capture_channel.dart';
import 'package:structura/export/report_pdf.dart';
import 'package:structura/mesh/colour_neutralise.dart';
import 'package:structura/mesh/scan_processor.dart';
import 'package:structura/model/capture_report.dart';
import 'package:structura/model/scan.dart';
import 'package:structura/review/review_bundle.dart';
import 'package:structura/storage/scan_store.dart';
import 'package:structura/ui/capture_setup_sheet.dart';

/// The opt-in ESTIMATED colour neutralisation (lib/mesh/colour_neutralise.dart):
/// the correction maths on known colours, the default-OFF byte identity, the
/// per-app setting, the per-scan record round trip, the report sentence, and
/// the untouched uncoloured vertices.
///
/// The measurement behind the numbers: Room_2 real capture — the camera image
/// is warm in mid/dark tones (Cb −9.5, Cr +6.3 relative to neutral, BT.601
/// full-range), highlights near neutral; cancelling that offset turns the
/// mesh's typical colour (119, 107, 93) into about (110, 108, 110). No
/// neutral reference existed in the data, so the result is an estimate.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // ── correction maths ───────────────────────────────────────────────────

  group('neutraliseVertexColours (the estimate)', () {
    Uint8List rgba(List<int> px) => Uint8List.fromList(px);

    List<int> rgbOf(Uint8List out, int vertex) => [
          out[vertex * 4],
          out[vertex * 4 + 1],
          out[vertex * 4 + 2],
        ];

    test('a neutral colour stays nearly unchanged', () {
      final out = neutraliseVertexColours(
        rgba([128, 128, 128, 255, 64, 64, 64, 255, 240, 240, 240, 255]),
      );
      expect(rgbOf(out, 0), everyElement(inInclusiveRange(127, 129)));
      expect(rgbOf(out, 1), everyElement(inInclusiveRange(63, 65)));
      expect(rgbOf(out, 2), everyElement(inInclusiveRange(239, 241)));
    });

    test('the measured mesh-median colour (119,107,93) moves towards '
        '(110,108,110)', () {
      final out = neutraliseVertexColours(rgba([119, 107, 93, 255]));
      // The estimate predicts (110, 108, 110); allow ±1 for rounding.
      expect(rgbOf(out, 0), [
        inInclusiveRange(109, 111),
        inInclusiveRange(107, 109),
        inInclusiveRange(109, 111),
      ]);
      // And the warm cast is really gone: R−G and B−G near zero.
      expect(out[0] - out[1], lessThanOrEqualTo(3));
      expect(out[1] - out[2], lessThanOrEqualTo(3));
    });

    test('out-of-gamut results clamp to 0..255', () {
      // Cancelling the warm cast pushes some extreme colours out of gamut:
      // (255,255,200) → (235,255,237), (0,0,255) → (91,0,81) — green and
      // red clamp exactly at the rails, everything stays inside 0..255.
      final out = neutraliseVertexColours(
        rgba([255, 255, 200, 255, 0, 0, 255, 255]),
      );
      expect(rgbOf(out, 0), everyElement(inInclusiveRange(0, 255)));
      expect(rgbOf(out, 1), everyElement(inInclusiveRange(0, 255)));
      expect(out[1], 255); // green clamps at the top
      expect(out[5], 0); // green clamps at the bottom
    });

    test('alpha is preserved and an alpha-0 (uncoloured) vertex is untouched',
        () {
      final out = neutraliseVertexColours(
        rgba([119, 107, 93, 255, 119, 107, 93, 0, 200, 200, 200, 100]),
      );
      expect(out[3], 255);
      expect(out[7], 0);
      // The uncoloured vertex keeps its exact RGB.
      expect(rgbOf(out, 1), [119, 107, 93]);
      // A coloured vertex keeps its exact alpha.
      expect(out[11], 100);
    });

    test('an empty buffer comes back empty — no colours are invented', () {
      final empty = Uint8List(0);
      expect(identical(neutraliseVertexColours(empty), empty), isTrue);
    });

    test('the applied record names the measured cast and says "estimate"',
        () {
      expect(ColourNeutralisation.measured.castCb, -9.5);
      expect(ColourNeutralisation.measured.castCr, 6.3);
      final note = ColourNeutralisation.measured.note.toLowerCase();
      expect(note, contains('estimate'));
      expect(note, contains('-9.5'));
      expect(note, contains('+6.3'));
      expect(note, contains('neutral'));
    });
  });

  // ── processing integration ─────────────────────────────────────────────

  /// A one-quad lidar scan whose vertices all carry the measured warm colour.
  /// Geometry stays untouched by the pipeline (no weld, no speckle, no
  /// decimation), so the colour step is the only difference between runs.
  Scan warmScan() {
    final mesh = MeshData(
      positions: Float32List.fromList([
        0, 0, 0, 1, 0, 0, 0, 1, 0, 1, 1, 0, //
      ]),
      indices: Uint32List.fromList([0, 1, 2, 1, 3, 2]),
      colors: Uint8List.fromList([
        for (var i = 0; i < 4; i++) ...[119, 107, 93, 255],
      ]),
    );
    return Scan(
      id: 'colour-test',
      createdAt: DateTime(2026),
      quality: CaptureQuality.lidar,
      mesh: mesh,
    );
  }

  group('ScanProcessor.process neutraliseColour flag', () {
    test('default (off) leaves the colours byte-identical and records nothing',
        () async {
      final scan = warmScan();
      final input = Uint8List.fromList(scan.mesh.colors);
      ProcessMetrics? metrics;
      final off = await ScanProcessor.process(
        scan,
        onMetrics: (m) => metrics = m,
      );
      final offAgain = await ScanProcessor.process(warmScan());
      final explicitOff =
          await ScanProcessor.process(warmScan(), neutraliseColour: false);

      expect(off.mesh.colors, input); // exactly the camera's colours
      expect(
        MeshCodec.encodeMesh(off.mesh),
        MeshCodec.encodeMesh(offAgain.mesh),
      );
      expect(
        MeshCodec.encodeMesh(off.mesh),
        MeshCodec.encodeMesh(explicitOff.mesh),
      );
      expect(off.pointCloud!.colors, input); // the cloud rides the same bytes
      expect(metrics!.colourNeutralised, isFalse);
    });

    test('on: the saved colours are corrected and the offsets are recorded',
        () async {
      ProcessMetrics? metrics;
      final on = await ScanProcessor.process(
        warmScan(),
        neutraliseColour: true,
        onMetrics: (m) => metrics = m,
      );
      final colors = on.mesh.colors;
      // All four vertices moved from (119,107,93) towards (110,108,110).
      for (var v = 0; v < 4; v++) {
        expect(colors[v * 4], inInclusiveRange(109, 111));
        expect(colors[v * 4 + 1], inInclusiveRange(107, 109));
        expect(colors[v * 4 + 2], inInclusiveRange(109, 111));
      }
      // The point cloud shares the corrected colours (one artifact, one
      // estimate — every export built from the scan agrees).
      expect(on.pointCloud!.colors, colors);

      expect(metrics!.colourNeutralised, isTrue);
      expect(metrics!.colourCbOffset, -9.5);
      expect(metrics!.colourCrOffset, 6.3);
    });

    test('on: an uncoloured mesh stays uncoloured — nothing invented',
        () async {
      final bare = Scan(
        id: 'colour-test-bare',
        createdAt: DateTime(2026),
        quality: CaptureQuality.lidar,
        mesh: MeshData(
          positions: Float32List.fromList([0, 0, 0, 1, 0, 0, 0, 1, 0]),
          indices: Uint32List.fromList([0, 1, 2]),
        ),
      );
      ProcessMetrics? metrics;
      final on = await ScanProcessor.process(
        bare,
        neutraliseColour: true,
        onMetrics: (m) => metrics = m,
      );
      expect(on.mesh.hasColors, isFalse);
      expect(on.mesh.colors, isEmpty);
      expect(metrics!.colourNeutralised, isFalse);
    });
  });

  // ── the per-app setting ────────────────────────────────────────────────

  group('the per-app switch (ScanStore)', () {
    late Directory tmp;
    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('structura-colour-test');
      ScanStore.setOverrideRoot(tmp);
    });
    tearDown(() async {
      ScanStore.setOverrideRoot(null);
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    test('round trip: default off, set on, set off', () async {
      expect(await ScanStore.colourNeutraliseEnabled(), isFalse);
      await ScanStore.setColourNeutraliseEnabled(true);
      expect(await ScanStore.colourNeutraliseEnabled(), isTrue);
      await ScanStore.setColourNeutraliseEnabled(false);
      expect(await ScanStore.colourNeutraliseEnabled(), isFalse);
    });

    test('a corrupt settings file reads as off (the default)', () async {
      await File('${tmp.path}/settings.json')
          .writeAsString('not json at all');
      expect(await ScanStore.colourNeutraliseEnabled(), isFalse);
    });
  });

  // ── the per-scan record (scan.json round trip) ─────────────────────────

  group('the scan record and scan.json', () {
    late Directory tmp;
    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('structura-colour-test');
      ScanStore.setOverrideRoot(tmp);
    });
    tearDown(() async {
      ScanStore.setOverrideRoot(null);
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    Scan scanWithMetrics(Map<String, Object?> metrics) => Scan(
          id: 'record-test',
          createdAt: DateTime(2026),
          quality: CaptureQuality.lidar,
          mesh: MeshData(
            positions: Float32List.fromList([0, 0, 0, 1, 0, 0, 0, 1, 0]),
            indices: Uint32List.fromList([0, 1, 2]),
          ),
        )..processMetricsJson = json.encode(metrics);

    test('save → load round-trips the colour-estimate record', () async {
      final scan = scanWithMetrics({
        'colourNeutralised': true,
        'colourCbOffset': -9.5,
        'colourCrOffset': 6.3,
      });
      await ScanStore.save(scan);
      final loaded = await ScanStore.load('record-test');
      final metrics =
          json.decode(loaded.processMetricsJson!) as Map<String, dynamic>;
      expect(metrics['colourNeutralised'], true);
      expect((metrics['colourCbOffset'] as num).toDouble(), -9.5);
      expect((metrics['colourCrOffset'] as num).toDouble(), 6.3);

      // The loaded record reports the estimate, with the applied offset.
      final r = CaptureReport.fromScan(loaded);
      expect(r.colourNeutralised, isTrue);
      expect(r.colourSummary, isNotNull);
    });

    test('scan.json without the flag reads as "off" — the old shape',
        () async {
      final scan = scanWithMetrics({'verticesBefore': 3, 'weldMerged': 0});
      await ScanStore.save(scan);
      final raw =
          await File('${tmp.path}/record-test/scan.json').readAsString();
      expect(raw.contains('colourNeutralised'), isFalse);
      final loaded = await ScanStore.load('record-test');
      final r = CaptureReport.fromScan(loaded);
      expect(r.colourNeutralised, isFalse);
      expect(r.colourSummary, isNull);
    });

    test('a scan with NO process metrics at all reads as "off"', () async {
      final scan = warmScan();
      await ScanStore.save(scan);
      final loaded = await ScanStore.load(scan.id);
      expect(CaptureReport.fromScan(loaded).colourSummary, isNull);
    });
  });

  // ── the report sentence ────────────────────────────────────────────────

  group('the report sentence', () {
    test('the summary names the estimate and the applied offsets', () {
      final r = CaptureReport.fromScan(Scan(
        id: 'report-colour',
        createdAt: DateTime(2026),
        quality: CaptureQuality.lidar,
        mesh: MeshData(
          positions: Float32List.fromList([0, 0, 0, 1, 0, 0, 0, 1, 0]),
          indices: Uint32List.fromList([0, 1, 2]),
        ),
      )..processMetricsJson = json.encode({
          'colourNeutralised': true,
          'colourCbOffset': -9.5,
          'colourCrOffset': 6.3,
        }),
      );
      final s = r.colourSummary!;
      expect(s, contains('Neutralised by estimate'));
      expect(s, contains('-9.5'));
      expect(s, contains('+6.3'));
      expect(s, contains('assumes a typical surface'));
    });

    test('missing offsets degrade to the measured constants — never "0"', () {
      // The flag without offsets (a minimal record) still states the
      // estimate using the constants the app actually applies.
      const r = CaptureReport(
        quality: CaptureQuality.lidar,
        colourNeutralised: true,
      );
      expect(r.colourSummary, contains('-9.5'));
      expect(r.colourSummary, contains('+6.3'));
      const off = CaptureReport(quality: CaptureQuality.lidar);
      expect(off.colourSummary, isNull);
    });
  });

  // ── the review bundle ──────────────────────────────────────────────────

  group('the review bundle marks the estimate', () {
    Scan scanWithMetrics(Map<String, Object?> metrics) => Scan(
          id: 'bundle-colour',
          createdAt: DateTime(2026),
          quality: CaptureQuality.lidar,
          name: 'Colour bundle scan',
          mesh: MeshData(
            positions: Float32List.fromList([0, 0, 0, 1, 0, 0, 0, 1, 0]),
            indices: Uint32List.fromList([0, 1, 2]),
            colors: Uint8List.fromList([119, 107, 93, 255]),
          ),
        )..processMetricsJson =
            metrics.isEmpty ? null : json.encode(metrics);

    Archive unzip(Uint8List zipBytes) => ZipDecoder().decodeBytes(zipBytes);

    String textOf(Archive a, String path) =>
        utf8.decode(a.findFile(path)!.content as List<int>);

    test('ON: README, report.json and scan.json say colours were neutralised',
        () async {
      final bytes = await buildReviewBundle(
        ReviewBundleRequest(
          scan: scanWithMetrics({
            'colourNeutralised': true,
            'colourCbOffset': -9.5,
            'colourCrOffset': 6.3,
          }),
        ),
      );
      final a = unzip(bytes);

      final readme = textOf(a, 'README.txt');
      expect(readme, contains('NEUTRALISED BY ESTIMATE'));
      expect(readme, contains('-9.5'));
      expect(readme, contains('+6.3'));

      final report = json.decode(textOf(a, 'report.json')) as Map;
      final colour = report['colour'] as Map;
      expect(colour['neutralisedByEstimate'], true);
      expect((colour['appliedCbOffset'] as num).toDouble(), -9.5);

      final scanJson = json.decode(textOf(a, 'scan.json')) as Map;
      final metrics = scanJson['processMetrics'] as Map;
      expect(metrics['colourNeutralised'], true);
    });

    test('OFF: no colour marking anywhere — the bundle is unchanged',
        () async {
      final bytes =
          await buildReviewBundle(ReviewBundleRequest(scan: scanWithMetrics({})));
      final a = unzip(bytes);
      final readme = textOf(a, 'README.txt');
      expect(readme.contains('NEUTRALISED'), isFalse);
      expect(readme.contains('Colour\n'), isFalse);
      final report = json.decode(textOf(a, 'report.json')) as Map;
      expect(report.containsKey('colour'), isFalse);
      expect(
        textOf(a, 'scan.json').contains('colourNeutralised'),
        isFalse,
      );
    });
  });

  // ── the PDF report ─────────────────────────────────────────────────────

  group('the PDF report', () {
    Scan scanWithMetrics(Map<String, Object?> metrics) => Scan(
          id: 'pdf-colour',
          createdAt: DateTime(2026),
          quality: CaptureQuality.lidar,
          name: 'Colour pdf scan',
          mesh: MeshData(
            positions: Float32List.fromList([0, 0, 0, 1, 0, 0, 0, 1, 0]),
            indices: Uint32List.fromList([0, 1, 2]),
          ),
        )..processMetricsJson =
            metrics.isEmpty ? null : json.encode(metrics);

    List<String> pdfWordsOf(Uint8List bytes) {
      final text = latin1.decode(bytes);
      final literal = RegExp(r'\(((?:\\.|[^()\\])*)\)');
      return [
        for (final m in literal.allMatches(text))
          m.group(1)!.replaceAll(RegExp(r'\\[nrtbf()]'), ' ').replaceAll(r'\\', ''),
      ];
    }

    test('ON: the Colour row with the estimate wording appears', () async {
      final on = scanWithMetrics({
        'colourNeutralised': true,
        'colourCbOffset': -9.5,
        'colourCrOffset': 6.3,
      });
      final bytes = await buildCaptureReportPdf(
        CaptureReport.fromScan(on),
        scanName: 'Colour pdf scan',
        createdAt: DateTime(2026),
        compress: false,
      );
      final words = pdfWordsOf(bytes);
      expect(words.join(' '), contains('Colour'));
      expect(words, contains('Neutralised'));
      expect(words, contains('estimate'));
    });

    test('OFF: no Colour row — the PDF is unchanged from before', () async {
      final bytes = await buildCaptureReportPdf(
        CaptureReport.fromScan(scanWithMetrics({})),
        scanName: 'Colour pdf scan',
        createdAt: DateTime(2026),
        compress: false,
      );
      final words = pdfWordsOf(bytes).toSet();
      expect(words.contains('Neutralised'), isFalse);
      expect(words.contains('estimate'), isFalse);
    });
  });

  // ── the switch on the capture setup sheet ──────────────────────────────

  group('the setup-sheet switch', () {
    late Directory tmp;
    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('structura-colour-test');
      ScanStore.setOverrideRoot(tmp);
    });
    tearDown(() async {
      ScanStore.setOverrideRoot(null);
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    testWidgets('lives in the settings expander and records the flip',
        (tester) async {
      // The persistence seam is injected (the same pattern as the geotag
      // toggle): the widget test proves the WIRE — tapping the tile records
      // the new value — without real IO inside the fake-async test body. The
      // store's own round trip is covered by the plain tests above, and the
      // default handler is the real ScanStore.setColourNeutraliseEnabled.
      final recorded = <bool>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CaptureSetupSheet(
              querySupport: () async => const CaptureSupport(
                supported: true,
                quality: CaptureQuality.lidar,
              ),
              toggleColourNeutral: (v) async => recorded.add(v),
            ),
          ),
        ),
      );
      // Fixed pumps, not pumpAndSettle: nothing in the sheet animates, and
      // the settings reads in initState are real-IO futures that must never
      // be awaited from the fake-async test body.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // The estimate is OFF by default, and the switch sits in the
      // expander — not even built until the user opens the settings.
      expect(find.text(captureColourNeutralTitle), findsNothing);
      expect(recorded, isEmpty);

      await tester.tap(find.text('Room settings'));
      await tester.pump(const Duration(milliseconds: 200));
      SwitchListTile tileOf() => tester.widget<SwitchListTile>(
            find.ancestor(
              of: find.text(captureColourNeutralTitle),
              matching: find.byType(SwitchListTile),
            ),
          );
      expect(tileOf().value, isFalse);

      // Same scroll discipline as the sheet's own tests: the expanded
      // section lands below the default 800×600 fold.
      await tester.ensureVisible(find.text(captureColourNeutralTitle));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(find.text(captureColourNeutralTitle));
      await tester.pump(const Duration(milliseconds: 50));
      expect(tileOf().value, isTrue);
      expect(recorded, [true]);

      // The exact wording stays honest about what the estimate is.
      expect(find.text(captureColourNeutralTitle), findsOneWidget);
      expect(
        find.textContaining('assumes a typical surface'),
        findsOneWidget,
      );
    });
  });
}
