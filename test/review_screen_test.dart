import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:structura/model/capture_report.dart';
import 'package:structura/model/scan.dart';
import 'package:structura/storage/scan_store.dart';
import 'package:structura/ui/review_screen.dart';
import 'package:structura/ui/theme.dart';

/// The post-capture review screen: two tabs (3D viewport + measured-facts
/// Report), honest "—" for never-measured values, no layout overflow at
/// 360 dp / 1.6 text scale in both themes, and bottom actions that pop the
/// typed [ReviewResult]. Discard asks for confirmation before deleting via
/// the real [ScanStore] against an override root.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('structura-review-test');
    ScanStore.setOverrideRoot(tmp);
  });

  tearDown(() async {
    ScanStore.setOverrideRoot(null);
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  /// A small in-memory scan: unit-cube mesh, one plane, a geotag, and a
  /// diagnostics payload with session stats + counters (no depthStats, no
  /// cameraConfig — those must render as "—").
  Scan makeScan({
    bool gravityAligned = false,
    List<ScanPlaneInfo>? planes,
    ScanLoopInfo? loop,
    String? diagnosticsJson,
  }) =>
      Scan(
        id: 'review-test-1',
        createdAt: DateTime(2026, 1, 1, 12, 30),
        quality: CaptureQuality.depthFromMotion,
        name: 'Review test scan',
        gravityAligned: gravityAligned,
        loop: loop,
        mesh: MeshData(
          positions: Float32List.fromList(const [
            0,
            0,
            0,
            1,
            0,
            0,
            0,
            1,
            0,
            1,
            1,
            0,
            0,
            0,
            1,
            1,
            0,
            1,
            0,
            1,
            1,
            1,
            1,
            1,
          ]),
          indices: Uint32List.fromList(const [
            0,
            1,
            2,
            1,
            3,
            2,
            4,
            6,
            5,
            5,
            6,
            7,
          ]),
        ),
        planes: planes ??
            [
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
    "failedFrames": 5}
}
''',
      );

  /// Pumps a host whose only button pushes [ReviewScreen] and captures the
  /// popped result — the same contract the capture screen will rely on.
  Future<_Host> pumpHost(
    WidgetTester tester, {
    required ThemeData theme,
    required Scan scan,
    bool canContinue = false,
    double textScale = 1.0,
    Size? screenSize,
  }) async {
    final host = _Host();
    if (screenSize != null) {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = screenSize;
      addTearDown(tester.view.reset);
    }
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: FilledButton(
                onPressed: () async {
                  host.result = await Navigator.push<ReviewResult>(
                    context,
                    MaterialPageRoute<ReviewResult>(
                      builder: (_) => ReviewScreen(
                        scan: scan,
                        canContinue: canContinue,
                      ),
                    ),
                  );
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    return host;
  }

  Future<void> openReportTab(WidgetTester tester) async {
    await tester.tap(find.text('Report'));
    await tester.pumpAndSettle();
  }

  /// Mocks the review-bundle platform channel: `export` resolves with
  /// [exportResult] (null = the user dismissed the folder picker), `appInfo`
  /// with an empty map. [exportThrows] simulates a native write failure.
  void mockBundleChannel({
    Object? exportResult = const {
      'folderName': 'Downloads',
      'fileName': 'x.zip',
    },
    Object Function()? exportThrows,
  }) {
    const channel = MethodChannel('structura/review_bundle');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'exportReviewBundle':
          if (exportThrows != null) throw exportThrows();
          return exportResult;
        case 'appInfo':
          return const <String, String>{};
      }
      return null;
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });
  }

  /// Opens the export sheet from the review screen's toolbar action and waits
  /// for it — the sheet is a modal route, so pump-and-settle is enough.
  Future<void> openExportSheet(WidgetTester tester) async {
    await tester.tap(find.byTooltip('Export review bundle'));
    await tester.pumpAndSettle();
    expect(find.text('Export review bundle'), findsOneWidget); // sheet title
    expect(find.text('Choose folder and save'), findsOneWidget);
  }

  /// Runs the export to its snackbar: taps the primary button, then pumps
  /// with real-time windows (buildReviewBundle may touch isolates/disk) until
  /// the result message lands — the same alternate-pump pattern the discard
  /// test uses for real I/O.
  Future<void> finishSheetAndAwait(WidgetTester tester, String message) async {
    await tester.ensureVisible(find.text('Choose folder and save'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Choose folder and save'));
    await tester.runAsync(() async {
      var waited = 0;
      while (find.text(message).evaluate().isEmpty && waited < 60) {
        await tester.pump(const Duration(milliseconds: 50));
        await Future<void>.delayed(const Duration(milliseconds: 25));
        waited++;
      }
    });
    await tester.pumpAndSettle();
  }

  testWidgets(
      'light theme: both tab labels exist and Report shows the '
      'measured numbers with "—" for the missing ones', (tester) async {
    await pumpHost(tester, theme: lightTheme, scan: makeScan());

    expect(find.text('3D'), findsOneWidget);
    expect(find.text('Report'), findsOneWidget);
    // 3D tab: the depth-from-motion badge is honest about the technique.
    expect(find.text('Approximate geometry'), findsOneWidget);

    await openReportTab(tester);
    // Measured values, formatted (m:ss clock, thousands separators, metres).
    expect(find.text('1:05'), findsOneWidget); // session duration
    expect(find.text('1,234'), findsOneWidget); // frames acquired
    expect(find.text('12'), findsWidgets); // triangles + drops total split
    expect(find.text('GPS · ±3.0 m'), findsOneWidget);
    expect(find.text('1.00 × 1.00 × 1.00 m'), findsOneWidget);
    expect(
      find.text('Bounding box (all points)'),
      findsOneWidget,
      reason: 'the bounding box is labelled as the all-points extent',
    );
    expect(
      find.text('approximate — measured from depth-from-motion capture'),
      findsOneWidget,
    );
    // Measured recommendation triggers (depth 20% of tracked, 15 dropped).
    expect(
      find.textContaining('Depth was available for only 20%'),
      findsOneWidget,
    );
    expect(find.textContaining('dropped 15 frames'), findsOneWidget);
    // The Accuracy section, from the same measured values the PDF prints.
    expect(find.text('Accuracy'), findsOneWidget);
    expect(find.textContaining('mm RMS'), findsOneWidget);
    expect(find.text('Loop check'), findsOneWidget);
    expect(
      find.text('No loop check performed (scan did not return to its start).'),
      findsOneWidget,
    );
    expect(find.text('Scale'), findsOneWidget);
    // The scale line shows twice: the Accuracy row AND the scale-check
    // recommendation (both print the same honest status).
    expect(
      find.text(
        'Scale not checked — measure a known length in the viewer to verify.',
      ),
      findsNWidgets(2),
    );
    expect(find.text('Depth usable (share of tracked time)'), findsOneWidget);
    expect(find.text('20%'), findsOneWidget); // 2000 ms of 10000 ms
    // The Keyframes row is gone for good (it could never be filled).
    expect(find.text('Keyframes'), findsNothing);
    // This scan HAS counters, so the Android-only footnote does not apply.
    expect(
      find.text('Some pipeline counters are only recorded on Android.'),
      findsNothing,
    );

    // Never-measured values are "—", not invented zeros.
    expect(find.text('—'), findsWidgets);
  });

  testWidgets(
      'Accuracy section: floor tilt, wall-to-wall spans, loop closure and '
      'the Android counters footnote', (tester) async {
    // A gravity-aligned scan with a tilted floor, two opposing walls, a
    // closed loop — and diagnostics WITHOUT counters (iOS-style).
    final scan = makeScan(
      gravityAligned: true,
      loop: const ScanLoopInfo(
        closed: true,
        driftMeters: 0.12,
        pathMeters: 18.4,
      ),
      planes: const [
        ScanPlaneInfo(
          type: 'HORIZONTAL_UPWARD',
          cx: 0.5, cy: 0, cz: 0.5,
          nx: 0.0349, ny: 0.9994, nz: 0, // ≈ 2° off level
          extentX: 4, extentZ: 4, polygonVertices: 0,
        ),
        ScanPlaneInfo(
          type: 'VERTICAL',
          cx: -0.5, cy: 0.5, cz: 0.5,
          nx: 1, ny: 0, nz: 0,
          extentX: 4, extentZ: 4, polygonVertices: 0,
        ),
        ScanPlaneInfo(
          type: 'VERTICAL',
          cx: 1.5, cy: 0.5, cz: 0.5,
          nx: -1, ny: 0, nz: 0,
          extentX: 4, extentZ: 4, polygonVertices: 0,
        ),
      ],
      diagnosticsJson: '{"sessionStats": {"durationMs": 65000, '
          '"trackingMs": 10000, "depthMs": 2000}}',
    );
    await pumpHost(tester, theme: lightTheme, scan: scan);
    await openReportTab(tester);

    // Floor tilt is measured and printed with the degree value.
    expect(find.text('Floor tilt'), findsOneWidget);
    expect(find.text('2.0°'), findsOneWidget);
    // Two opposing walls: one span row (planes at x=-0.5 and x=+1.5).
    expect(find.text('Wall to wall'), findsOneWidget);
    expect(find.text('2.00 m ± 0 mm'), findsOneWidget);
    // Closed loop: the seam offset in context of the walk.
    expect(find.text('Loop check'), findsOneWidget);
    expect(
      find.text('Returned to start: ends were 12 cm apart after 18.4 m '
          'walked.'),
      findsOneWidget,
    );
    // No counters in the diagnostics → the platform footnote explains why.
    expect(
      find.text('Some pipeline counters are only recorded on Android.'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('dark theme: same tab labels and measured Report content',
      (tester) async {
    await pumpHost(tester, theme: structuraTheme, scan: makeScan());

    expect(find.text('3D'), findsOneWidget);
    expect(find.text('Report'), findsOneWidget);
    expect(find.text('Approximate geometry'), findsOneWidget);

    await openReportTab(tester);
    expect(find.text('1:05'), findsOneWidget);
    expect(find.text('1,234'), findsOneWidget);
    expect(find.text('GPS · ±3.0 m'), findsOneWidget);
    expect(find.text('—'), findsWidgets);
  });

  testWidgets('no layout overflow at 360 dp with 1.6 text scale, both tabs',
      (tester) async {
    await pumpHost(
      tester,
      theme: lightTheme,
      scan: makeScan(),
      textScale: 1.6,
      screenSize: const Size(360, 640),
    );

    // 3D tab
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    // Report tab
    await openReportTab(tester);
    expect(find.text('Session duration'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Done pops with ReviewResult.done', (tester) async {
    final host = await pumpHost(tester, theme: lightTheme, scan: makeScan());

    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();

    expect(host.result, ReviewResult.done);
    expect(find.byType(ReviewScreen), findsNothing);
  });

  testWidgets('Scan Again pops with ReviewResult.scanAgain', (tester) async {
    final host = await pumpHost(tester, theme: lightTheme, scan: makeScan());

    await tester.tap(find.text('Scan Again'));
    await tester.pumpAndSettle();

    expect(host.result, ReviewResult.scanAgain);
    expect(find.byType(ReviewScreen), findsNothing);
  });

  testWidgets(
      'canContinue shows the prominent Continue scanning action with the '
      'checkpoint line, and it pops ReviewResult.continueScanning',
      (tester) async {
    final host = await pumpHost(
      tester,
      theme: lightTheme,
      scan: makeScan(),
      canContinue: true,
    );

    expect(find.text('Continue scanning'), findsOneWidget);
    expect(
      find.text('The camera stays on until you choose Done or Discard.'),
      findsOneWidget,
    );

    await tester.tap(find.text('Continue scanning'));
    await tester.pumpAndSettle();

    expect(host.result, ReviewResult.continueScanning);
    expect(find.byType(ReviewScreen), findsNothing);
  });

  testWidgets(
      'without a live checkpoint the Continue scanning action and the '
      'checkpoint line are not shown at all', (tester) async {
    await pumpHost(tester, theme: lightTheme, scan: makeScan());

    expect(find.text('Continue scanning'), findsNothing);
    expect(
      find.text('The camera stays on until you choose Done or Discard.'),
      findsNothing,
    );
  });

  testWidgets(
      'system back asks "Finish and keep this scan?" — staying keeps the '
      'review, confirming pops ReviewResult.done', (tester) async {
    final host = await pumpHost(tester, theme: lightTheme, scan: makeScan());

    // The AppBar back arrow (maybePop) hits the PopScope: a confirmation
    // dialog asks instead of silently picking an outcome.
    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    expect(find.text('Finish and keep this scan?'), findsOneWidget);
    expect(host.result, isNull);

    // Staying: the review remains, no result.
    await tester.tap(find.text('Stay in review'));
    await tester.pumpAndSettle();
    expect(find.byType(ReviewScreen), findsOneWidget);
    expect(host.result, isNull);

    // Asking again and confirming: Done — finish and keep the scan.
    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text('Done'),
      ),
    );
    await tester.pumpAndSettle();
    expect(host.result, ReviewResult.done);
    expect(find.byType(ReviewScreen), findsNothing);
  });

  testWidgets(
      'Discard asks for confirmation first; cancelling keeps the '
      'scan, confirming deletes it and pops ReviewResult.discarded',
      (tester) async {
    final scan = makeScan();
    // Real file I/O under the override root needs runAsync — fake-clock
    // pumps cannot complete it (same pattern as home_screen_test).
    await tester.runAsync(() async {
      await ScanStore.save(scan);
      expect(await ScanStore.list(), hasLength(1));
    });

    final host = await pumpHost(tester, theme: lightTheme, scan: scan);

    await tester.tap(find.byTooltip('Discard scan'));
    await tester.pumpAndSettle();
    expect(find.text('Discard this scan?'), findsOneWidget);

    // Cancel keeps everything.
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(host.result, isNull);
    expect(find.byType(ReviewScreen), findsOneWidget);
    await tester.runAsync(() async {
      expect(await ScanStore.list(), hasLength(1));
    });

    // Confirm deletes the scan from the store, then pops the result. Inside
    // runAsync: the tap starts the dialog's pop transition (driven by
    // pumped frames), whose completion triggers the real file I/O — so pump
    // and wait on real time together until the result arrives.
    await tester.tap(find.byTooltip('Discard scan'));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.text('Discard'));
      var waited = 0;
      while (host.result == null && waited < 60) {
        await tester.pump(const Duration(milliseconds: 50));
        await Future<void>.delayed(const Duration(milliseconds: 25));
        waited++;
      }
    });
    await tester.pumpAndSettle();

    expect(host.result, ReviewResult.discarded);
    expect(find.byType(ReviewScreen), findsNothing);
    await tester.runAsync(() async {
      expect(await ScanStore.list(), isEmpty);
    });
  });

  testWidgets(
      'a double tap on Discard opens exactly ONE confirmation dialog',
      (tester) async {
    final host = await pumpHost(tester, theme: lightTheme, scan: makeScan());

    // Two taps with no pump between them: the tooltip button is still on
    // screen until the next build, so the second tap really reaches it.
    await tester.tap(find.byTooltip('Discard scan'));
    await tester.tap(find.byTooltip('Discard scan'));
    await tester.pumpAndSettle();

    // Before the guard a second, stacked dialog sat on top of the first;
    // cancelling the visible one then revealed the one underneath.
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('Discard this scan?'), findsOneWidget);
    expect(find.text('Cancel'), findsOneWidget);

    // Cancel closes it — and no second dialog is left underneath.
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byType(ReviewScreen), findsOneWidget);
    expect(host.result, isNull);

    // The guard is released: Discard asks again afterwards.
    await tester.tap(find.byTooltip('Discard scan'));
    await tester.pumpAndSettle();
    expect(find.text('Discard this scan?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets(
      'export: toolbar action opens the sheet; completing it builds '
      'and saves via the channel, showing a Saved snackbar', (tester) async {
    mockBundleChannel();
    await pumpHost(tester, theme: lightTheme, scan: makeScan());

    await openExportSheet(tester);
    await tester.enterText(find.byType(TextField), 'far wall is doubled');
    await finishSheetAndAwait(tester, 'Saved x.zip to Downloads');

    expect(find.text('Saved x.zip to Downloads'), findsOneWidget);
    // The busy spinner is gone — the toolbar action is back.
    expect(find.byTooltip('Export review bundle'), findsOneWidget);
  });

  testWidgets('export: dismissing the sheet exports nothing', (tester) async {
    var exportCalls = 0;
    const channel = MethodChannel('structura/review_bundle');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'export') exportCalls++;
      return null;
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    await pumpHost(tester, theme: lightTheme, scan: makeScan());
    await openExportSheet(tester);
    await tester.tap(find.byTooltip('Close'));
    await tester.pumpAndSettle();

    expect(find.byType(ReviewScreen), findsOneWidget);
    expect(find.textContaining('Saved'), findsNothing);
    expect(exportCalls, 0);
  });

  testWidgets(
      'export: dismissing the folder picker reports "Export '
      'cancelled" and leaves the screen usable', (tester) async {
    mockBundleChannel(exportResult: null);
    await pumpHost(tester, theme: lightTheme, scan: makeScan());

    await openExportSheet(tester);
    await finishSheetAndAwait(tester, 'Export cancelled');

    expect(find.text('Export cancelled'), findsOneWidget);
    expect(find.byType(ReviewScreen), findsOneWidget);
  });

  testWidgets(
      'export: a native failure reports "Could not export" instead '
      'of crashing or hanging', (tester) async {
    mockBundleChannel(
      exportThrows: () =>
          PlatformException(code: 'exportFailed', message: 'cannot write'),
    );
    await pumpHost(tester, theme: lightTheme, scan: makeScan());

    await openExportSheet(tester);
    await finishSheetAndAwait(tester, 'Could not export: cannot write');

    expect(find.text('Could not export: cannot write'), findsOneWidget);
    expect(find.byType(ReviewScreen), findsOneWidget);
    expect(find.byTooltip('Export review bundle'), findsOneWidget);
  });

  testWidgets(
      'PDF export: the action exists next to (not instead of) the review '
      'bundle export', (tester) async {
    await pumpHost(tester, theme: lightTheme, scan: makeScan());

    expect(find.byTooltip('Export PDF report'), findsOneWidget);
    expect(find.byTooltip('Export review bundle'), findsOneWidget);
  });

  testWidgets(
      'PDF export: tapping the action asks about GPS location first (the '
      'bundle sheet\'s opt-in), then builds a PDF and hands a .pdf file '
      'to the save channel, then reports the Saved snackbar', (tester) async {
    final calls = <MethodCall>[];
    const channel = MethodChannel('structura/review_bundle');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'exportReviewBundle') {
        calls.add(call);
        return const {'folderName': 'Downloads', 'fileName': 'report.pdf'};
      }
      return null;
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    await pumpHost(tester, theme: lightTheme, scan: makeScan());

    await tester.tap(find.byTooltip('Export PDF report'));
    // The busy spinner is up while the ask sheet shows — it animates
    // forever, so settle with fixed pumps, never pumpAndSettle.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400)); // sheet fully up
    // The location ask comes first, before anything is built or handed to
    // the native saver — and the switch is the bundle sheet's: present,
    // off by default (this scan HAS a geotag, so it is enabled).
    expect(find.text('Export PDF report'), findsOneWidget); // sheet title
    expect(find.text('Include GPS location'), findsOneWidget);
    expect(
      tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
      isFalse,
    );
    expect(calls, isEmpty); // nothing exported yet

    await tester.tap(find.text('Build PDF'));
    await tester.runAsync(() async {
      var waited = 0;
      while (calls.isEmpty && waited < 120) {
        await tester.pump(const Duration(milliseconds: 50));
        await Future<void>.delayed(const Duration(milliseconds: 25));
        waited++;
      }
    });
    await tester.pumpAndSettle();

    // One hand-off to the native saver: a .pdf under the sanitized scan name.
    expect(calls, hasLength(1));
    final args = calls.single.arguments! as Map<Object?, Object?>;
    expect(args['suggestedName'], 'structura-report-Review_test_scan.pdf');
    final bytes = args['bytes'] as Uint8List;
    expect(String.fromCharCodes(bytes.take(5)), '%PDF-');

    expect(find.text('Saved report.pdf to Downloads'), findsOneWidget);
    // The screen stays; the busy spinner is gone and both actions are back.
    expect(find.byType(ReviewScreen), findsOneWidget);
    expect(find.byTooltip('Export PDF report'), findsOneWidget);
    expect(find.byTooltip('Export review bundle'), findsOneWidget);
  });

  testWidgets(
      'PDF export: the location switch toggles on with a geotag '
      '(off by default)', (tester) async {
    mockBundleChannel();
    await pumpHost(tester, theme: lightTheme, scan: makeScan());

    await tester.tap(find.byTooltip('Export PDF report'));
    await tester.pump(); // ask sheet pushes (spinner animates above it)
    await tester.pump(const Duration(milliseconds: 400)); // sheet fully up

    // With a geotag: enabled, off by default, and it toggles.
    final withGeo = find.byType(SwitchListTile);
    expect(tester.widget<SwitchListTile>(withGeo).onChanged, isNotNull);
    expect(tester.widget<SwitchListTile>(withGeo).value, isFalse);
    await tester.tap(withGeo);
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.widget<SwitchListTile>(withGeo).value, isTrue);

    // Confirming with the switch ON builds and saves the PDF as usual.
    await tester.tap(find.text('Build PDF'));
    await tester.runAsync(() async {
      var waited = 0;
      while (find.textContaining('Saved').evaluate().isEmpty && waited < 120) {
        await tester.pump(const Duration(milliseconds: 50));
        await Future<void>.delayed(const Duration(milliseconds: 25));
        waited++;
      }
    });
    await tester.pumpAndSettle();
    expect(find.textContaining('Saved'), findsOneWidget);
  });

  testWidgets(
      'PDF export: the location switch is off and disabled without a '
      'geotag, and the export still goes through', (tester) async {
    mockBundleChannel();
    final bare = makeScan();
    bare.geo = null;
    await pumpHost(tester, theme: lightTheme, scan: bare);

    await tester.tap(find.byTooltip('Export PDF report'));
    await tester.pump(); // ask sheet pushes
    await tester.pump(const Duration(milliseconds: 400)); // sheet fully up

    // The honest "No location recorded" — never a control that promises
    // something the scan does not have.
    final disabled = tester.widget<SwitchListTile>(find.byType(SwitchListTile));
    expect(disabled.value, isFalse);
    expect(disabled.onChanged, isNull);
    expect(find.text('No location recorded'), findsOneWidget);

    // The export still goes through without the location.
    await tester.tap(find.text('Build PDF'));
    await tester.runAsync(() async {
      var waited = 0;
      while (find.textContaining('Saved').evaluate().isEmpty && waited < 120) {
        await tester.pump(const Duration(milliseconds: 50));
        await Future<void>.delayed(const Duration(milliseconds: 25));
        waited++;
      }
    });
    await tester.pumpAndSettle();
    expect(find.textContaining('Saved'), findsOneWidget);
  });

  testWidgets(
      'PDF export: dismissing the location ask exports nothing and leaves '
      'the screen usable', (tester) async {
    var exportCalls = 0;
    const channel = MethodChannel('structura/review_bundle');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'exportReviewBundle') exportCalls++;
      return null;
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    await pumpHost(tester, theme: lightTheme, scan: makeScan());
    await tester.tap(find.byTooltip('Export PDF report'));
    await tester.pump(); // ask sheet pushes (spinner above it)
    await tester.pump(const Duration(milliseconds: 400)); // sheet fully up
    expect(find.text('Include GPS location'), findsOneWidget);

    // Close affordance on the ask sheet: pop null, nothing built.
    await tester.tap(find.byTooltip('Close'));
    await tester.pump(); // sheet pop begins; the busy flag clears with it
    await tester.pumpAndSettle();

    expect(find.byType(ReviewScreen), findsOneWidget);
    expect(find.textContaining('Saved'), findsNothing);
    expect(exportCalls, 0);
    expect(find.byTooltip('Export PDF report'), findsOneWidget);
  });

  testWidgets(
      'PDF export: a build failure reports "Could not export PDF" and '
      'does not navigate', (tester) async {
    final host = await pumpHost(tester, theme: lightTheme, scan: makeScan());

    // Swap in a failing builder — no native code involved in the failure.
    // The stub must accept the location opt-in the screen now passes.
    final state = tester.state(find.byType(ReviewScreen));
    (state as dynamic).pdfBuilder =
        (CaptureReport report, {
          Uint8List? previewPng,
          String? scanName,
          DateTime? createdAt,
          bool includeLocation = false,
        }) =>
            throw StateError('boom');

    await tester.tap(find.byTooltip('Export PDF report'));
    await tester.pump(); // ask sheet pushes
    await tester.pump(const Duration(milliseconds: 400)); // sheet fully up
    await tester.tap(find.text('Build PDF'));
    await tester.runAsync(() async {
      var waited = 0;
      while (find.textContaining('Could not export PDF').evaluate().isEmpty &&
          waited < 120) {
        await tester.pump(const Duration(milliseconds: 50));
        await Future<void>.delayed(const Duration(milliseconds: 25));
        waited++;
      }
    });
    await tester.pumpAndSettle();

    expect(find.textContaining('Could not export PDF'), findsOneWidget);
    expect(find.byType(ReviewScreen), findsOneWidget);
    expect(host.result, isNull);
    expect(find.byTooltip('Export PDF report'), findsOneWidget);
  });

  testWidgets(
      'a double tap on the outcome buttons pops exactly one route — '
      'Done, Scan Again and Continue scanning are one-shot', (tester) async {
    // Scan Again, tapped twice in the same frame: the review pops with its
    // result ONCE — the base route underneath must survive.
    var host = await pumpHost(tester, theme: lightTheme, scan: makeScan());
    await tester.tap(find.text('Scan Again'));
    await tester.tap(find.text('Scan Again'));
    await tester.pumpAndSettle();
    expect(host.result, ReviewResult.scanAgain);
    expect(find.byType(ReviewScreen), findsNothing);
    expect(find.text('open'), findsOneWidget);

    // Done, tapped twice.
    host = await pumpHost(tester, theme: lightTheme, scan: makeScan());
    await tester.tap(find.text('Done'));
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(host.result, ReviewResult.done);
    expect(find.byType(ReviewScreen), findsNothing);
    expect(find.text('open'), findsOneWidget);

    // Continue scanning, tapped twice (a live-checkpoint review).
    host = await pumpHost(
      tester,
      theme: lightTheme,
      scan: makeScan(),
      canContinue: true,
    );
    await tester.tap(find.text('Continue scanning'));
    await tester.tap(find.text('Continue scanning'));
    await tester.pumpAndSettle();
    expect(host.result, ReviewResult.continueScanning);
    expect(find.byType(ReviewScreen), findsNothing);
    expect(find.text('open'), findsOneWidget);
  });

  testWidgets(
      'Discard of a SAVED scan whose delete fails shows the error and does '
      'NOT pop discarded (no deletion promised)', (tester) async {
    final scan = makeScan();
    await tester.runAsync(() async {
      await ScanStore.save(scan);
      expect(await ScanStore.list(), hasLength(1));
    });
    final scanDir = Directory(p.join(tmp.path, scan.id));

    final host = await pumpHost(tester, theme: lightTheme, scan: scan);

    // Make the saved scan's directory undeletable for real: without write
    // permission on the directory, removing its children fails with a
    // genuine FileSystemException (Linux). Restored in a finally so the
    // suite's teardown can still clean up.
    await tester.runAsync(() => Process.run('chmod', <String>['500', scanDir.path]));
    var restored = false;
    Future<void> restore() async {
      if (restored) return;
      restored = true;
      await tester.runAsync(
        () => Process.run('chmod', <String>['755', scanDir.path]),
      );
    }

    await tester.tap(find.byTooltip('Discard scan'));
    await tester.pumpAndSettle();
    expect(find.text('Discard this scan?'), findsOneWidget);

    try {
      await tester.runAsync(() async {
        await tester.tap(find.text('Discard'));
        var waited = 0;
        while (find.textContaining('Could not delete').evaluate().isEmpty &&
            waited < 120) {
          await tester.pump(const Duration(milliseconds: 50));
          await Future<void>.delayed(const Duration(milliseconds: 25));
          waited++;
        }
      });
      await tester.pumpAndSettle();

      // The failure is surfaced, the review STAYS UP, nothing was popped —
      // `discarded` would have promised a deletion that never happened.
      expect(find.textContaining('Could not delete'), findsOneWidget);
      expect(find.byType(ReviewScreen), findsOneWidget);
      expect(host.result, isNull);
      await tester.runAsync(() async {
        expect(await ScanStore.list(), hasLength(1)); // still saved
      });
    } finally {
      await restore();
    }
  });

  testWidgets(
      'Discard of an UNSAVED scan (nothing on disk) still pops discarded',
      (tester) async {
    final host = await pumpHost(tester, theme: lightTheme, scan: makeScan());

    await tester.tap(find.byTooltip('Discard scan'));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.text('Discard'));
      var waited = 0;
      while (host.result == null && waited < 60) {
        await tester.pump(const Duration(milliseconds: 50));
        await Future<void>.delayed(const Duration(milliseconds: 25));
        waited++;
      }
    });
    await tester.pumpAndSettle();

    // ScanStore.delete no-ops for a scan that was never saved — "nothing
    // to delete" — so the discard still completes.
    expect(host.result, ReviewResult.discarded);
    expect(find.byType(ReviewScreen), findsNothing);
  });
}

class _Host {
  ReviewResult? result;
}
