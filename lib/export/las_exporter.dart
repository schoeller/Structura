import 'dart:convert';
import 'dart:typed_data';

import '../model/scan.dart';

/// Uncompressed LAS 1.4 point-cloud writer (ASPRS `.las`).
///
/// **LAZ (LASzip) compression is NOT implemented** — this writer always emits
/// uncompressed LAS 1.4, so exported files are named with [lasFileExtension]
/// (`.las`) and readers must not expect LASzip chunks.
///
/// Layout, per the ASPRS LAS 1.4 R13 specification (little-endian throughout):
///  * a 375-byte public header;
///  * point data record format 6 with a 34-byte record:
///
///    | off | size | field                                            |
///    |-----|------|--------------------------------------------------|
///    | 0   | 4    | X int32 = round((x − minX) / scale)              |
///    | 4   | 4    | Y int32                                          |
///    | 8   | 4    | Z int32                                          |
///    | 12  | 2    | intensity uint16 (sensor confidence, else 0)     |
///    | 14  | 1    | return number 1 of 1 (bits 0–2 / bits 3–5)       |
///    | 15  | 1    | classification flags 0 + scanner channel 0       |
///    | 16  | 1    | classification = 1 (unclassified)                |
///    | 17  | 1    | scan angle rank (0)                              |
///    | 18  | 8    | GPS time, float64 (0.0)                          |
///    | 26  | 6    | RGB as uint16 ×3 (0–65535)                       |
///    | 32  | 2    | NIR uint16 (0 — phones have no NIR camera)       |
///
///  * VLRs: an OGC Coordinate System WKT record ("LASF_Projection", record id
///    2112, EPSG:4979) **only** when the scan is geotagged — otherwise no CRS
///    VLR is written and the points stay in the scan's local metres frame. The
///    spec requires no "LASF_Spec" record-id-7 VLR for point format 6: the
///    LASF_Spec records are LASzip (id 0), extra bytes (id 4) and waveform
///    packet descriptors (ids 651–655), and waveform descriptors are mandatory
///    only for files that actually contain waveform packets — which we never
///    emit — so none is written.
///
/// Points come from the scan's fused point cloud when it exists (non-empty),
/// otherwise from the mesh vertices; missing colours become white. The header
/// offset is the per-axis minimum and the scale starts at 0.001 (millimetre
/// resolution); it degrades by factors of ten only if the scan span would
/// overflow int32 at that scale (>2000 km across at mm steps). The project
/// GUID is derived from a stable FNV-1a hash of [Scan.id] — never [Random] —
/// so re-exports of one scan produce byte-identical files.
const lasFileExtension = 'las';

/// int32 ceiling used by the scale overflow guard.
const int _int32Max = 2147483647;

