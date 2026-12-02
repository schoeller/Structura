import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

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
  Scan makeScan() => Scan(
        id: 'review-test-1',
        createdAt: DateTime(2026, 1, 1, 12, 30),
        quality: CaptureQuality.depthFromMotion,
        name: 'Review test scan',
        mesh: MeshData(
          positions: Float32List.fromList(const [
            0, 0, 0, 1, 0, 0, 0, 1, 0, 1, 1, 0,
            0, 0, 1, 1, 0, 1, 0, 1, 1, 1, 1, 1,
          ]),
          indices: Uint32List.fromList(const [
            0, 1, 2, 1, 3, 2, 4, 6, 5, 5, 6, 7,
          ]),
        ),
        planes: [
          const ScanPlaneInfo(
            type: 'VERTICAL',
            cx: 0, cy: 1, cz: 0,
            nx: 0, ny: 0, nz: 1,
            extentX: 4, extentZ: 2.5,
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
        diagnosticsJson: '''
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
                      builder: (_) => ReviewScreen(scan: scan),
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

  testWidgets('light theme: both tab labels exist and Report shows the '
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
      find.text('approximate — measured from depth-from-motion capture'),
      findsOneWidget,
    );
    // Measured recommendation triggers (depth 20% of tracked, 15 dropped).
    expect(
      find.textContaining('Depth was available for only 20%'),
      findsOneWidget,
    );
    expect(find.textContaining('dropped 15 frames'), findsOneWidget);

    // Never-measured values are "—", not invented zeros.
    expect(find.text('—'), findsWidgets);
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

  testWidgets('Discard asks for confirmation first; cancelling keeps the '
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
}

class _Host {
  ReviewResult? result;
}
