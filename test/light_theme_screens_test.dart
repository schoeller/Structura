import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:structura/model/scan.dart';
import 'package:structura/storage/scan_store.dart';
import 'package:structura/ui/diagnostics_screen.dart';
import 'package:structura/ui/home_screen.dart';
import 'package:structura/ui/recordings_panel.dart';
import 'package:structura/ui/theme.dart';

/// The light/dark theme pairing must never leave a screen's text unreadable:
/// every [Text] pumped on these screens resolves to a foreground colour whose
/// WCAG contrast ratio against the surface behind it is at least 3.0:1, in
/// BOTH [ThemeMode.light] and [ThemeMode.dark], and pumping must not throw
/// (a RenderFlex overflow throws in tests and would fail here too).
///
/// Disabled controls are skipped: muted-by-design disabled labels are exempt
/// from contrast requirements (as in WCAG 1.4.3) and already communicate
/// their state through the enabled/disabled styling.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory docs;
  late Directory storeRoot;

  setUp(() {
    docs = Directory.systemTemp.createTempSync('structura-light-theme-docs');
    storeRoot = Directory.systemTemp.createTempSync('structura-light-theme');
    ScanStore.setOverrideRoot(storeRoot);
  });

  tearDown(() {
    ScanStore.setOverrideRoot(null);
    for (final dir in [docs, storeRoot]) {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    }
  });

  File makeRecording(
    String session, {
    String name = 'frames.str1',
    bool complete = true,
    int frames = 3,
  }) {
    final dir = Directory(p.join(docs.path, 'recordings', session))
      ..createSync(recursive: true);
    final file = File(p.join(dir.path, name));
    file.writeAsBytesSync(List<int>.filled(256, 1));
    File(p.join(dir.path, 'frames.str1.meta.json')).writeAsStringSync(
      jsonEncode({'complete': complete, 'frames': frames}),
    );
    return file;
  }

  Scan makeScan() => Scan(
        id: 'light-theme-test-1',
        createdAt: DateTime(2026, 1, 1, 12, 30),
        quality: CaptureQuality.depthFromMotion,
        mesh: MeshData(
          positions: Float32List.fromList([0, 0, 0, 1, 0, 0, 0, 1, 0]),
          indices: Uint32List.fromList([0, 1, 2]),
        ),
        name: 'Light theme test scan',
      );

  MaterialApp themedApp(Widget home, ThemeMode mode) => MaterialApp(
        theme: lightTheme,
        darkTheme: structuraTheme,
        themeMode: mode,
        // Keyed by mode so switching iterations REMOUNTS the tree instead of
        // updating it in place — stateful initState seams (the recordings
        // panel's refresh observer) fire once per iteration.
        home: KeyedSubtree(key: ValueKey(mode), child: home),
      );

  // — contrast helpers —

  /// WCAG 2.x contrast ratio between two opaque colours.
  double contrastRatio(Color a, Color b) {
    final la = a.computeLuminance();
    final lb = b.computeLuminance();
    final lighter = math.max(la, lb);
    final darker = math.min(la, lb);
    return (lighter + 0.05) / (darker + 0.05);
  }

  /// The surface painted directly behind [context]: an opaque button fill
  /// (FilledButton paints its own background under its label), the nearest
  /// [Card] or [Dialog], or the scaffold background. Transparent fills
  /// (TextButton/OutlinedButton) are skipped — their labels sit on the
  /// enclosing surface.
  Color backgroundBehind(BuildContext context) {
    final theme = Theme.of(context);
    Color? resolved;
    context.visitAncestorElements((element) {
      final widget = element.widget;
      if (widget is Card) {
        resolved = widget.color ?? theme.cardTheme.color ?? theme.cardColor;
        return false;
      }
      if (widget is Dialog) {
        // This app does not set dialogTheme.backgroundColor, so dialogs paint
        // the scheme surface (ThemeData's own default).
        resolved = theme.dialogTheme.backgroundColor ?? theme.colorScheme.surface;
        return false;
      }
      if (widget is ButtonStyleButton) {
        // FilledButtons paint an opaque fill under their label; text and
        // outline buttons are transparent, so keep walking to the surface
        // that actually sits behind the label.
        Color? fill = widget.style?.backgroundColor?.resolve(const {});
        if (fill == null && widget is FilledButton) {
          fill = theme.filledButtonTheme.style?.backgroundColor
                  ?.resolve(const {}) ??
              theme.colorScheme.primary;
        }
        if (fill != null && fill.a > 0) {
          resolved = fill;
          return false;
        }
      }
      return true;
    });
    return resolved ?? theme.scaffoldBackgroundColor;
  }

  /// True when [context] sits inside a button that is currently disabled:
  /// such labels are muted on purpose and are exempt from the 3:1 check.
  bool insideDisabledButton(BuildContext context) {
    var disabled = false;
    context.visitAncestorElements((element) {
      final widget = element.widget;
      if (widget is ButtonStyleButton) {
        disabled = widget.onPressed == null && widget.onLongPress == null;
        return false;
      }
      if (widget is IconButton) {
        disabled = widget.onPressed == null && widget.onLongPress == null;
        return false;
      }
      return true;
    });
    return disabled;
  }

  /// Every visible [Text] must resolve to a foreground colour with at least
  /// 3:1 contrast against the surface behind it.
  void expectReadableText(WidgetTester tester, String label) {
    final failures = <String>[];
    for (final element in find.byType(Text).evaluate()) {
      final text = element.widget as Text;
      if (insideDisabledButton(element)) continue;
      final background = backgroundBehind(element);
      final style = DefaultTextStyle.of(element).style.merge(text.style);
      final declared = style.color;
      if (declared == null) {
        failures.add('"${text.data}" has no resolved foreground colour');
        continue;
      }
      final painted = Color.alphaBlend(declared, background);
      final ratio = contrastRatio(painted, background);
      if (ratio < 3.0) {
        failures.add(
          '"${text.data}" is ${ratio.toStringAsFixed(2)}:1 '
          '($declared on $background)',
        );
      }
    }
    expect(
      failures,
      isEmpty,
      reason: 'unreadable text on $label: ${failures.join('; ')}',
    );
  }

  // — screens —

  Future<void> pumpRecordingsPanel(WidgetTester tester, ThemeMode mode) async {
    Future<void>? initialRefresh;
    await tester.runAsync(() async {
      await tester.pumpWidget(
        themedApp(
          Scaffold(
            body: SingleChildScrollView(
              child: RecordingsPanel(
                directoryProvider: () async => docs,
                refreshObserver: (refresh) => initialRefresh = refresh,
              ),
            ),
          ),
          mode,
        ),
      );
      final refresh = initialRefresh;
      if (refresh == null) {
        throw StateError('RecordingsPanel did not start its initial refresh');
      }
      await refresh; // real directory I/O, same seam as recordings_panel_test
    });
    await tester.pumpAndSettle();
  }

  Future<void> pumpDiagnostics(WidgetTester tester, ThemeMode mode) async {
    await tester.pumpWidget(themedApp(const DiagnosticsScreen(), mode));
    // Fixed pumps, not pumpAndSettle: the embedded recordings panel resolves
    // its (caught) platform error within a frame or two, and an indeterminate
    // spinner — if any — would animate forever by design.
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
  }

  Future<void> pumpHome(WidgetTester tester, ThemeMode mode) async {
    // Real file I/O under the override root needs runAsync (same pattern as
    // test/home_screen_test.dart); querySupport() fails on a test host and is
    // honestly reported as unsupported.
    await tester.runAsync(() async {
      await ScanStore.save(makeScan());
      await tester.pumpWidget(themedApp(const HomeScreen(), mode));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();
  }

  testWidgets('recordings panel text is readable in light and dark',
      (tester) async {
    makeRecording('healthy', frames: 9);
    makeRecording(
      'partial',
      name: 'frames.str1.partial',
      complete: false,
      frames: 2,
    );

    for (final mode in [ThemeMode.light, ThemeMode.dark]) {
      await pumpRecordingsPanel(tester, mode);
      expect(tester.takeException(), isNull);
      expect(find.textContaining('INCOMPLETE'), findsOneWidget);
      expectReadableText(tester, 'RecordingsPanel/${mode.name}');
    }
  });

  testWidgets('diagnostics screen text is readable in light and dark',
      (tester) async {
    for (final mode in [ThemeMode.light, ThemeMode.dark]) {
      await pumpDiagnostics(tester, mode);
      expect(tester.takeException(), isNull);
      expect(find.text('Diagnostics'), findsOneWidget);
      expect(find.text('Frame recordings'), findsOneWidget);
      // Whichever way the embedded recordings panel resolves on the test host
      // (error line, empty state, or cards), everything it renders must be
      // readable; the dedicated recordings panel test covers card contents
      // deterministically through the directory seam.
      expectReadableText(tester, 'DiagnosticsScreen/${mode.name}');
    }
  });

  testWidgets('home screen text is readable in light and dark', (tester) async {
    for (final mode in [ThemeMode.light, ThemeMode.dark]) {
      await pumpHome(tester, mode);
      expect(tester.takeException(), isNull);
      expect(find.text('Light theme test scan'), findsOneWidget);
      expect(find.textContaining('tris'), findsOneWidget);
      expectReadableText(tester, 'HomeScreen/${mode.name}');
    }
  });
}