/// Encodes a scan's points as an uncompressed LAS 1.4 (point format 6) file.
Uint8List encodeLasPointCloud(Scan scan) {
  // --- source points: the fused cloud when it exists, else mesh vertices ---
  final cloud = scan.pointCloud;
  final Float32List pos;
  final Uint8List col;
  final Float32List? conf;
  final int count;
  if (cloud != null && cloud.count > 0) {
    pos = cloud.positions;
    col = cloud.colors;
    conf = cloud.confidence;
    count = cloud.count;
  } else {
    pos = scan.mesh.positions;
    col = scan.mesh.colors;
    conf = null;
    count = scan.mesh.vertexCount;
  }

  // --- bounds (one pass), then a scale that cannot overflow int32 ----------
  var minX = 0.0, minY = 0.0, minZ = 0.0, maxX = 0.0, maxY = 0.0, maxZ = 0.0;
  if (count > 0) {
    minX = minY = minZ = double.infinity;
    maxX = maxY = maxZ = double.negativeInfinity;
    for (var i = 0; i < count; i++) {
      final x = pos[i * 3], y = pos[i * 3 + 1], z = pos[i * 3 + 2];
      if (x < minX) minX = x;
      if (y < minY) minY = y;
      if (z < minZ) minZ = z;
      if (x > maxX) maxX = x;
      if (y > maxY) maxY = y;
      if (z > maxZ) maxZ = z;
    }
  }
  var scale = 0.001; // millimetres
  bool overflows(double s) =>
      (maxX - minX) / s > _int32Max ||
      (maxY - minY) / s > _int32Max ||
      (maxZ - minZ) / s > _int32Max;
  while (scale < 1e12 && overflows(scale)) {
    scale *= 10; // degrade resolution rather than let a point wrap
  }

  // --- VLRs -----------------------------------------------------------------
  final vlrs = <Uint8List>[];
  if (scan.geo != null) {
    const wkt = 'GEOGCS["WGS 84",DATUM["WGS_1984",SPHEROID["WGS 84",6378137,'
        '298.257223563,AUTHORITY["EPSG","7030"]],AUTHORITY["EPSG","6326"]],'
        'PRIMEM["Greenwich",0,AUTHORITY["EPSG","8901"]],UNIT["degree",'
        '0.0174532925199433,AUTHORITY["EPSG","9122"]],AUTHORITY["EPSG","4979"]]';
    vlrs.add(
      _vlr(
        'LASF_Projection',
        2112,
        ascii.encode(wkt),
        'OGC WKT CRS EPSG:4979',
      ),
    );
  }

  final offsetToPointData = 375 + vlrs.fold<int>(0, (s, v) => s + v.length);
  final bytes = Uint8List(offsetToPointData + count * 34);
  final bd = ByteData.sublistView(bytes);

  // --- public header block (LAS 1.4, offsets in bytes) ----------------------
  bytes.setRange(0, 4, ascii.encode('LASF')); // signature
  bd.setUint16(4, 0, Endian.little); // file source id
  bd.setUint16(6, 0, Endian.little); // global encoding: GPS week time
  bd.setUint32(8, _fnv1a32('${scan.id}|guid1'), Endian.little);
  bd.setUint16(12, _fnv1a32('${scan.id}|guid2') & 0xFFFF, Endian.little);
  bd.setUint16(14, _fnv1a32('${scan.id}|guid3') & 0xFFFF, Endian.little);
  bd.setUint32(16, _fnv1a32('${scan.id}|guid4'), Endian.little);
  bd.setUint32(20, _fnv1a32('${scan.id}|guid5'), Endian.little);
  bd.setUint8(24, 1); // version major
  bd.setUint8(25, 4); // version minor → 1.4
  bytes.setRange(26, 58, _padAscii('Structura', 32)); // system identifier
  bytes.setRange(58, 90, _padAscii('Structura', 32)); // generating software
  final created = scan.createdAt.toUtc();
  final dayOfYear =
      created.difference(DateTime.utc(created.year, 1, 1)).inDays + 1;
  bd.setUint16(90, dayOfYear, Endian.little);
  bd.setUint16(92, created.year, Endian.little);
  bd.setUint16(94, 375, Endian.little); // header size
  bd.setUint32(96, offsetToPointData, Endian.little);
  bd.setUint32(100, vlrs.length, Endian.little);
  bd.setUint8(104, 6); // point data record format
  bd.setUint16(105, 34, Endian.little); // point data record length
  final legacyCount = count > 0xFFFFFFFF ? 0 : count;
  bd.setUint32(107, legacyCount, Endian.little); // legacy point count
  bd.setUint32(111, legacyCount, Endian.little); // legacy by return 1
  bd.setFloat64(131, scale, Endian.little); // x/y/z scale factor
  bd.setFloat64(139, scale, Endian.little);
  bd.setFloat64(147, scale, Endian.little);
  bd.setFloat64(155, minX, Endian.little); // x/y/z offset = minimum
  bd.setFloat64(163, minY, Endian.little);
  bd.setFloat64(171, minZ, Endian.little);
  bd.setFloat64(179, maxX, Endian.little); // max bounds
  bd.setFloat64(187, maxY, Endian.little);
  bd.setFloat64(195, maxZ, Endian.little);
  bd.setFloat64(203, minX, Endian.little); // min bounds
  bd.setFloat64(211, minY, Endian.little);
  bd.setFloat64(219, minZ, Endian.little);
  bd.setUint64(227, 0, Endian.little); // start of waveform packet record
  bd.setUint64(235, 0, Endian.little); // start of first extended VLR
  bd.setUint32(243, 0, Endian.little); // number of extended VLRs
  bd.setUint64(247, count, Endian.little); // number of point records
  bd.setUint64(255, legacyCount, Endian.little); // by return 1
  // bytes 263..374 (returns 2–15) stay zero — every point is a single return.

  // --- VLRs, then the point records -----------------------------------------
  var v = 375;
  for (final vlr in vlrs) {
    bytes.setRange(v, v + vlr.length, vlr);
    v += vlr.length;
  }
  var o = offsetToPointData;
  for (var i = 0; i < count; i++) {
    bd.setInt32(o, ((pos[i * 3] - minX) / scale).round(), Endian.little);
    bd.setInt32(
      o + 4,
      ((pos[i * 3 + 1] - minY) / scale).round(),
      Endian.little,
    );
    bd.setInt32(
      o + 8,
      ((pos[i * 3 + 2] - minZ) / scale).round(),
      Endian.little,
    );
    // intensity: sensor confidence scaled to uint16 when the provider sent it
    final c = (conf != null && i < conf.length) ? conf[i] : 0.0;
    bd.setUint16(o + 12, (c.clamp(0, 1) * 65535).round(), Endian.little);
    bd.setUint8(o + 14, 0x09); // return 1 of 1
    bd.setUint8(o + 15, 0x00); // classification flags 0, scanner channel 0
    bd.setUint8(o + 16, 1); // classification: unclassified
    bd.setInt8(o + 17, 0); // scan angle rank
    bd.setFloat64(o + 18, 0.0, Endian.little); // GPS time
    // 8-bit RGB → 16-bit is exact (×257 = 65535/255); missing colour → white
    final hasColor = col.length >= (i + 1) * 4;
    bd.setUint16(o + 26, hasColor ? col[i * 4] * 257 : 65535, Endian.little);
    bd.setUint16(
      o + 28,
      hasColor ? col[i * 4 + 1] * 257 : 65535,
      Endian.little,
    );
    bd.setUint16(
      o + 30,
      hasColor ? col[i * 4 + 2] * 257 : 65535,
      Endian.little,
    );
    bd.setUint16(o + 32, 0, Endian.little); // NIR
    o += 34;
  }
  return bytes;
}

