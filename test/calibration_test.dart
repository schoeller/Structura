import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:structura/model/scan.dart';

/// Guards reference-distance scale calibration (§6.3): provable scale —
/// the user measures a span whose true length they know, and the scan
/// geometry is uniformly corrected by reference/measured, with the
/// calibration recorded for audit rather than hidden.
void main() {
  Scan scanWithQuad() {
    final m = MeshData(
      positions: Float32List.fromList([
        0, 0, 0, 1, 0, 0, 1, 1, 0, // tri A
        0, 0, 0, 1, 1, 0, 0, 1, 0, // tri B (shared corners, same winding)
      ]),
      indices: Uint32List.fromList([0, 1, 2, 3, 4, 5]),
    );
    return Scan(
      id: 'cal',
      createdAt: DateTime(2026),
      quality: CaptureQuality.lidar,
      mesh: m,
    );
  }

  test('factor is reference/measured; applying it makes the span match', () {
    // The scan measures 1.0 m; the true length is 2.5 m → ARCore was short.
    const measured = 1.0, reference = 2.5;
    final factor = reference / measured;
    expect(factor, 2.5);

    final scan = scanWithQuad();
    for (var i = 0; i < scan.mesh.positions.length; i++) {
      scan.mesh.positions[i] *= factor;
    }
    final dims = scan.mesh.dimensions();
    expect(dims.x, closeTo(2.5, 1e-5));
    expect(dims.y, closeTo(2.5, 1e-5));
    // re-measuring the original span now reads the reference length
    final span = (scan.mesh.positions.sublist(3, 6).toList());
    final d = (span[0] - span[1]).abs();
    expect(d, closeTo(reference, 1e-5));
  });

  test('calibration record is honest about the error, signed', () {
    final over = ScanCalibration(
      referenceMeters: 2.0,
      measuredMeters: 2.03,
      factor: 2.0 / 2.03,
      createdAt: DateTime(2026),
    );
    expect(over.factor, lessThan(1)); // scan was too big → shrink
    expect(over.summary, contains('-')); // signed percentage
    expect(over.summary, contains('2.030 m'));

    final under = ScanCalibration(
      referenceMeters: 2.0,
      measuredMeters: 1.96,
      factor: 2.0 / 1.96,
      createdAt: DateTime(2026),
    );
    expect(under.factor, greaterThan(1));
    expect(under.summary, contains('+'));
  });

  test('calibration json round-trips', () {
    final c = ScanCalibration(
      referenceMeters: 0.9,
      measuredMeters: 0.91,
      factor: 0.9 / 0.91,
      createdAt: DateTime(2026, 3, 4),
    );
    final back = ScanCalibration.fromJson(c.toJson());
    expect(back.referenceMeters, 0.9);
    expect(back.measuredMeters, 0.91);
    expect(back.factor, closeTo(c.factor, 1e-12));
    expect(back.createdAt, c.createdAt);
  });

  test('missing json fields degrade safely', () {
    final c = ScanCalibration.fromJson(const {});
    expect(c.factor, 1); // no correction
    expect(c.createdAt.millisecondsSinceEpoch, 0);
  });
}
