import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/ui/theme.dart';

/// WCAG-style contrast ratio between two colours (1.0 – 21.0). 4.5 is the
/// AA threshold for normal body text.
double contrastRatio(Color a, Color b) {
  final la = a.computeLuminance();
  final lb = b.computeLuminance();
  return (math.max(la, lb) + 0.05) / (math.min(la, lb) + 0.05);
}

void main() {
  group('theme palette', () {
    test('exposes a light and a dark ThemeData', () {
      expect(structuraTheme.brightness, Brightness.dark);
      expect(lightTheme.brightness, Brightness.light);
    });

    test('light theme text is readable on its surfaces', () {
      final light = lightTheme.colorScheme;
      expect(
        contrastRatio(light.onSurface, light.surface),
        greaterThanOrEqualTo(4.5),
      );
      // The scaffold background is where most text actually lands.
      expect(
        contrastRatio(light.onSurface, lightTheme.scaffoldBackgroundColor),
        greaterThanOrEqualTo(4.5),
      );
    });

    test('dark theme text is readable on its surfaces', () {
      final dark = structuraTheme.colorScheme;
      expect(
        contrastRatio(dark.onSurface, dark.surface),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        contrastRatio(
          dark.onSurface,
          structuraTheme.scaffoldBackgroundColor,
        ),
        greaterThanOrEqualTo(4.5),
      );
    });
  });

  group('ThemeMode.system', () {
    testWidgets('follows the platform brightness', (tester) async {
      // Restore the default once the test ends so other suites are unaffected.
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);

      // The exact MaterialApp configuration main.dart uses.
      await tester.pumpWidget(
        MaterialApp(
          theme: lightTheme,
          darkTheme: structuraTheme,
          themeMode: ThemeMode.system,
          home: const Scaffold(body: SizedBox.shrink()),
        ),
      );

      Brightness scaffoldBrightness() =>
          Theme.of(tester.element(find.byType(Scaffold))).brightness;

      tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
      await tester.pumpAndSettle();
      expect(scaffoldBrightness(), Brightness.dark);

      tester.platformDispatcher.platformBrightnessTestValue = Brightness.light;
      await tester.pumpAndSettle();
      expect(scaffoldBrightness(), Brightness.light);
    });
  });
}