/// Builds a classic (non-extended) VLR: 54-byte header + [payload].
Uint8List _vlr(String userId, int recordId, Uint8List payload, String desc) {
  final v = Uint8List(54 + payload.length);
  final bd = ByteData.sublistView(v);
  bd.setUint16(0, 0, Endian.little); // reserved
  v.setRange(2, 18, _padAscii(userId, 16));
  bd.setUint16(18, recordId, Endian.little);
  bd.setUint16(20, payload.length, Endian.little); // record length after header
  v.setRange(22, 54, _padAscii(desc, 32));
  v.setRange(54, v.length, payload);
  return v;
}

/// ASCII, zero-padded to exactly [len] bytes (header string fields).
Uint8List _padAscii(String s, int len) {
  final out = Uint8List(len);
  for (var i = 0; i < len && i < s.length; i++) {
    final c = s.codeUnitAt(i);
    out[i] = (c & 0x7F) < 32 ? 63 : c & 0x7F;
  }
  return out;
}

/// FNV-1a 32-bit — a stable hash (unlike [String.hashCode]) so the project
/// GUID never changes between runs or platforms.
int _fnv1a32(String s) {
  var h = 0x811C9DC5;
  for (var i = 0; i < s.length; i++) {
    final cu = s.codeUnitAt(i);
    h = _fnvMix(h, cu & 0xFF);
    h = _fnvMix(h, (cu >> 8) & 0xFF);
  }
  return h;
}

/// One FNV-1a round with explicit 32-bit arithmetic, so the result matches on
/// the VM and the web (no 64-bit wrap-around reliance).
int _fnvMix(int h, int byte) {
  h ^= byte & 0xFF;
  final lo = h & 0xFFFF, hi = h >> 16;
  return ((lo * 0x01000193) + ((hi * 0x01000193) << 16)) & 0xFFFFFFFF;
}
