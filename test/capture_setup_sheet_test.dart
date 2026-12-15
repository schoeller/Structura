import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/capture/capture_channel.dart';
import 'package:structura/capture/capture_preset.dart';
import 'package:structura/model/scan.dart';
import 'package:structura/ui/capture_setup_sheet.dart';

/// The pre-capture setup sheet: the Room/Object/Outdoor choice and the record
/// switch must reach `Start Scan` as a real [CapturePreset]; the capability
/// line is honest; and the layout survives a narrow screen with large text.
///
/// The capability query and geotag toggle are injected (the sheet takes both
/// as constructor handlers, like `RecordingsPanel`), so no platform channel
/// is ever touched. The harness also uses the DEFAULT light `MaterialApp`
/// theme on purpose: the sheet must be theme-agnostic.
void main() {
  CaptureSupport support(CaptureQuality q) => CaptureSupport(
        supported: q != CaptureQuality.unknown,
        quality: q,
      );

  /// Pumps a host app whose only button opens the sheet, opens it, and hands
  /// back the host so tests can read the popped result.
  Future<_SheetHost> pumpSheet(
    WidgetTester tester, {
    required Future<CaptureSupport> Function() querySupport,
    Future<GeotagToggleResult> Function()? toggleGeotag,
    double textScale = 1.0,
  }) async {
    final host = _SheetHost();
    await tester.pumpWidget(
      MaterialApp(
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
                  host.result = await showModalBottomSheet<CapturePreset>(
                    context: context,
                    isScrollControlled: true,
                    builder: (_) => CaptureSetupSheet(
                      querySupport: querySupport,
                      toggleGeotag: toggleGeotag,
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

  testWidgets('Room is the default and Start Scan pops a Room preset',
      (tester) async {
    final host = await pumpSheet(
      tester,
      querySupport: () async => support(CaptureQuality.depthFromMotion),
    );

    // The Android-only flatter-walls switch (visible under the default test
    // platform) pushes Start Scan below the default 800×600 fold — the same
    // scroll discipline the large-text layout tests use.
    await tester.ensureVisible(find.text('Start Scan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Start Scan'));
    await tester.pumpAndSettle();

    expect(host.result, const CapturePreset(mode: CaptureMode.room));
    expect(host.result?.record, isFalse);
  });

  testWidgets('picking Object pops an Object preset', (tester) async {
    final host = await pumpSheet(
      tester,
      querySupport: () async => support(CaptureQuality.depthFromMotion),
    );

    await tester.tap(find.text('Object'));
    await tester.pumpAndSettle();
    // The Android-only far-depth weight switch pushes Start Scan below the
    // default 800×600 fold when it is shown (in Object the tile is hidden)
    // — same scroll discipline as the first test.
    await tester.ensureVisible(find.text('Start Scan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Start Scan'));
    await tester.pumpAndSettle();

    expect(host.result, const CapturePreset(mode: CaptureMode.object));
  });

  testWidgets('the record switch is off by default and flips preset.record',
      (tester) async {
    final host = await pumpSheet(
      tester,
      querySupport: () async => support(CaptureQuality.depthFromMotion),
    );

    final recordTile = find.ancestor(
      of: find.text('Record frames'),
      matching: find.byType(SwitchListTile),
    );
    expect(tester.widget<SwitchListTile>(recordTile).value, isFalse);

    await tester.tap(find.text('Record frames'));
    await tester.pump();
    await tester.ensureVisible(find.text('Start Scan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Start Scan'));
    await tester.pumpAndSettle();

    expect(
      host.result,
      const CapturePreset(mode: CaptureMode.room, record: true),
    );
  });

  testWidgets('closing the sheet pops null — no capture starts',
      (tester) async {
    final host = await pumpSheet(
      tester,
      querySupport: () async => support(CaptureQuality.depthFromMotion),
    );

    await tester.tap(find.byTooltip('Close'));
    await tester.pumpAndSettle();

    expect(host.result, isNull);
  });

  testWidgets('capability label renders for LiDAR', (tester) async {
    await pumpSheet(
      tester,
      querySupport: () async => support(CaptureQuality.lidar),
    );
    expect(find.text('LiDAR'), findsOneWidget);
  });

  testWidgets('depth-from-motion is honestly labelled approximate',
      (tester) async {
    await pumpSheet(
      tester,
      querySupport: () async => support(CaptureQuality.depthFromMotion),
    );
    expect(
      find.text('Depth from motion — approximate geometry'),
      findsOneWidget,
    );
  });

  testWidgets('a failed capability query shows "Capability unknown"',
      (tester) async {
    await pumpSheet(
      tester,
      querySupport: () async => throw StateError('no channel in tests'),
    );
    expect(find.text('Capability unknown'), findsOneWidget);
  });

  testWidgets('geotag control reflects and flips the stored state',
      (tester) async {
    var calls = 0;
    await pumpSheet(
      tester,
      querySupport: () async => support(CaptureQuality.depthFromMotion),
      toggleGeotag: () async {
        calls++;
        return GeotagToggleResult.enabled;
      },
    );

    expect(find.text('Geotagging off'), findsOneWidget);
    await tester.tap(find.text('Geotagging off'));
    await tester.pumpAndSettle();

    expect(calls, 1);
    expect(find.text('Geotagging on'), findsOneWidget);
  });

  testWidgets(
      'refused location access keeps geotagging off, honestly — and '
      'explains where to allow it, inline, until access is granted',
      (tester) async {
    var attempts = 0;
    await pumpSheet(
      tester,
      querySupport: () async => support(CaptureQuality.depthFromMotion),
      toggleGeotag: () async => attempts++ == 0
          ? GeotagToggleResult.permissionDenied
          : GeotagToggleResult.enabled,
    );

    final notice = find.textContaining('Location access was not allowed');
    expect(notice, findsNothing);

    await tester.tap(find.text('Geotagging off'));
    await tester.pumpAndSettle();

    expect(find.text('Geotagging off'), findsOneWidget);
    // The refusal is stated beside the switch that stayed off, with the
    // Settings path of the platform the test runs as (Android), and the
    // old "permission denied" line is gone.
    expect(
      find.text(
        'Location access was not allowed — geotagging stays off. Allow it in '
        'Settings → Apps → Structura → Permissions.',
      ),
      findsOneWidget,
    );
    expect(find.text('Open Settings'), findsOneWidget);
    expect(
      find.text('Location permission denied — geotagging stays off.'),
      findsNothing,
    );

    // Once access is granted, the explanation leaves with the problem.
    await tester.ensureVisible(find.text('Geotagging off'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Geotagging off'));
    await tester.pumpAndSettle();

    expect(find.text('Geotagging on'), findsOneWidget);
    expect(notice, findsNothing);
    expect(find.text('Open Settings'), findsNothing);
  });

  testWidgets(
      'iOS: the sheet\'s inline refusal names the iOS Location Services '
      'path and opens Settings through the capture channel', (tester) async {
    const captureMethod = MethodChannel('structura/capture');
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(captureMethod, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'openAppSettings':
          return true;
        case 'requestAccess':
          return <Object?, Object?>{'status': 'granted'};
      }
      return null;
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(captureMethod, null);
    });

    await withTargetPlatform(TargetPlatform.iOS, () async {
      await pumpSheet(
        tester,
        querySupport: () async => support(CaptureQuality.lidar),
        toggleGeotag: () async => GeotagToggleResult.permissionDenied,
      );

      await tester.ensureVisible(find.text('Geotagging off'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Geotagging off'));
      await tester.pumpAndSettle();

      expect(
        find.text(
          'Location access was not allowed — geotagging stays off. Allow it '
          'in Settings → Privacy → Location Services → Structura.',
        ),
        findsOneWidget,
      );

      await tester.ensureVisible(find.text('Open Settings'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Open Settings'));
      await tester.pumpAndSettle();
      expect(calls.map((c) => c.method), ['openAppSettings']);
    });
  });

  testWidgets(
      'the home-screen refusal message and its "Open Settings" action '
      'share the sheet\'s wording', (tester) async {
    const captureMethod = MethodChannel('structura/capture');
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(captureMethod, (call) async {
      calls.add(call);
      return call.method == 'openAppSettings' ? true : null;
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(captureMethod, null);
    });

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => ScaffoldMessenger.of(context).showSnackBar(
                geotagToggleSnackBar(GeotagToggleResult.permissionDenied),
              ),
              child: const Text('refuse'),
            ),
          ),
        ),
      ),
    );

    await withTargetPlatform(TargetPlatform.iOS, () async {
      await tester.tap(find.text('refuse'));
      // Let the snackbar finish sliding in before tapping its action: one
      // plain frame to start the animation, then the time it takes.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();

      // The same line the sheet shows inline — the message comes from
      // one place — now on a snackbar everyone can see.
      expect(
        find.text(
          'Location access was not allowed — geotagging stays off. Allow it '
          'in Settings → Privacy → Location Services → Structura.',
        ),
        findsOneWidget,
      );
      expect(find.text('Open Settings'), findsOneWidget);

      await tester.tap(find.text('Open Settings'));
      await tester.pump();
      expect(calls.map((c) => c.method), ['openAppSettings']);

      // Only refusals carry the action: an ordinary toggle does not.
      await tester.pump(accessDeniedSnackBarDuration);
      await tester.pumpAndSettle();
    });
    expect(
      geotagToggleSnackBar(GeotagToggleResult.enabled).action,
      isNull,
    );
  });

  testWidgets('the expandable details row shows the real per-mode settings',
      (tester) async {
    await pumpSheet(
      tester,
      querySupport: () async => support(CaptureQuality.depthFromMotion),
    );

    // Collapsed by default.
    expect(find.textContaining('30 mm voxels'), findsNothing);

    await tester.tap(find.text('Room settings'));
    await tester.pumpAndSettle();
    expect(
      find.text('Walls, floors, corners · 30 mm voxels · up to 12 m'),
      findsOneWidget,
    );

    // Details follow the mode selection.
    await tester.tap(find.text('Object'));
    await tester.pumpAndSettle();
    expect(
      find.text('Small objects · 5 mm voxels · up to 2.5 m'),
      findsOneWidget,
    );
    expect(
      find.text('Walls, floors, corners · 30 mm voxels · up to 12 m'),
      findsNothing,
    );
  });

  testWidgets('no overflow at 360 dp wide with 1.6× text scale',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final host = await pumpSheet(
      tester,
      querySupport: () async => support(CaptureQuality.depthFromMotion),
      textScale: 1.6,
    );

    // Exercise the tallest state: details expanded.
    await tester.tap(find.text('Room settings'));
    await tester.pumpAndSettle();

    // The Start button is below the fold at this scale — reachable by
    // scrolling, and it still pops the preset.
    await tester.ensureVisible(find.text('Start Scan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Start Scan'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(host.result, const CapturePreset(mode: CaptureMode.room));
  });

  testWidgets('a third Outdoor segment exists and pops an Outdoor preset',
      (tester) async {
    final host = await pumpSheet(
      tester,
      querySupport: () async => support(CaptureQuality.depthFromMotion),
    );

    expect(find.text('Outdoor'), findsOneWidget);

    await tester.tap(find.text('Outdoor'));
    await tester.pumpAndSettle();
    // The caveat + geotag tip rows push Start Scan below the sheet's fold —
    // scroll it into view before tapping (same discipline as the 360 dp
    // layout tests).
    await tester.ensureVisible(find.text('Start Scan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Start Scan'));
    await tester.pumpAndSettle();

    expect(host.result, const CapturePreset(mode: CaptureMode.outdoor));
    expect(host.result?.label, 'Outdoor');
  });

  testWidgets('the honest outdoor caveat appears only for Outdoor',
      (tester) async {
    await pumpSheet(
      tester,
      querySupport: () async => support(CaptureQuality.depthFromMotion),
    );

    expect(find.text(captureOutdoorCaveat), findsNothing);

    await tester.tap(find.text('Outdoor'));
    await tester.pumpAndSettle();
    expect(find.text(captureOutdoorCaveat), findsOneWidget);

    // Back to the indoor modes: the caveat goes away — their ranges match
    // what the hardware delivers, so there is nothing to disclaim.
    await tester.tap(find.text('Room'));
    await tester.pumpAndSettle();
    expect(find.text(captureOutdoorCaveat), findsNothing);

    await tester.tap(find.text('Object'));
    await tester.pumpAndSettle();
    expect(find.text(captureOutdoorCaveat), findsNothing);
  });

  testWidgets(
      'the geotag tip appears only for Outdoor while geotagging is off, '
      'and the existing switch clears it', (tester) async {
    await pumpSheet(
      tester,
      querySupport: () async => support(CaptureQuality.depthFromMotion),
      toggleGeotag: () async => GeotagToggleResult.enabled,
    );

    expect(find.text(captureOutdoorGeotagHint), findsNothing);

    await tester.tap(find.text('Outdoor'));
    await tester.pumpAndSettle();
    expect(find.text(captureOutdoorGeotagHint), findsOneWidget);
    // The SAME geotag switch sits beside the tip — no second control.
    expect(find.text('Geotagging off'), findsOneWidget);

    // Turning geotagging on (the one shared toggle) retires the tip.
    await tester.tap(find.text('Geotagging off'));
    await tester.pumpAndSettle();
    expect(find.text('Geotagging on'), findsOneWidget);
    expect(find.text(captureOutdoorGeotagHint), findsNothing);
  });

  testWidgets('the outdoor details row shows the real settings',
      (tester) async {
    await pumpSheet(
      tester,
      querySupport: () async => support(CaptureQuality.depthFromMotion),
    );

    await tester.tap(find.text('Outdoor'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Outdoor settings'));
    await tester.pumpAndSettle();

    expect(
      find.text(
        'Roads, buildings, bridges, pits, sheet-pile walls · '
        '50 mm voxels · up to 12 m',
      ),
      findsOneWidget,
    );
  });

  testWidgets(
      'Outdoor with caveat, geotag tip and details lays out at '
      '360 dp / 1.6× text scale', (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final host = await pumpSheet(
      tester,
      querySupport: () async => support(CaptureQuality.depthFromMotion),
      textScale: 1.6,
    );

    // The tallest Outdoor state: caveat + geotag tip visible AND the details
    // row expanded. The chips wrap instead of clipping; nothing overflows.
    await tester.tap(find.text('Outdoor'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Outdoor settings'));
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text('Start Scan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Start Scan'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(host.result, const CapturePreset(mode: CaptureMode.outdoor));
  });

  // ── experimental flatter-walls switch: Room + Android only ────────────────

  testWidgets(
      'the flatter-walls switch exists only for Room on Android, and leaves '
      'with the mode', (tester) async {
    await withTargetPlatform(TargetPlatform.android, () async {
      await pumpSheet(
        tester,
        querySupport: () async => support(CaptureQuality.depthFromMotion),
      );

      // Room is the default: the switch is there, with its honest caveat.
      expect(find.text(captureFlatWallsTitle), findsOneWidget);
      expect(find.text(captureFlatWallsSubtitle), findsOneWidget);

      // Object: gone.
      await tester.tap(find.text('Object'));
      await tester.pumpAndSettle();
      expect(find.text(captureFlatWallsTitle), findsNothing);

      // Outdoor: still gone.
      await tester.tap(find.text('Outdoor'));
      await tester.pumpAndSettle();
      expect(find.text(captureFlatWallsTitle), findsNothing);

      // Back to Room: it returns (fresh — see the reset test below).
      await tester.tap(find.text('Room'));
      await tester.pumpAndSettle();
      expect(find.text(captureFlatWallsTitle), findsOneWidget);
    });
  });

  testWidgets('the flatter-walls switch does not exist on iOS', (tester) async {
    await withTargetPlatform(TargetPlatform.iOS, () async {
      await pumpSheet(
        tester,
        querySupport: () async => support(CaptureQuality.lidar),
      );

      expect(find.text(captureFlatWallsTitle), findsNothing);
      expect(find.text(captureFlatWallsSubtitle), findsNothing);
    });
  });

  testWidgets('toggling the flatter-walls switch flips preset.flatWalls',
      (tester) async {
    await withTargetPlatform(TargetPlatform.android, () async {
      final host = await pumpSheet(
        tester,
        querySupport: () async => support(CaptureQuality.depthFromMotion),
      );

      final flatTile = find.ancestor(
        of: find.text(captureFlatWallsTitle),
        matching: find.byType(SwitchListTile),
      );
      expect(tester.widget<SwitchListTile>(flatTile).value, isFalse);

      await tester.tap(find.text(captureFlatWallsTitle));
      await tester.pump();
      expect(tester.widget<SwitchListTile>(flatTile).value, isTrue);

      await tester.ensureVisible(find.text('Start Scan'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Start Scan'));
      await tester.pumpAndSettle();

      expect(
        host.result,
        const CapturePreset(
          mode: CaptureMode.room,
          flatWalls: true,
        ),
      );
      expect(host.result?.flatWalls, isTrue);
    });
  });

  testWidgets('switching to Object resets an opted-in flatter-walls flag',
      (tester) async {
    await withTargetPlatform(TargetPlatform.android, () async {
      final host = await pumpSheet(
        tester,
        querySupport: () async => support(CaptureQuality.depthFromMotion),
      );

      // Opt in while Room is selected…
      await tester.tap(find.text(captureFlatWallsTitle));
      await tester.pump();

      // …leave Room and come back: the opt-in is gone, not silently carried.
      await tester.tap(find.text('Object'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Room'));
      await tester.pumpAndSettle();

      final flatTile = find.ancestor(
        of: find.text(captureFlatWallsTitle),
        matching: find.byType(SwitchListTile),
      );
      expect(tester.widget<SwitchListTile>(flatTile).value, isFalse);

      await tester.ensureVisible(find.text('Start Scan'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Start Scan'));
      await tester.pumpAndSettle();

      expect(host.result?.flatWalls, isFalse);
    });
  });

  testWidgets(
      'the sheet with the flatter-walls switch visible lays out at '
      '360 dp / 1.6× text scale', (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await withTargetPlatform(TargetPlatform.android, () async {
      final host = await pumpSheet(
        tester,
        querySupport: () async => support(CaptureQuality.depthFromMotion),
        textScale: 1.6,
      );

      expect(find.text(captureFlatWallsTitle), findsOneWidget);

      await tester.ensureVisible(find.text('Start Scan'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Start Scan'));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(host.result, const CapturePreset(mode: CaptureMode.room));
    });
  });

  // ── experimental live object fitting switch: Room + Android or iOS ────────

  testWidgets(
      'the live-fitting switch exists only for Room on Android, and leaves '
      'with the mode', (tester) async {
    await withTargetPlatform(TargetPlatform.android, () async {
      final host = await pumpSheet(
        tester,
        querySupport: () async => support(CaptureQuality.depthFromMotion),
      );

      // Room is the default: the switch is there, with its honest caveat.
      expect(find.text(captureLiveVectorizeTitle), findsOneWidget);
      expect(find.text(captureLiveVectorizeSubtitle), findsOneWidget);

      // Object: gone.
      await tester.tap(find.text('Object'));
      await tester.pumpAndSettle();
      expect(find.text(captureLiveVectorizeTitle), findsNothing);

      // Outdoor: still gone.
      await tester.tap(find.text('Outdoor'));
      await tester.pumpAndSettle();
      expect(find.text(captureLiveVectorizeTitle), findsNothing);

      // Back to Room: it returns (fresh — see the reset test below).
      await tester.tap(find.text('Room'));
      await tester.pumpAndSettle();
      expect(find.text(captureLiveVectorizeTitle), findsOneWidget);

      // Nothing was ever popped with the flag on.
      await tester.ensureVisible(find.text('Start Scan'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Start Scan'));
      await tester.pumpAndSettle();
      expect(host.result?.liveVectorize, isFalse);
    });
  });

  testWidgets(
      'the live-fitting switch exists on iOS for Room — not for Object, and '
      'flatter walls stays Android-only', (tester) async {
    await withTargetPlatform(TargetPlatform.iOS, () async {
      final host = await pumpSheet(
        tester,
        querySupport: () async => support(CaptureQuality.lidar),
      );

      // Room is the default: the live switch is there on iOS, with the same
      // platform-neutral caveat as on Android…
      expect(find.text(captureLiveVectorizeTitle), findsOneWidget);
      expect(find.text(captureLiveVectorizeSubtitle), findsOneWidget);

      // …while the flatter-walls switch (an Android scan-engine strategy)
      // never appears.
      expect(find.text(captureFlatWallsTitle), findsNothing);
      expect(find.text(captureFlatWallsSubtitle), findsNothing);

      // Live fitting stays Room-only on iOS, as on Android.
      await tester.tap(find.text('Object'));
      await tester.pumpAndSettle();
      expect(find.text(captureLiveVectorizeTitle), findsNothing);

      // An iOS opt-in reaches the popped preset, exactly like on Android.
      await tester.ensureVisible(find.text('Room'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Room'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text(captureLiveVectorizeTitle));
      await tester.pumpAndSettle();
      await tester.tap(find.text(captureLiveVectorizeTitle));
      await tester.pump();
      await tester.ensureVisible(find.text('Start Scan'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Start Scan'));
      await tester.pumpAndSettle();

      expect(
        host.result,
        const CapturePreset(
          mode: CaptureMode.room,
          liveVectorize: true,
        ),
      );
    });
  });

  testWidgets('toggling the live-fitting switch flips preset.liveVectorize',
      (tester) async {
    await withTargetPlatform(TargetPlatform.android, () async {
      final host = await pumpSheet(
        tester,
        querySupport: () async => support(CaptureQuality.depthFromMotion),
      );

      final liveTile = find.ancestor(
        of: find.text(captureLiveVectorizeTitle),
        matching: find.byType(SwitchListTile),
      );
      expect(tester.widget<SwitchListTile>(liveTile).value, isFalse);

      // Both experimental switches sit above it — scroll the live one into
      // view before tapping (same discipline as the Start Scan taps).
      await tester.ensureVisible(find.text(captureLiveVectorizeTitle));
      await tester.pumpAndSettle();
      await tester.tap(find.text(captureLiveVectorizeTitle));
      await tester.pump();
      expect(tester.widget<SwitchListTile>(liveTile).value, isTrue);

      await tester.ensureVisible(find.text('Start Scan'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Start Scan'));
      await tester.pumpAndSettle();

      expect(
        host.result,
        const CapturePreset(
          mode: CaptureMode.room,
          liveVectorize: true,
        ),
      );
      expect(host.result?.liveVectorize, isTrue);
    });
  });

  testWidgets('switching to Object resets an opted-in live-fitting flag',
      (tester) async {
    await withTargetPlatform(TargetPlatform.android, () async {
      final host = await pumpSheet(
        tester,
        querySupport: () async => support(CaptureQuality.depthFromMotion),
      );

      // Opt in while Room is selected…
      await tester.ensureVisible(find.text(captureLiveVectorizeTitle));
      await tester.pumpAndSettle();
      await tester.tap(find.text(captureLiveVectorizeTitle));
      await tester.pump();

      // …leave Room and come back: the opt-in is gone, not silently carried.
      // The sheet is scrolled down to the live switch — bring the chips back
      // into view before tapping them.
      await tester.ensureVisible(find.text('Object'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Object'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Room'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Room'));
      await tester.pumpAndSettle();

      final liveTile = find.ancestor(
        of: find.text(captureLiveVectorizeTitle),
        matching: find.byType(SwitchListTile),
      );
      expect(tester.widget<SwitchListTile>(liveTile).value, isFalse);

      await tester.ensureVisible(find.text('Start Scan'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Start Scan'));
      await tester.pumpAndSettle();

      expect(host.result?.liveVectorize, isFalse);
    });
  });

  testWidgets(
      'the sheet with both experimental switches visible lays out at '
      '360 dp / 1.6× text scale', (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await withTargetPlatform(TargetPlatform.android, () async {
      final host = await pumpSheet(
        tester,
        querySupport: () async => support(CaptureQuality.depthFromMotion),
        textScale: 1.6,
      );

      expect(find.text(captureFlatWallsTitle), findsOneWidget);
      expect(find.text(captureLiveVectorizeTitle), findsOneWidget);

      await tester.ensureVisible(find.text('Start Scan'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Start Scan'));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(host.result, const CapturePreset(mode: CaptureMode.room));
    });
  });

  // ── Android far-depth weight switch: Room and Outdoor, Android only ──────

  testWidgets(
      'the far-depth weight switch is shown on Android for Room and '
      'Outdoor (hidden for Object), ON when the sheet opens',
      (tester) async {
    await withTargetPlatform(TargetPlatform.android, () async {
      await pumpSheet(
        tester,
        querySupport: () async => support(CaptureQuality.depthFromMotion),
      );

      bool tileValue() => tester
          .widget<SwitchListTile>(
            find.ancestor(
              of: find.text(captureDistanceWeightTitle),
              matching: find.byType(SwitchListTile),
            ),
          )
          .value;

      // Room is the default: the switch is there, ON, with its honest
      // caveat (not validated on a device).
      expect(find.text(captureDistanceWeightTitle), findsOneWidget);
      expect(find.text(captureDistanceWeightSubtitle), findsOneWidget);
      expect(tileValue(), isTrue);

      // Object hides the tile: that preset caps depth at 2.5 m and the
      // weight band starts at 4 m, so the switch can change nothing in an
      // Object scan.
      await tester.tap(find.text('Object'));
      await tester.pumpAndSettle();
      expect(find.text(captureDistanceWeightTitle), findsNothing);
      expect(find.text(captureDistanceWeightSubtitle), findsNothing);

      // Outdoor shows it again, still ON.
      await tester.tap(find.text('Outdoor'));
      await tester.pumpAndSettle();
      expect(find.text(captureDistanceWeightTitle), findsOneWidget);
      expect(find.text(captureDistanceWeightSubtitle), findsOneWidget);
      expect(tileValue(), isTrue);
    });
  });

  testWidgets(
      'toggling the far-depth weight switch flips preset.distanceWeight',
      (tester) async {
    await withTargetPlatform(TargetPlatform.android, () async {
      final host = await pumpSheet(
        tester,
        querySupport: () async => support(CaptureQuality.depthFromMotion),
      );

      final weightTile = find.ancestor(
        of: find.text(captureDistanceWeightTitle),
        matching: find.byType(SwitchListTile),
      );
      expect(tester.widget<SwitchListTile>(weightTile).value, isTrue);

      // The weight tile is the last one in the sheet: at the default
      // 800×600 it opens below the fold — bring it into view before
      // tapping (same discipline as the Start Scan taps).
      await tester.ensureVisible(find.text(captureDistanceWeightTitle));
      await tester.pumpAndSettle();
      await tester.tap(find.text(captureDistanceWeightTitle));
      await tester.pump();
      expect(tester.widget<SwitchListTile>(weightTile).value, isFalse);

      await tester.ensureVisible(find.text('Start Scan'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Start Scan'));
      await tester.pumpAndSettle();

      // OFF is the only state that reaches the start call; ON (the
      // default) sends nothing, so it is not distinguishable here.
      expect(host.result?.distanceWeight, isFalse);
      expect(
        host.result,
        const CapturePreset(
          mode: CaptureMode.room,
          distanceWeight: false,
        ),
      );
    });
  });

  testWidgets(
      'a mode change leaves the far-depth weight choice alone',
      (tester) async {
    await withTargetPlatform(TargetPlatform.android, () async {
      final host = await pumpSheet(
        tester,
        querySupport: () async => support(CaptureQuality.depthFromMotion),
      );

      final weightTile = find.ancestor(
        of: find.text(captureDistanceWeightTitle),
        matching: find.byType(SwitchListTile),
      );

      // Turn the default OFF while Room is selected. The tile is the last
      // one in the sheet: below the fold at the default 800×600 — bring it
      // into view before tapping.
      await tester.ensureVisible(find.text(captureDistanceWeightTitle));
      await tester.pumpAndSettle();
      await tester.tap(find.text(captureDistanceWeightTitle));
      await tester.pump();
      expect(tester.widget<SwitchListTile>(weightTile).value, isFalse);

      // …leave Room (Object hides the tile) and come back: still OFF.
      // Unlike the Room-only experimental switches, the weight is never
      // reset — the choice survives a mode change, so it is what the
      // popped preset carries. The sheet is scrolled down to the tile —
      // bring the chips back into view before tapping them.
      await tester.ensureVisible(find.text('Object'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Object'));
      await tester.pumpAndSettle();
      expect(find.text(captureDistanceWeightTitle), findsNothing);

      await tester.ensureVisible(find.text('Room'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Room'));
      await tester.pumpAndSettle();
      expect(tester.widget<SwitchListTile>(weightTile).value, isFalse);

      await tester.ensureVisible(find.text('Start Scan'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Start Scan'));
      await tester.pumpAndSettle();

      expect(host.result?.distanceWeight, isFalse);
    });
  });

  testWidgets('the far-depth weight switch does not exist on iOS',
      (tester) async {
    await withTargetPlatform(TargetPlatform.iOS, () async {
      await pumpSheet(
        tester,
        querySupport: () async => support(CaptureQuality.lidar),
      );

      expect(find.text(captureDistanceWeightTitle), findsNothing);
      expect(find.text(captureDistanceWeightSubtitle), findsNothing);
    });
  });

  testWidgets(
      'the far-depth weight switch does not exist off Android (the web '
      'guard shares the same branch)', (tester) async {
    // kIsWeb is a compile-time constant a VM test cannot exercise, so this
    // pins only the `defaultTargetPlatform == android` half of the
    // `!kIsWeb &&` guard, with a non-Android desktop platform forcing the
    // same false branch; the `!kIsWeb` conjunct is untested by
    // construction. Same coverage discipline as the flatter-walls switch.
    await withTargetPlatform(TargetPlatform.linux, () async {
      await pumpSheet(
        tester,
        querySupport: () async => support(CaptureQuality.unknown),
      );

      expect(find.text(captureDistanceWeightTitle), findsNothing);
      expect(find.text(captureDistanceWeightSubtitle), findsNothing);
    });
  });
}

/// Holds the sheet's popped result across pumps.
class _SheetHost {
  CapturePreset? result;
}

/// Runs [body] with the debug target platform pinned to [platform], ALWAYS
/// restoring the override before the body ends: the test binding checks its
/// "foundation debug variable changed by the test" invariant when the test
/// body returns — before `addTearDown` teardowns run — so the reset has to
/// happen here.
Future<void> withTargetPlatform(
  TargetPlatform platform,
  Future<void> Function() body,
) async {
  debugDefaultTargetPlatformOverride = platform;
  try {
    await body();
  } finally {
    debugDefaultTargetPlatformOverride = null;
  }
}
