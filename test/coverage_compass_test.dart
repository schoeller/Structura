import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/ui/coverage_compass.dart';
import 'package:structura/ui/theme.dart';

/// The coverage compass: pure logic (largest gap, relative bearing, gap side,
/// guidance sentence, display rotation) and the [CoverageCompass] widget.
void main() {
  group('largestGap', () {
    test('finds the lowest-scoring sector and its centre bearing', () {
      final gap = largestGap([0.9, 0.8, 0.7, 0.6, 0.5, 0.4, 0.3, 0.9]);
      expect(gap.sector, 6);
      expect(gap.bearing, 6 * 45.0 + 22.5); // 292.5
    });

    test('ties resolve to the first (lowest) index', () {
      final gap = largestGap([1.0, 0.2, 0.2, 1.0, 1.0, 1.0, 1.0, 1.0]);
      expect(gap.sector, 1);
      expect(gap.bearing, 67.5);
    });

    test('all-equal scores pick sector 0', () {
      final gap = largestGap(List<double>.filled(8, 0.5));
      expect(gap.sector, 0);
      expect(gap.bearing, 22.5);
    });
  });

  group('relativeBearing', () {
    test('identity and straight angles', () {
      expect(relativeBearing(22.5, 22.5), 0);
      expect(relativeBearing(67.5, 0), 67.5);
      expect(relativeBearing(0, 90), -90);
    });

    test('wrap-around at 360', () {
      expect(relativeBearing(350, 10), -20);
      expect(relativeBearing(10, 350), 20);
      expect(relativeBearing(100, 350), 110);
      expect(relativeBearing(0, 315), 45);
    });

    test('boundary values: ±180 normalise to +180 (range is (-180, +180])',
        () {
      expect(relativeBearing(180, 0), 180);
      expect(relativeBearing(0, 180), 180);
      expect(relativeBearing(270, 90), 180);
      expect(relativeBearing(90, 270), 180);
    });
  });

  group('gapSide', () {
    test('|rel| < 45 → ahead', () {
      expect(gapSide(0), GapSide.ahead);
      expect(gapSide(44.9), GapSide.ahead);
      expect(gapSide(-44.9), GapSide.ahead);
    });

    test('rel ≥ 45 and < 135 → right', () {
      expect(gapSide(45), GapSide.right);
      expect(gapSide(90), GapSide.right);
      expect(gapSide(134.9), GapSide.right);
    });

    test('rel ≤ −45 and > −135 → left', () {
      expect(gapSide(-45), GapSide.left);
      expect(gapSide(-90), GapSide.left);
      expect(gapSide(-134.9), GapSide.left);
    });

    test('otherwise behind (incl. ±135 and ±180)', () {
      expect(gapSide(135), GapSide.behind);
      expect(gapSide(180), GapSide.behind);
      expect(gapSide(-135), GapSide.behind);
      expect(gapSide(-180), GapSide.behind);
    });
  });

  group('coverageGuidance', () {
    const full = <double>[1, 1, 1, 1, 1, 1, 1, 1];

    test('all-zero sectors → null (nothing observed yet)', () {
      expect(
        coverageGuidance(sectors: List<double>.filled(8, 0), cameraYawDeg: 0),
        isNull,
      );
    });

    test('clear wall gap to the left', () {
      final sectors = List<double>.from(full)..[6] = 0.05;
      expect(
        coverageGuidance(sectors: sectors, cameraYawDeg: 0),
        'Unscanned wall to your left — move slowly along it.',
      );
    });

    test('clear wall gap to the right', () {
      final sectors = List<double>.from(full)..[1] = 0.05;
      expect(
        coverageGuidance(sectors: sectors, cameraYawDeg: 0),
        'Unscanned wall to your right — move slowly along it.',
      );
    });

    test('clear wall gap ahead (gap centred on the camera yaw)', () {
      final sectors = List<double>.from(full)..[0] = 0.05;
      expect(
        coverageGuidance(sectors: sectors, cameraYawDeg: 22.5),
        'Unscanned area ahead — move slowly toward it.',
      );
    });

    test('clear wall gap behind — turn to face it, not spin', () {
      final sectors = List<double>.from(full)..[4] = 0.05;
      expect(
        coverageGuidance(sectors: sectors, cameraYawDeg: 22.5),
        'Unscanned area behind you — turn and move slowly toward it.',
      );
    });

    test('the same gap changes side as the phone turns', () {
      final sectors = List<double>.from(full)..[1] = 0.05;
      // Gap centre 67.5: ahead of a yaw of 67.5, left of a yaw of 135.
      expect(
        coverageGuidance(sectors: sectors, cameraYawDeg: 67.5),
        'Unscanned area ahead — move slowly toward it.',
      );
      expect(
        coverageGuidance(sectors: sectors, cameraYawDeg: 135),
        'Unscanned wall to your left — move slowly along it.',
      );
    });

    test('a sector at exactly 0.5 × the mean of the others is NOT a gap', () {
      final sectors = List<double>.from(full)..[0] = 0.5;
      expect(
        coverageGuidance(
          sectors: sectors,
          cameraYawDeg: 0,
          floorCoverage: 1,
          ceilingCoverage: 1,
        ),
        isNull,
      );
    });

    test('walls mostly observed + low floor → tilt down', () {
      expect(
        coverageGuidance(
          sectors: full,
          cameraYawDeg: 0,
          floorCoverage: 0.29,
          ceilingCoverage: 1,
        ),
        'Tilt the phone down to scan the floor.',
      );
    });

    test('walls mostly observed + low ceiling → tilt up', () {
      expect(
        coverageGuidance(
          sectors: full,
          cameraYawDeg: 0,
          floorCoverage: 1,
          ceilingCoverage: 0.1,
        ),
        'Tilt the phone up to scan the ceiling.',
      );
    });

    test('floor wins over ceiling when both are low', () {
      expect(
        coverageGuidance(
          sectors: full,
          cameraYawDeg: 0,
          floorCoverage: 0.1,
          ceilingCoverage: 0.1,
        ),
        'Tilt the phone down to scan the floor.',
      );
    });

    test('a wall gap outranks the floor/ceiling nudges', () {
      final sectors = List<double>.from(full)..[2] = 0.05;
      final guidance = coverageGuidance(
        sectors: sectors,
        cameraYawDeg: 0,
        floorCoverage: 0.0,
        ceilingCoverage: 0.0,
      );
      expect(guidance, 'Unscanned wall to your right — move slowly along it.');
    });

    test('everything observed → null', () {
      expect(
        coverageGuidance(
          sectors: full,
          cameraYawDeg: 0,
          floorCoverage: 1,
          ceilingCoverage: 1,
        ),
        isNull,
      );
    });
  });

  group('rotatedForDisplay', () {
    test('identity at cameraYawDeg = 22.5 (forward on world sector 0 centre)',
        () {
      const sectors = <double>[1, 2, 3, 4, 5, 6, 7, 8];
      expect(rotatedForDisplay(sectors, 22.5), orderedEquals(sectors));
    });

    test('exactly on a world centre → that sector’s own score', () {
      const sectors = <double>[1, 2, 3, 4, 5, 6, 7, 8];
      final rotated = rotatedForDisplay(sectors, 67.5); // forward on s1 centre
      expect(rotated[0], 2);
      expect(rotated[1], 3);
      expect(rotated[7], 1);
    });

    test('90° yaw interpolates halfway between neighbouring world sectors', () {
      const sectors = <double>[1, 2, 3, 4, 5, 6, 7, 8];
      final rotated = rotatedForDisplay(sectors, 90);
      expect(rotated[0], moreOrLessEquals(0.5 * (2 + 3))); // fw between s1, s2
      expect(rotated[1], moreOrLessEquals(0.5 * (3 + 4)));
      expect(rotated[2], moreOrLessEquals(0.5 * (4 + 5)));
      expect(rotated[7], moreOrLessEquals(0.5 * (1 + 2)));
    });

    test('rotation follows the camera, clockwise from forward', () {
      // Forward on world sector 0's centre: display 0 = sector 0; the sector
      // 45° clockwise of it (sector 1) lands at display index 1.
      const sectors = <double>[9, 1, 1, 1, 1, 1, 1, 1];
      final rotated = rotatedForDisplay(sectors, 22.5);
      expect(rotated[0], 9);
      expect(rotated[4], 1); // behind — the opposite sector
    });
  });

  group('CoverageCompassPainter', () {
    test('shouldRepaint compares exactly the render inputs', () {
      final a = CoverageCompassPainter(
        displaySectors: List<double>.filled(8, 0.5),
        floorCoverage: 0.4,
        ceilingCoverage: 0.6,
      );
      final same = CoverageCompassPainter(
        displaySectors: List<double>.filled(8, 0.5),
        floorCoverage: 0.4,
        ceilingCoverage: 0.6,
      );
      final otherSectors = CoverageCompassPainter(
        displaySectors: List<double>.filled(8, 0.6),
        floorCoverage: 0.4,
        ceilingCoverage: 0.6,
      );
      final otherFloor = CoverageCompassPainter(
        displaySectors: List<double>.filled(8, 0.5),
        floorCoverage: 0.5,
        ceilingCoverage: 0.6,
      );
      expect(a.shouldRepaint(same), isFalse);
      expect(a.shouldRepaint(otherSectors), isTrue);
      expect(a.shouldRepaint(otherFloor), isTrue);
    });

    test('paints 8 arcs + forward triangle + centre dot when observed', () {
      final spy = _SpyCanvas();
      CoverageCompassPainter(
        displaySectors: const [0, 0.25, 0.5, 0.75, 1, 0.5, 0.25, 0.1],
        floorCoverage: 0.5,
        ceilingCoverage: 0.5,
      ).paint(spy, const Size(72, 72));
      expect(spy.arcs, 8);
      expect(spy.paths, 1); // forward triangle
      expect(spy.circles, 1); // centre dot
    });

    test('all-zero → only the faint ring (one circle, no arcs or triangle)',
        () {
      final spy = _SpyCanvas();
      CoverageCompassPainter(
        displaySectors: List<double>.filled(8, 0),
        floorCoverage: 0,
        ceilingCoverage: 0,
      ).paint(spy, const Size(72, 72));
      expect(spy.arcs, 0);
      expect(spy.paths, 0);
      expect(spy.circles, 1);
    });
  });

  group('CoverageCompass widget', () {
    const observedSectors = <double>[0.9, 0.2, 0.9, 0.9, 0.9, 0.9, 0.9, 0.9];

    Widget harness(ThemeData theme) => MaterialApp(
          theme: theme,
          home: Scaffold(
            body: Center(
              child: CoverageCompass(
                sectors: observedSectors,
                floorCoverage: 0.5,
                ceilingCoverage: 0.5,
                cameraYawDeg: 0,
              ),
            ),
          ),
        );

    CustomPaint paintOf(WidgetTester tester) => tester.widget<CustomPaint>(
          find.descendant(
            of: find.byType(CoverageCompass),
            matching: find.byType(CustomPaint),
          ),
        );

    testWidgets('pumps at size 72 without errors (dark theme)', (tester) async {
      await tester.pumpWidget(harness(structuraTheme));
      expect(tester.takeException(), isNull);
      final box = tester.renderObject<RenderBox>(
        find.descendant(
          of: find.byType(CoverageCompass),
          matching: find.byType(CustomPaint),
        ),
      );
      expect(box.size, const Size(72, 72));
    });

    testWidgets('renders identically under light and dark themes',
        (tester) async {
      await tester.pumpWidget(harness(structuraTheme));
      final darkPaint = paintOf(tester);
      await tester.pumpWidget(harness(lightTheme));
      final lightPaint = paintOf(tester);

      final darkPainter = darkPaint.painter as CoverageCompassPainter;
      final lightPainter = lightPaint.painter as CoverageCompassPainter;

      // Identical render inputs: neither painter would repaint after a theme
      // swap in either direction (the painter takes no theme data at all).
      expect(darkPainter.shouldRepaint(lightPainter), isFalse);
      expect(lightPainter.shouldRepaint(darkPainter), isFalse);
      expect(darkPainter.displaySectors, lightPainter.displaySectors);

      // Identical observable output: same paint calls, same colours.
      final darkSpy = _SpyCanvas();
      final lightSpy = _SpyCanvas();
      darkPainter.paint(darkSpy, const Size(72, 72));
      lightPainter.paint(lightSpy, const Size(72, 72));
      expect(darkSpy.arcColors, lightSpy.arcColors);
      expect(darkSpy.arcs, lightSpy.arcs);
      expect(darkSpy.paths, lightSpy.paths);
      expect(darkSpy.circles, lightSpy.circles);
    });

    testWidgets('widget painter produces the 8 display arcs', (tester) async {
      await tester.pumpWidget(harness(structuraTheme));
      final spy = _SpyCanvas();
      (paintOf(tester).painter as CoverageCompassPainter)
          .paint(spy, const Size(72, 72));
      expect(spy.arcs, 8);
    });

    testWidgets('exposes a semantics label naming the least-scanned side',
        (tester) async {
      final handle = tester.ensureSemantics();
      // Gap in sector 1 (centre 67.5°), camera at 0 → 67.5° → right.
      await tester.pumpWidget(harness(structuraTheme));
      expect(
        find.bySemanticsLabel(
          'Scan coverage compass. Least scanned direction: right.',
        ),
        findsOneWidget,
      );
      handle.dispose();
    });

    testWidgets('semantics when nothing is scanned yet', (tester) async {
      final handle = tester.ensureSemantics();
      await tester.pumpWidget(
        MaterialApp(
          theme: structuraTheme,
          home: Scaffold(
            body: Center(
              child: CoverageCompass(
                sectors: List<double>.filled(8, 0),
                cameraYawDeg: 0,
              ),
            ),
          ),
        ),
      );
      expect(
        find.bySemanticsLabel('Scan coverage compass. Nothing scanned yet.'),
        findsOneWidget,
      );
      handle.dispose();
    });
  });
}

/// A [Canvas] spy that counts the painter's draw calls and records arc
/// colours — enough to assert what gets painted without goldens.
class _SpyCanvas implements Canvas {
  int arcs = 0;
  int paths = 0;
  int circles = 0;
  final List<Color> arcColors = [];

  @override
  void drawArc(
    Rect rect,
    double startAngle,
    double sweepAngle,
    bool useCenter,
    Paint paint,
  ) {
    arcs++;
    arcColors.add(paint.color);
  }

  @override
  void drawPath(Path path, Paint paint) => paths++;

  @override
  void drawCircle(Offset c, double radius, Paint paint) => circles++;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
