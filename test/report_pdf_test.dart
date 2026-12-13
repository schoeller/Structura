import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:structura/export/report_pdf.dart';
import 'package:structura/model/capture_report.dart';
import 'package:structura/model/scan.dart';

/// The exported PDF report: byte-level validity (`%PDF-` … `%%EOF`), page
/// count, the measured values and section titles in the document text, "—"
/// degraded to "-" (the default PDF fonts are latin1 — a typographic dash
/// would throw at layout time), and the optional preview image.
void main() {
  /// A small scan with a KNOWN diagnostics payload: unit-cube mesh (8 points,
  /// 4 triangles, 1.00 × 1.00 × 1.00 m), one plane, a geotag (±3 m), full
  /// session stats, frame counters and depth stats.
  Scan makeScan({
    CaptureQuality quality = CaptureQuality.lidar,
    ScanPreset? preset,
    String? diagnosticsJson,
    bool gravityAligned = false,
    ScanLoopInfo? loop,
    ScanCalibration? calibration,
    List<MeasuredSpan> spans = const [],
    List<LoopSeamPose>? loopPoses,
  }) =>
      Scan(
        id: 'report-test-1',
        createdAt: DateTime(2026, 1, 1, 12, 30),
        quality: quality,
        name: 'Review test scan',
        preset: preset,
        gravityAligned: gravityAligned,
        loop: loop,
        calibration: calibration,
        spans: spans,
        loopPoses: loopPoses,
        mesh: MeshData(
          positions: Float32List.fromList(const [
            0, 0, 0, //
            1, 0, 0, //
            0, 1, 0, //
            1, 1, 0, //
            0, 0, 1, //
            1, 0, 1, //
            0, 1, 1, //
            1, 1, 1, //
          ]),
          indices: Uint32List.fromList(const [
            0, 1, 2, //
            1, 3, 2, //
            4, 6, 5, //
            5, 6, 7, //
          ]),
        ),
        planes: [
          const ScanPlaneInfo(
            type: 'VERTICAL',
            cx: 0,
            cy: 1,
            cz: 0,
            nx: 0,
            ny: 0,
            nz: 1,
            extentX: 4,
            extentZ: 2.5,
            polygonVertices: 4,
          ),
        ],
        geo: ScanGeo(
          latitude: 48.2,
          longitude: 16.3,
          altitude: 170,
          horizontalAccuracy: 3,
          headingDegrees: 90,
          worldYawOffsetDegrees: 90,
          capturedAt: DateTime(2026, 1, 1, 12, 30),
        ),
        diagnosticsJson: diagnosticsJson ??
            '''
{
  "sessionStats": {"durationMs": 65000, "trackingMs": 10000,
    "trackingLostTransitions": 0, "depthMs": 2000, "freshDepthFrames": 123},
  "counters": {"acquired": 1234, "fresh": 1000, "submitted": 900,
    "integrated": 880, "droppedQueueFull": 12, "droppedNoBuffer": 3,
    "failedFrames": 5},
  "depthStats": {"meanDepthMeters": 2.5, "maxDepthMeters": 4.25,
    "confidenceGated": 7, "framesNoConfidence": 9}
}
''',
      );

  /// A valid 1x1 PNG (the preview image passed to the builder).
  final previewPng = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1Pe'
    'AAAADElEQVR4nGOo338JAAPRAhH6McoyAAAAAElFTkSuQmCC',
  );

  /// Builds the PDF uncompressed so the text content is directly extractable
  /// from the serialized bytes. [includeLocation] defaults to TRUE here so
  /// the existing measured-value assertions keep exercising the geotag row —
  /// the production default is false (opt-in, like the review bundle), which
  /// is pinned separately below.
  Future<Uint8List> buildUncompressed(
    Scan scan, {
    Uint8List? previewPng,
    bool includeLocation = true,
  }) =>
      buildCaptureReportPdf(
        CaptureReport.fromScan(scan),
        scanName: scan.name,
        createdAt: scan.createdAt,
        previewPng: previewPng,
        includeLocation: includeLocation,
        compress: false,
      );

  test('the bytes are a PDF: starts with %PDF- and ends with %%EOF', () async {
    final bytes = await buildCaptureReportPdf(CaptureReport.fromScan(makeScan()));
    expect(String.fromCharCodes(bytes.take(5)), '%PDF-');
    final tail = String.fromCharCodes(bytes.sublist(bytes.length - 16));
    expect(tail.trim(), endsWith('%%EOF'));
  });

  test('page count is at least 1 (/Type /Page occurrences)', () async {
    final bytes = await buildUncompressed(makeScan(), previewPng: previewPng);
    final text = latin1.decode(bytes);
    // /Page\b does not match /Pages, so this counts page objects only.
    final pages = RegExp('/Type\\s*/Page\\b').allMatches(text).length;
    expect(pages, greaterThanOrEqualTo(1));
  });

  test('a report with known values has them in the document text', () async {
    final bytes = await buildUncompressed(makeScan());
    final words = pdfWords(bytes);

    // Title and footer.
    for (final w in ['Structura', 'Scan', 'report', 'Generated', 'device']) {
      expect(words, contains(w), reason: 'missing word "$w"');
    }

    // Every section the Report tab shows.
    for (final w in [
      'Capture',
      'Session',
      'Frames',
      'Geometry',
      'Depth',
      'Dimensions',
      'Geotagging',
      'Recommendations',
    ]) {
      expect(words, contains(w), reason: 'missing section "$w"');
    }

    // Measured values, formatted exactly as the Report tab formats them.
    for (final w in [
      'LiDAR', // technology
      '1:05', // session duration (65 s clock)
      '10.0', // tracked seconds
      '1,234', // frames acquired (thousands separator)
      '880', // integrated
      '12', // dropped (queue full)
      '2.50', // mean depth (metres)
      '4.25', // max depth (metres)
      '1.00', // bounding box X/Y/Z
      '±3.0', // GPS accuracy, including the ± and · glyphs
      '·', // geotag summary separator glyph survives latin1
    ]) {
      expect(words, contains(w), reason: 'missing value "$w"');
    }

    // The measured recommendation (depth was 20% of tracked time) is printed
    // verbatim from the report — never an invented summary.
    for (final w in ['Depth', 'available', '20%', 'tracked']) {
      expect(words, contains(w), reason: 'missing recommendation word "$w"');
    }

    // The scan name and capture date line.
    for (final w in ['Review', 'test', '2026-01-01']) {
      expect(words, contains(w), reason: 'missing header detail "$w"');
    }

    // No invented content: no percent coverage metric beyond the report's own
    // recommendation text, and no stray "null".
    expect(words, isNot(contains('null')));
  });

  test('a report without diagnostics renders "-" and never throws',
      () async {
    final scan = makeScan();
    final empty = Scan(
      id: scan.id,
      createdAt: scan.createdAt,
      quality: scan.quality,
      name: scan.name,
      mesh: scan.mesh,
      planes: scan.planes,
      geo: scan.geo,
    );
    final bytes = await buildUncompressed(empty);
    final words = pdfWords(bytes);

    // Never-measured values are the unavailable marker (degraded to "-"),
    // never invented zeros and never a raw "null". The geotag itself is not
    // diagnostics — it still prints.
    expect(words.where((w) => w == '-').length, greaterThanOrEqualTo(5));
    expect(words, isNot(contains('null')));
    expect(words, contains('GPS'));
    expect(words, contains('±3.0'));
  });

  test(
      'the GPS position is opt-in: "Not included" by default, printed '
      'only on request (same gate as the review bundle)', () async {
    // The PRODUCTION default (parameter omitted): the Geotagging section
    // stays but the position row honestly says "Not included" — the
    // measured GPS summary and its accuracy figure never reach the document.
    final scan = makeScan();
    final off = pdfWords(
      await buildCaptureReportPdf(
        CaptureReport.fromScan(scan),
        scanName: scan.name,
        compress: false,
      ),
    );
    expect(off, contains('Geotagging'));
    expect(off, contains('Not'));
    expect(off, contains('included'));
    expect(off, isNot(contains('GPS')));
    expect(off, isNot(contains('±3.0')));

    // Explicit opt-in: the position prints as measured.
    final on =
        pdfWords(await buildUncompressed(makeScan(), includeLocation: true));
    expect(on, contains('GPS'));
    expect(on, contains('±3.0'));
  });

  test('works with and without a preview image (image object only when given)',
      () async {
    // The image XObject appears only when a preview was provided. (The
    // serialized dictionary has no spaces: /Subtype/Image.)
    final without = latin1.decode(await buildUncompressed(makeScan()));
    expect(without, isNot(contains('/Subtype/Image')));

    final withImage = latin1.decode(
      await buildUncompressed(makeScan(), previewPng: previewPng),
    );
    expect(withImage, contains('/Subtype/Image'));
  });

  test('typographic dashes are ASCII-safe: depth-from-motion text builds',
      () async {
    // The depth-from-motion technology label contains an em dash ("Depth
    // from motion — approximate geometry") and so do recommendation lines;
    // the default PDF fonts encode latin1, so these must be sanitized, not
    // thrown on.
    final scan = makeScan(quality: CaptureQuality.depthFromMotion);
    final bytes = await buildUncompressed(scan);
    final words = pdfWords(bytes);

    expect(words, contains('motion'));
    expect(words, contains('geometry'));
    expect(words, contains('approximate'));
    // The em dash itself can never reach the file: it is replaced with "-".
    expect(latin1.decode(bytes), isNot(contains('\u2014')));
  });

  test('non-Latin scan names print as visible \\uXXXX escapes, never as '
      'blank boxes and never as an exception', () async {
    // The bundled font only draws WinAnsi: CJK, Cyrillic, Arabic and emoji
    // used to be laid out as the empty .notdef box, silently dropping the
    // name from the printed report. package:pdf draws one word per text
    // operator, so the words are joined back with spaces.
    final cjk = pdfWords(await buildUncompressed(makeScan()..name = '浴室 2'))
        .join(' ');
    expect(cjk, contains(r'Scan: \u6D74\u5BA4 2'));
    expect(
      cjk.codeUnits.any((c) => c > 0xFF),
      isFalse,
      reason: 'nothing outside latin1 reaches the content streams',
    );

    final emoji =
        pdfWords(await buildUncompressed(makeScan()..name = 'House 🏠'))
            .join(' ');
    // Supplementary-plane code point → \u{X} (the surrogate pair is one rune).
    expect(emoji, contains(r'Scan: House \u{1F3E0}'));
    expect(
      emoji,
      isNot(contains(r'\uD83C')),
      reason: 'not escaped as two surrogates',
    );

    // A mixed name: every undrawable code point escaped, the rest verbatim.
    final mixed = pdfWords(
      await buildUncompressed(makeScan()..name = 'Скан-🧪 测试'),
    ).join(' ');
    expect(mixed, contains(r'\u0421\u043A\u0430\u043D-\u{1F9EA} \u6D4B\u8BD5'));
  });

  test('names the font CAN draw (Latin-1) still print as their glyphs',
      () async {
    final words =
        pdfWords(await buildUncompressed(makeScan()..name = 'Café Ø° ±5'));
    // é, Ø, ° and ± are WinAnsi: present as their latin1 bytes, not escaped.
    expect(words, containsAll(['Caf\xE9', '\xD8\xB0', '\xB15']));
    expect(words.where((w) => w.contains(r'\u')), isEmpty);
  });

  test('the preset line ("Captured as …") and voxel fill print when measured',
      () async {
    final scan = makeScan(
      preset: ScanPreset.object,
      diagnosticsJson: '{"voxels": 720000, '
          '"settings": {"mode": "object", "voxelCap": 900000}, '
          '"voxelCapReached": false}',
    );
    final words = pdfWords(await buildUncompressed(scan));

    // The preset line — the SAME "Captured as Object" value the Report tab
    // shows (both print report.presetCaption).
    for (final w in ['Preset', 'Captured', 'as', 'Object']) {
      expect(words, contains(w), reason: 'missing preset word "$w"');
    }
    // The measured voxel-grid fill row, same value as the tab.
    expect(words, contains('Voxel'));
    expect(words, contains('80%'));
  });

  test('a scan without a preset prints "-" there, never an invented label',
      () async {
    final words = pdfWords(await buildUncompressed(makeScan()));
    expect(words, contains('Preset'));
    expect(words, isNot(contains('Captured')));
    expect(words, isNot(contains('Room')));
  });

  test('the point-cloud origin prints one honest sentence when stated',
      () async {
    // A processed scan: the saved cloud IS the processed mesh's vertices,
    // and the sentence says so (with the cloud's own point count and the
    // absent confidence), next to the Points row.
    final scan = makeScan()
      ..pointCloudOrigin = PointCloudOrigin.processedMesh
      ..pointCloud = PointCloud(
        positions: Float32List.fromList(const [
          0, 0, 0, //
          1, 0, 0, //
          0, 1, 0, //
          1, 1, 0, //
          0, 0, 1, //
          1, 0, 1, //
          0, 1, 1, //
          1, 1, 1,
        ]),
      );
    final report = CaptureReport.fromScan(scan);
    expect(
      report.pointCloudSummary,
      'Derived from the processed mesh (8 points), no confidence values.',
    );
    final words = pdfWords(await buildUncompressed(scan));
    for (final w in ['Point', 'cloud', 'Derived', 'mesh', 'confidence']) {
      expect(words, contains(w), reason: 'missing origin word "$w"');
    }
  });

  test('an unknown point-cloud origin prints "-" (old scans), never a guess',
      () async {
    // makeScan carries no pointCloudOrigin and no cloud: the row stays with
    // the honest dash, and no origin wording appears anywhere.
    final words = pdfWords(await buildUncompressed(makeScan()));
    expect(words, contains('Point'));
    expect(words, isNot(contains('Derived')));
    expect(words, isNot(contains('LiDAR-only')));
    // The typed summary is null too.
    expect(CaptureReport.fromScan(makeScan()).pointCloudSummary, isNull);
  });

  test('captureReportPdfFileName sanitizes the scan name', () {
    expect(
      captureReportPdfFileName('Review test scan'),
      'structura-report-Review_test_scan.pdf',
    );
    expect(
      captureReportPdfFileName('room/2: “east”'),
      'structura-report-room_2_east.pdf',
    );
    expect(
      captureReportPdfFileName('///'),
      'structura-report-scan.pdf',
    );
  });

  test(
      'the Accuracy section prints the measured room values and drops '
      'Keyframes', () async {
    final scan = makeScan(
      diagnosticsJson: '''
{
  "sessionStats": {"durationMs": 65000, "trackingMs": 10000, "depthMs": 2000},
  "counters": {"acquired": 100, "integrated": 90}
}
''',
      gravityAligned: true,
      loop: const ScanLoopInfo(
        closed: true,
        driftMeters: 0.11,
        pathMeters: 21.3,
      ),
      calibration: ScanCalibration(
        referenceMeters: 0.9,
        measuredMeters: 0.92,
        factor: 0.9 / 0.92,
        createdAt: DateTime(2026, 1, 1),
      ),
    );
    final words = pdfWords(await buildUncompressed(scan));

    // The section exists (same title the Report tab shows)…
    expect(words, contains('Accuracy'));
    // …wall flatness from the plane measurements…
    expect(words, contains('flatness'));
    expect(words, contains('RMS'));
    // …loop closure in context of the walk…
    expect(words, contains('Returned'));
    expect(words, contains('11'));
    expect(words, contains('21.3'));
    // …the real calibration error (0.92 m measured against 0.90 m)…
    expect(words, contains('+2.2%'));
    // …and the measured depth share (2000 ms of 10000 ms).
    expect(words, contains('20%'));

    // Keyframes are gone from the PDF for good.
    expect(words, isNot(contains('Keyframes')));
  });

  test(
      'the Accuracy section degrades honestly when nothing was measured, '
      'and frames without counters carry the Android footnote', () async {
    final scan = makeScan(diagnosticsJson: '{}');
    final words = pdfWords(await buildUncompressed(scan));

    expect(
      words.contains('Accuracy'),
      isTrue,
      reason: 'the section exists even when the values are dashes',
    );
    expect(words, contains('Loop'));
    expect(words, contains('checked'));
    expect(
      words.contains('performed'),
      isTrue,
      reason: 'open scans say the loop was never checked',
    );
    expect(words, contains('Scale'));
    expect(words, contains('verify.'));
    // Android footnote: the diagnostics carry no counters.
    expect(words, contains('Android.'));
  });

  group('span accuracy rows in the PDF (plan I03)', () {
    // The same hand-derived numbers as test/accuracy_spans_test.dart: two
    // control spans fit factor 1.05 exactly; the withheld checks carry
    // residuals +0.005 m (+0.250%) and -0.410 m (-10.250%), RMS 29.0 cm.
    final c1 = MeasuredSpan(
      tapeMeters: 2.100,
      scanMeters: 2.000,
      role: SpanRole.control,
      createdAt: DateTime(2026, 1, 1, 12),
    );
    final c2 = MeasuredSpan(
      tapeMeters: 3.150,
      scanMeters: 3.000,
      role: SpanRole.control,
      createdAt: DateTime(2026, 1, 1, 12, 1),
    );
    final k1 = MeasuredSpan(
      tapeMeters: 2.000,
      scanMeters: 1.900,
      role: SpanRole.check,
      createdAt: DateTime(2026, 1, 1, 12, 2),
      label: 'door leaf',
    );
    final k2 = MeasuredSpan(
      tapeMeters: 4.000,
      scanMeters: 4.200,
      role: SpanRole.check,
      createdAt: DateTime(2026, 1, 1, 12, 3),
    );

    test('two control + two withheld spans print the rows and the RMS line',
        () async {
      final words = pdfWords(
        await buildUncompressed(makeScan(spans: [c1, c2, k1, k2])),
      );
      // The scale fit and the verdict come from the SAME strings the Report
      // tab shows (CaptureReport.accuracySpanRows / .accuracyVerdict).
      for (final w in [
        'Scale',
        'fit',
        '×1.0500',
        'from',
        '2',
        'control',
        'spans',
      ]) {
        expect(words, contains(w), reason: 'missing scale-fit word "$w"');
      }
      for (final w in ['Control', 'span', 'tape', '2.100', 'diff', '+0.000']) {
        expect(words, contains(w), reason: 'missing control word "$w"');
      }
      for (final w in [
        'Check',
        '(withheld)',
        '1.900',
        '+0.005',
        '(+0.250%)',
        '(door',
        'leaf)',
        '4.200',
        '-0.410',
        '(-10.250%)',
      ]) {
        expect(words, contains(w), reason: 'missing check word "$w"');
      }
      for (final w in ['Checked', 'withheld', 'RMS', '29.0', 'cm.']) {
        expect(words, contains(w), reason: 'missing verdict word "$w"');
      }
    });

    test('fewer than two withheld spans print "not checked" and no RMS',
        () async {
      final words =
          pdfWords(await buildUncompressed(makeScan(spans: [c1, k1])));
      for (final w in ['Accuracy', 'not', 'checked', 'fewer', 'two']) {
        expect(words, contains(w), reason: 'missing verdict word "$w"');
      }
      // No positive verdict ("Checked with N withheld spans: RMS …") — note
      // the pre-existing wall-flatness row already contains the word "RMS",
      // so the absence is pinned on the verdict's own words and number.
      expect(words, isNot(contains('Checked')));
      expect(words, isNot(contains('29.0')));
    });

    test('the loop-seam line appears only when poses are stored', () async {
      const poses = [
        LoopSeamPose(x: 0, y: 0, z: 0),
        LoopSeamPose(x: 0.12, y: 0, z: 0),
      ];
      final withSeam =
          pdfWords(await buildUncompressed(makeScan(loopPoses: poses)));
      for (final w in [
        'Loop',
        'seam',
        'Ends',
        'were',
        '12',
        'cm',
        'method:',
        'first',
        'vs',
        'last',
        'stored',
        'camera',
        'pose',
        '(iPhone',
        'poses)',
        '(2',
        'poses).',
      ]) {
        expect(withSeam, contains(w), reason: 'missing seam word "$w"');
      }
      // A scan without poses prints no seam line at all — and, sharing the
      // row builder with every pre-feature scan, no accuracy row beyond the
      // sections that always existed.
      final without = pdfWords(await buildUncompressed(makeScan()));
      expect(without, isNot(contains('seam')));
      expect(without, isNot(contains('withheld')));
      expect(without, isNot(contains('×1.0500')));
    });
  });
}

/// Every literal string in the (uncompressed) PDF, in draw order.
/// package:pdf draws one word per text operator, so the result reads like a
/// word list of the document. Used only by these tests.
List<String> pdfWords(Uint8List bytes) {
  final text = latin1.decode(bytes);
  final literal = RegExp(r'\(((?:\\.|[^()\\])*)\)');
  return [
    for (final m in literal.allMatches(text)) _unescapePdfString(m.group(1)!),
  ];
}

String _unescapePdfString(String raw) => raw.replaceAllMapped(
      RegExp(r'\\([nrtbf()\\]|\d{1,3})'),
      (m) {
        final e = m.group(1)!;
        if (e.length == 1) {
          return const {
            'n': '\n',
            'r': '\r',
            't': '\t',
            'b': '\b',
            'f': '\f',
          }[e] ?? e;
        }
        return String.fromCharCode(int.parse(e, radix: 8));
      },
    );
