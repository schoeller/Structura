import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/export/e57_exporter.dart';
import 'package:structura/export/exporters.dart';
import 'package:structura/export/las_exporter.dart';
import 'package:structura/export/pts_exporter.dart';
import 'package:structura/model/scan.dart';

/// F-6: byte-identity of the exports of today, enforced by digest.
///
/// The four point exporters (LAS, E57, PLY, PTS) write nothing
/// non-deterministic for a fixed scan: every timestamp derives from
/// [Scan.createdAt] (LAS day-of-year, E57 creationDateTime) and every GUID
/// from [Scan.id] (FNV-1a) — READ, not clock or random anywhere — so the
/// bytes are pinned with SHA-256 constants. The constants were harvested by
/// running this exact scan through the BASE code (commit 4cb52c4): a cloud
/// WITHOUT the new arrays (and without confidence) must export
/// byte-identically to base — the review's "byte-identical" claim, no
/// longer just structural assertions.
void main() {
  final scan = Scan(
    id: 'sha-pin-1',
    createdAt: DateTime.utc(2026, 6, 1, 12, 0, 0),
    quality: CaptureQuality.depthFromMotion,
    mesh: MeshData(positions: Float32List(0), indices: Uint32List(0)),
    pointCloudOrigin: PointCloudOrigin.processedMesh,
    pointCloud: PointCloud(
      positions: Float32List.fromList([0, 0, 0, 1, 0, 0]),
      colors: Uint8List.fromList([10, 20, 30, 255, 40, 50, 60, 255]),
    ),
  );

  String sha(List<int> bytes) => crypto.sha256.convert(bytes).toString();

  test('an arrays-less cloud exports byte-identically to base (SHA-256)', () {
    expect(
      sha(encodeLasPointCloud(scan)),
      '36c93d4b51154dd9e4ba4835830a6a86ae542e2272e0ffafdbd369e28304ef60',
      reason: 'LAS (509 bytes)',
    );
    expect(
      sha(encodeE57PointCloud(scan)),
      '3ac3feb0717a4da0125d28aa4134cf696e89db56a5ff8926466568a73ad8a958',
      reason: 'E57 (3072 bytes)',
    );
    expect(
      sha(
        MeshExporters.encodePlyCloud(
          scan.pointCloud!,
          origin: PointCloudOrigin.processedMesh,
        ),
      ),
      'df53b3426faa9e8651605d4787138f61898fa141a2ed5fa11a08d1eb62ba255d',
      reason: 'PLY (290 bytes)',
    );
    expect(
      sha(utf8.encode(encodePtsPointCloud(scan))),
      'cde2cbde8eb4370d8f36af62238a6fccb9d927f6be230bf8d5a628b1bb557a8f',
      reason: 'PTS (178 bytes)',
    );

    // The same input twice → the same bytes (no clock or random in the
    // writers; dates come from createdAt, GUIDs from id).
    expect(
      sha(encodeLasPointCloud(scan)),
      sha(encodeLasPointCloud(scan)),
    );
    expect(
      sha(encodeE57PointCloud(scan)),
      sha(encodeE57PointCloud(scan)),
    );
  });
}
