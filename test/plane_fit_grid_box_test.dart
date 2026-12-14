import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:structura/model/scan.dart';
import 'package:structura/vectorize/plane_fit.dart';

void main() {
  test('a grid that spans the whole packed-key range stays on the key map', () {
    // Two 4x4x3 lattices, 2e6 m apart on every axis. With the default
    // exclusion cell (0.09 m) the low one is clamped to cell 0 and the high
    // one to the top cell on each axis, so the occupied box is 2^21 cells
    // wide on all three: the one box whose cell product wraps int64. The
    // dense slot table must be declined there, not allocated with a
    // negative length.
    const n = 48;
    const far = 2e6;
    final pos = Float32List(n * 2 * 3);
    var i = 0;
    for (final c in <double>[-far, far]) {
      for (var k = 0; k < n; k++) {
        pos[i++] = c + 0.25 * (k % 4);
        pos[i++] = c + 0.25 * ((k ~/ 4) % 4);
        pos[i++] = c + 0.25 * (k ~/ 16);
      }
    }
    final mesh = MeshData(positions: pos, indices: Uint32List(0));

    final r = fitPlanes(mesh, const [], scanId: 'grid-box-cap');

    expect(r.pointCount, 2 * n);
    expect(
      r.objects.fold<int>(0, (s, o) => s + o.inlierCount) +
          r.unclaimedPointCount +
          r.removedOutlierCount +
          r.pipePointCount,
      2 * n,
    );
  });
}
