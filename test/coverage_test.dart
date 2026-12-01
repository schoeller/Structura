import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:structura/capture/coverage.dart';

/// Guards guided capture — the fix for "a lot is missing". Coverage rises as data
/// comes in, and a lopsided scan produces a directional gap hint.
void main() {
  Float32List grid(double x0, double x1, double z0, double z1, {double y = 0, double step = 0.25}) {
    final out = <double>[];
    for (var x = x0; x <= x1; x += step) {
      for (var z = z0; z <= z1; z += step) {
        out..add(x)..add(y)..add(z);
      }
    }
    return Float32List.fromList(out);
  }

  test('coverage is 0 empty, rises with data', () {
    final g = CoverageGrid();
    expect(g.coverage(), 0);
    g.addVertices(grid(0, 2, 0, 2));
    expect(g.coverage(), greaterThan(0.5)); // a filled floor patch
  });

  test('a full floor reads near-complete coverage', () {
    final g = CoverageGrid();
    g.addVertices(grid(0, 3, 0, 3));
    expect(g.coverage(), greaterThan(0.9));
  });

  test('a lopsided scan hints the thin direction', () {
    final g = CoverageGrid();
    // Full floor, plus a second and third pass over the left half — the
    // right side then has well under half the coverage of the left, a real
    // imbalance the grid can see from data alone (it cannot know about
    // area you never touched, so a hint must come from density imbalance).
    g.addVertices(grid(0, 3, 0, 3));
    g.addVertices(grid(0, 1, 0, 3));
    g.addVertices(grid(0, 1, 0, 3));
    final hint = g.biggestGap();
    expect(hint, isNotNull);
    expect(hint!.direction, 'right');
    expect(hint.message.toLowerCase().contains('right'), true);
  });

  test('a planar scan never hints along its flat axis', () {
    // A floor slab: no y extent at all. The old logic read the flat axis as
    // "fully empty" and told the user to 'aim down' at the floor they were
    // scanning. Degenerate axes must carry no hint.
    final g = CoverageGrid();
    g.addVertices(grid(0, 1, 0, 3)); // dense on the left half only
    final hint = g.biggestGap();
    if (hint != null) {
      expect(hint.direction, isNot('down'));
      expect(hint.direction, isNot('up'));
    }
  });

  test('an even scan gives no strong hint', () {
    final g = CoverageGrid();
    g.addVertices(grid(0, 3, 0, 3)); // symmetric
    // may or may not hint; if it does, it must be a real imbalance, not noise
    final hint = g.biggestGap();
    if (hint != null) expect(hint.ratio, lessThanOrEqualTo(0.5));
  });

  test('clear resets', () {
    final g = CoverageGrid();
    g.addVertices(grid(0, 2, 0, 2));
    g.clear();
    expect(g.coverage(), 0);
    expect(g.filledCells, 0);
  });
}
