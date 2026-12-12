import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/model/capture_report.dart';
import 'package:structura/model/scan.dart';
import 'package:structura/storage/scan_store.dart';
import 'package:structura/ui/viewer_screen.dart';
import 'package:structura/vectorize/plane_objects.dart';
import 'package:structura/vectorize/persistence.dart';
import 'package:vector_math/vector_math_64.dart';

/// The fitted planes' `standing` — an honest firm/doubtful support verdict
/// derived at display time from the facts an object already carries.
///
/// The rule and its thresholds come from ONE real scan (iPhone 15 Pro,
/// "Room_2"): the fitter reported 21 objects where only 7 were substantial,
/// so the plain per-class counts overstated what was measured. Standing is
/// a label on measured support — never a deletion, never a fitter change,
/// never written to disk.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  /// A minimal final-pass object with the given support numbers.
  PrimitiveObject obj({
    VectorClass cls = VectorClass.wall,
    int inliers = 15536,
    double confidence = 0.63,
    bool provisional = false,
  }) =>
      PrimitiveObject(
        id: 'probe',
        cls: cls,
        kind: PrimitiveKind.plane,
        normal: Vector3(0, -1, 0),
        d: 1.0,
        frame: PrimitiveFrame.fromNormal(
          Vector3(0, -1, 0),
          Vector3(0, 1.0, 0),
        ),
        outline: [
          Vector3(-1, 1, -1),
          Vector3(1, 1, -1),
          Vector3(1, 1, 1),
          Vector3(-1, 1, 1),
        ],
        inlierCount: inliers,
        inlierRatio: 0.9,
        extentCovered: 0.9,
        rmsMm: 10,
        confidence: confidence,
        provisional: provisional,
        sourcePass: FitSource.finalPass,
        fittedMesh: FittedMesh.processed,
        bboxExtent: Vector3(2, 2, 0.01),
      );

  group('the standing rule (support = points AND confidence)', () {
    test('a substantial plane stands firm', () {
      // The measured scan's biggest wall: 15,536 points, confidence 0.63.
      expect(
        planeStanding(obj(inliers: 15536, confidence: 0.63)),
        PlaneStanding.firm,
      );
      expect(
        planeStandingMarker(obj(inliers: 15536, confidence: 0.63)),
        isNull,
        reason: 'a firm object carries no marker',
      );
    });

    test('the WEAKEST substantial plane of the measured scan still stands '
        'firm (the rule must not doubt real walls)', () {
      // 1,594 points / 0.62 — the 7th substantial plane on "Room_2".
      // The WEAKEST substantial plane of the measured scan must stay firm.
      expect(
        planeStanding(obj(inliers: 1594, confidence: 0.62)),
        PlaneStanding.firm,
      );
    });

    test('the weak tail of the measured scan stands doubtful, with the '
        'point count as the dominating reason', () {
      // The misreported "ceiling": 162 points, confidence 0.03.
      final ceiling = obj(
        cls: VectorClass.ceiling,
        inliers: 162,
        confidence: 0.0303,
      );
      expect(planeStanding(ceiling), PlaneStanding.doubtful);
      expect(planeStandingMarker(ceiling), 'doubtful — only 162 points');

      // The "ground" that lay 0.97 m above the real floor: 196 points.
      expect(
        planeStandingMarker(
          obj(cls: VectorClass.ground, inliers: 196, confidence: 0.0488),
        ),
        'doubtful — only 196 points',
      );
    });

    test('boundaries: exactly at both thresholds is firm, one point below '
        'is doubtful', () {
      expect(
        planeStanding(
          obj(
            inliers: kPlaneStandingMinInliers,
            confidence: kPlaneStandingMinConfidence,
          ),
        ),
        PlaneStanding.firm,
      );
      final byPoints = obj(inliers: kPlaneStandingMinInliers - 1);
      expect(planeStanding(byPoints), PlaneStanding.doubtful);
      expect(planeStandingMarker(byPoints), 'doubtful — only 999 points');
      final byConfidence =
          obj(confidence: kPlaneStandingMinConfidence - 0.01);
      expect(planeStanding(byConfidence), PlaneStanding.doubtful);
    });

    test('enough points but thin confidence is still doubtful — support is '
        'BOTH numbers', () {
      final o = obj(inliers: 5000, confidence: 0.10);
      expect(planeStanding(o), PlaneStanding.doubtful);
      expect(planeStandingMarker(o), 'doubtful — confidence 0.10 low');
    });

    test('the reason is the point count while points are below the bar, and '
        'confidence only for a thin fit with plenty of points', () {
      // Sub-threshold points dominate, however low the confidence is.
      expect(
        planeStandingDoubtReason(obj(inliers: 100, confidence: 0.20)),
        'only 100 points',
      );
      expect(
        planeStandingDoubtReason(obj(inliers: 452, confidence: 0.09)),
        'only 452 points',
      );
      // Enough points but a poor fit: confidence explains the doubt.
      expect(
        planeStandingDoubtReason(obj(inliers: 5000, confidence: 0.10)),
        'confidence 0.10 low',
      );
    });

    test('missing fields degrade to the stated safe default: doubtful', () {
      // The tolerant reader turns missing numbers into 0, and 0 support is
      // doubtful — doubt, never invented confidence.
      final o = PrimitiveObject.fromJson(const {'id': 'worn'});
      expect(o.inlierCount, 0);
      expect(o.confidence, 0.0);
      expect(planeStanding(o), PlaneStanding.doubtful);
      expect(planeStandingMarker(o), 'doubtful — only 0 points');
    });

    test('a non-finite confidence never reads as firm', () {
      expect(
        planeStanding(obj(inliers: 20000, confidence: double.nan)),
        PlaneStanding.doubtful,
      );
    });

    test('provisional objects carry NO standing — live fits are labelled '
        'provisional, not graded', () {
      final o = obj(inliers: 100000, confidence: 1.0, provisional: true);
      expect(planeStanding(o), isNull);
      expect(planeStandingMarker(o), isNull);
      expect(
        planeStandingDoubtReason(o),
        anyOf(isA<String>(), isEmpty),
        reason: 'the reason helper is never consulted for provisional',
      );
    });
  });

  group('the report wording (Accuracy section)', () {
    Scan scanWith(List<PrimitiveObject> objects) => Scan(
          id: 'standing-1',
          createdAt: DateTime.utc(2026, 1, 1, 12, 30),
          quality: CaptureQuality.lidar,
          name: 'Standing probe',
          gravityAligned: true,
          mesh: MeshData(
            positions: Float32List.fromList(
              [0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1],
            ),
            indices: Uint32List.fromList([0, 1, 2, 0, 1, 3]),
          ),
          primitives: objects,
        );

    test('doubtful objects are counted separately and their rows carry the '
        'marker with the dominating reason', () {
      final report = CaptureReport.fromScan(
        scanWith([
          obj(cls: VectorClass.ground, inliers: 6488, confidence: 0.59),
          obj(inliers: 150, confidence: 0.10),
          obj(cls: VectorClass.ceiling, inliers: 162, confidence: 0.03),
        ]),
      );
      expect(
        report.vectorSummary,
        '3 vector objects (planes): 1 ground, 1 walls (1 doubtful), '
        '1 ceilings (1 doubtful), 0 sheet-pile candidates, 0 unclassified',
      );
      expect(
        report.vectorRows[1].value,
        contains('doubtful — only 150 points'),
      );
      expect(
        report.vectorRows[2].value,
        contains('doubtful — only 162 points'),
      );
      expect(
        report.vectorRows[0].value,
        isNot(contains('doubtful')),
        reason: 'the firm ground keeps the plain wording',
      );
    });

    test('a scan whose objects ALL stand firm keeps the bare counts — no '
        'split, nothing to flag', () {
      final report = CaptureReport.fromScan(
        scanWith([
          obj(cls: VectorClass.ground, inliers: 6488, confidence: 0.59),
          obj(inliers: 15536, confidence: 0.63),
        ]),
      );
      expect(
        report.vectorSummary,
        '2 vector objects (planes): 1 ground, 1 walls, '
        '0 sheet-pile candidates, 0 unclassified',
      );
      expect(report.vectorSummary, isNot(contains(' firm')));
      expect(report.vectorSummary, isNot(contains('doubtful')));
    });

    test('a scan with ZERO objects is unchanged: no summary, no rows', () {
      final report = CaptureReport.fromScan(scanWith(const []));
      expect(report.vectorSummary, isNull);
      expect(report.vectorRows, isEmpty);
    });

    test('a provisional object is labelled provisional and never graded', () {
      final report = CaptureReport.fromScan(
        scanWith([obj(inliers: 12, confidence: 0.05, provisional: true)]),
      );
      expect(
        report.vectorSummary,
        '1 vector objects (planes): 0 ground, 1 walls (1 provisional), '
        '0 sheet-pile candidates, 0 unclassified',
      );
      final row = report.vectorRows.single;
      expect(row.value, startsWith('provisional · 12 inliers'));
      expect(row.value, isNot(contains('doubtful')));
      expect(row.value, isNot(contains('firm')));
    });
  });

  group('the viewer object list', () {
    late Directory tmp;
    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('structura-standing-ui');
      ScanStore.setOverrideRoot(tmp);
    });
    tearDown(() async {
      ScanStore.setOverrideRoot(null);
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    Scan viewerScan(List<PrimitiveObject> objects, String id) => Scan(
          id: id,
          createdAt: DateTime.utc(2026, 1, 1, 12, 30),
          quality: CaptureQuality.lidar,
          name: 'Standing viewer probe',
          gravityAligned: true,
          mesh: MeshData(
            positions: Float32List.fromList(
              [0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1],
            ),
            indices: Uint32List.fromList([0, 1, 2, 0, 1, 3]),
          ),
          primitives: objects,
        );

    testWidgets(
        'shows the doubtful marker on a doubtful object and none on a firm '
        'one', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: ViewerScreen(
            scan: viewerScan(
              [
                obj(cls: VectorClass.ground, inliers: 2000, confidence: 0.60),
                obj(inliers: 150, confidence: 0.10),
              ],
              'standing-viewer',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Vector objects (2)'));
      await tester.pumpAndSettle();

      // Exactly one marker in the list, and it names the dominating reason.
      expect(find.textContaining('doubtful'), findsOneWidget);
      expect(
        find.textContaining('doubtful — only 150 points'),
        findsOneWidget,
      );
      // The firm row's subtitle is the plain state + extent, no standing
      // (the helper's default extentCovered is 0.9 → "90% extent").
      expect(find.text('final · 90% extent'), findsOneWidget);
    });

    testWidgets('a provisional object never shows a standing', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: ViewerScreen(
            scan: viewerScan(
              [obj(inliers: 12, confidence: 0.05, provisional: true)],
              'standing-viewer-live',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Vector objects (1)'));
      await tester.pumpAndSettle();

      expect(find.textContaining('doubtful'), findsNothing);
      expect(find.textContaining('provisional'), findsWidgets);
    });
  });
}
