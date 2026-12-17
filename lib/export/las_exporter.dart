import 'dart:convert';
import 'dart:typed_data';

import '../model/scan.dart';
import '../vectorize/point_claim.dart';

/// Uncompressed LAS 1.4 point-cloud writer (ASPRS `.las`).
///
/// **LAZ (LASzip) compression is NOT implemented** — this writer always emits
/// uncompressed LAS 1.4, so exported files are named with [lasFileExtension]
/// (`.las`) and readers must not expect LASzip chunks.
///
/// Layout, per the ASPRS LAS 1.4 R13 specification (little-endian throughout):
///  * a 375-byte public header;
///  * point data record format 10 with a 67-byte record. Format 10 is the
///    WKT-CRS flavour of the extended formats and the only one carrying BOTH
///    colour and NIR: formats 6/30 B have no colour at all and format 7/36 B
///    has colour but no NIR field. The trailing 29 bytes are the waveform
///    packet descriptor fields the spec reserves for formats 9 and 10 —
///    required to be present, all zero because we never emit waveforms:
///
///    | off | size | field                                              |
///    |-----|------|----------------------------------------------------|
///    | 0   | 4    | X int32 = round((x − minX) / scale)                |
///    | 4   | 4    | Y int32                                            |
///    | 8   | 4    | Z int32                                            |
///    | 12  | 2    | intensity uint16 (sensor confidence; 0 = none —      |
///    |     |      | LAS has no "absent" value, see class doc below)      |
///    | 14  | 1    | return number (bits 0–3) + number of returns       |
///    |     |      | (bits 4–7) → 0x11 = "1 of 1"                       |
///    | 15  | 1    | classification flags 0 + scanner channel 0         |
///    | 16  | 1    | classification uint8 (see "classification" below)  |
///    | 17  | 1    | user data uint8 (0)                                |
///    | 18  | 2    | scan angle int16, 0.006° units (0)                 |
///    | 20  | 2    | point source id uint16 (0)                         |
///    | 22  | 8    | GPS time, float64 (0.0)                            |
///    | 30  | 6    | RGB as uint16 ×3 (0–65535)                         |
///    | 36  | 2    | NIR uint16 (0 — phones have no NIR camera)         |
///    | 38  | 29   | waveform packet fields, zero (no waveform packets) |
///
///  * VLRs: an OGC Coordinate System WKT record ("LASF_Projection", record id
///    2112, EPSG:4979, payload a null-terminated string per LAS 1.4 R15
///    §3.2.2) **only** when the scan is geotagged — otherwise no CRS
///    VLR is written and the points stay in the scan's local metres frame.
///    Formats 8–10 pair with WKT CRS VLRs (formats 0–5 are the GeoTIFF ones),
///    and global-encoding bit 4 (WKT) is set exactly when the VLR is written.
///    The spec requires no "LASF_Spec" record-id-7 VLR for point format 10:
///    the LASF_Spec records are LASzip (id 0), extra bytes (id 4) and waveform
///    packet descriptors (ids 651–655), and waveform descriptors are mandatory
///    only for files that actually contain waveform packets — which we never
///    emit — so none is written. The header's LEGACY point-count fields
///    (offsets 107 and 111) are kept at 0: the spec requires that for point
///    formats 6–10, whose counts live in the 64-bit fields at 247/255.
///
/// Points come from the scan's fused point cloud when it exists (non-empty),
/// otherwise from the mesh vertices; missing colours become white. The header
/// offset is the per-axis minimum and the scale starts at 0.001 (millimetre
/// resolution); it degrades by factors of ten only if the scan span would
/// overflow int32 at that scale (>2000 km across at mm steps). The project
/// GUID is derived from a stable FNV-1a hash of [Scan.id] — never [Random] —
/// so re-exports of one scan produce byte-identical files.
///
/// Classification (CONTRACT v2 section 3): when the cloud carries the per-
/// point class array (flag `0x8`), the byte at offset 16 is written per
/// point. The app's codes 0–31 are valid ASPRS classes and pass through
/// unchanged (0 = created, never classified — the honest "no class"; 2 =
/// ground/floor; 11 = road surface). The app-only codes 32 and above (wall,
/// ceiling, door, window, unclassified plane, sheet pile, furniture) are
/// OUTSIDE the 5-bit classification field LAS defines (the class byte keeps
/// only 5 class bits; 32 would alias to 0 with the flags bit set), so they
/// degrade to 1 (unclassified) rather than corrupting the field — the
/// per-point truth stays available in the E57 export, which carries the
/// verbatim code. Without a class array the byte stays the historical
/// constant 1, and exports of today remain byte-identical.
///
/// Sample count has NO LAS slot in point format 10 (no per-point field in
/// the 67-byte record, and stuffing it into extra bytes would need an Extra
/// Bytes VLR plus a format change) — it is not carried; the E57 export
/// carries it per point.
///
/// Provenance: when the scan states where its saved cloud comes from
/// ([Scan.pointCloudOrigin]), the header's 32-byte system identifier spells
/// it out (`Structura cloud=processed-mesh` …) — LAS has no description
/// field, and the system identifier is the free-text slot the spec reserves
/// for exactly this. An unknown origin (old scans) keeps the plain
/// `Structura` identifier, so those exports stay byte-identical.
///
/// Confidence and intensity: format 10's `intensity` field carries the
/// per-point sensor confidence scaled to uint16 when the cloud has it.
/// When the cloud has NO per-point confidence (a saved scan's cloud is the
/// processed mesh's vertices — see [PointCloudOrigin]), intensity is written
/// as **0**: LAS defines no "absent" value for intensity, so 0 (its lowest
/// legal value) is the convention here for "no intensity/confidence
/// recorded" — the field is never faked with a plausible non-zero value.
/// The absence itself is stated in the system identifier provenance above.
const lasFileExtension = 'las';

/// int32 ceiling used by the scale overflow guard.
const int _int32Max = 2147483647;

/// Point data record format id written to the header (format 10: extended
/// fields + RGB + NIR, per the class doc).
const int _pointFormatId = 10;

/// Point data record length in bytes for format [_pointFormatId].
const int _pointRecordLength = 67;

/// The header's system identifier (offset 26, 32 ASCII bytes) per saved-cloud
/// origin — LAS has no description field, so the cloud's provenance lives
/// here. Unknown/absent origin keeps the plain legacy identifier, which also
/// keeps old scans' exports byte-identical.
const String _lasSystemIdDefault = 'Structura';

String _lasSystemId(Scan scan) {
  final origin = scan.pointCloudOrigin;
  if (origin == null) return _lasSystemIdDefault;
  return switch (origin) {
    // 'Structura cloud=last-frame-depth' — exactly 32 ASCII chars.
    PointCloudOrigin.lastFrameDepth => 'Structura cloud=last-frame-depth',
    PointCloudOrigin.fusedDepth => 'Structura cloud=fused-depth',
    PointCloudOrigin.processedMesh => 'Structura cloud=processed-mesh',
    PointCloudOrigin.fusedVoxels => 'Structura cloud=fused-voxels',
  };
}

/// Encodes a scan's points as an uncompressed LAS 1.4 (point format 10) file.
Uint8List encodeLasPointCloud(Scan scan) {
  // --- source points: the fused cloud when it exists, else mesh vertices ---
  // The exported cloud is the CLAIMED copy (D-8): unclassified points on a
  // saved fitted plane export under its class code — a copy, the stored
  // scan is never rewritten. Without fitted objects this is the same
  // instance and the bytes stay today's.
  final cloud = claimPlaneClasses(scan);
  final Float32List pos;
  final Uint8List col;
  final Float32List? conf;
  final Uint8List? classes;
  final int count;
  if (cloud != null && cloud.count > 0) {
    pos = cloud.positions;
    col = cloud.colors;
    conf = cloud.confidence;
    classes = cloud.pointClass;
    count = cloud.count;
  } else {
    pos = scan.mesh.positions;
    col = scan.mesh.colors;
    conf = null;
    classes = null;
    count = scan.mesh.vertexCount;
  }

  // --- finiteness guard (before any arithmetic) -----------------------------
  // The int32 quantisation below rounds (x − minX) / scale, which throws a
  // raw UnsupportedError on NaN/infinity — and a single non-finite vertex
  // would already have poisoned the bounds. Same guard, same typed failure
  // as the E57 exporter.
  for (var i = 0; i < count; i++) {
    final x = pos[i * 3], y = pos[i * 3 + 1], z = pos[i * 3 + 2];
    if (!x.isFinite || !y.isFinite || !z.isFinite) {
      throw ArgumentError(
        'LAS export requires finite coordinates '
        '(found NaN/infinity at point $i in the scan geometry)',
      );
    }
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
        // The spec (LAS 1.4 R15, §3.2.2) requires the OGC Coordinate System
        // WKT VLR data to be a null-terminated string — the terminator byte
        // is part of the payload.
        ascii.encode('$wkt\x00'),
        'OGC WKT CRS EPSG:4979',
      ),
    );
  }

  final offsetToPointData = 375 + vlrs.fold<int>(0, (s, v) => s + v.length);
  final bytes = Uint8List(offsetToPointData + count * _pointRecordLength);
  final bd = ByteData.sublistView(bytes);

  // --- public header block (LAS 1.4, offsets in bytes) ----------------------
  bytes.setRange(0, 4, ascii.encode('LASF')); // signature
  bd.setUint16(4, 0, Endian.little); // file source id
  // global encoding: bit 4 (WKT) is set exactly when the OGC WKT CRS VLR is
  // present; bit 0 stays 0 (GPS time is standard GPS time, as formats 6–10
  // always use).
  bd.setUint16(6, vlrs.isNotEmpty ? 0x10 : 0, Endian.little);
  bd.setUint32(8, _fnv1a32('${scan.id}|guid1'), Endian.little);
  bd.setUint16(12, _fnv1a32('${scan.id}|guid2') & 0xFFFF, Endian.little);
  bd.setUint16(14, _fnv1a32('${scan.id}|guid3') & 0xFFFF, Endian.little);
  bd.setUint32(16, _fnv1a32('${scan.id}|guid4'), Endian.little);
  bd.setUint32(20, _fnv1a32('${scan.id}|guid5'), Endian.little);
  bd.setUint8(24, 1); // version major
  bd.setUint8(25, 4); // version minor → 1.4
  bytes.setRange(
    26,
    26 + _lasSystemId(scan).length,
    _padAscii(_lasSystemId(scan), 32),
  ); // system identifier
  bytes.setRange(58, 90, _padAscii('Structura', 32)); // generating software
  final created = scan.createdAt.toUtc();
  final dayOfYear =
      created.difference(DateTime.utc(created.year, 1, 1)).inDays + 1;
  bd.setUint16(90, dayOfYear, Endian.little);
  bd.setUint16(92, created.year, Endian.little);
  bd.setUint16(94, 375, Endian.little); // header size
  bd.setUint32(96, offsetToPointData, Endian.little);
  bd.setUint32(100, vlrs.length, Endian.little);
  bd.setUint8(104, _pointFormatId); // point data record format
  bd.setUint16(105, _pointRecordLength, Endian.little); // record length
  // The LEGACY point-count fields must stay 0 for point formats 6–10 (the
  // real counts live in the uint64 fields at 247/255 below).
  bd.setUint32(107, 0, Endian.little); // legacy number of point records
  bd.setUint32(111, 0, Endian.little); // legacy number of points by return 1
  bd.setFloat64(131, scale, Endian.little); // x/y/z scale factor
  bd.setFloat64(139, scale, Endian.little);
  bd.setFloat64(147, scale, Endian.little);
  bd.setFloat64(155, minX, Endian.little); // x/y/z offset = minimum
  bd.setFloat64(163, minY, Endian.little);
  bd.setFloat64(171, minZ, Endian.little);
  // The ASPRS order is MaxX, MinX, MaxY, MinY, MaxZ, MinZ (not all maxima
  // then all minima) — readers such as laspy take their header.mins/maxs
  // from exactly these offsets.
  bd.setFloat64(179, maxX, Endian.little); // MaxX
  bd.setFloat64(187, minX, Endian.little); // MinX
  bd.setFloat64(195, maxY, Endian.little); // MaxY
  bd.setFloat64(203, minY, Endian.little); // MinY
  bd.setFloat64(211, maxZ, Endian.little); // MaxZ
  bd.setFloat64(219, minZ, Endian.little); // MinZ
  bd.setUint64(227, 0, Endian.little); // start of waveform packet record
  bd.setUint64(235, 0, Endian.little); // start of first extended VLR
  bd.setUint32(243, 0, Endian.little); // number of extended VLRs
  bd.setUint64(247, count, Endian.little); // number of point records
  bd.setUint64(255, count, Endian.little); // by return 1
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
    // intensity: sensor confidence scaled to uint16 when the provider sent
    // it; when there is no per-point confidence (the usual saved cloud —
    // processed mesh vertices) this is 0, LAS's lowest legal value used
    // here as the documented "no intensity recorded" convention (see the
    // class doc) — never a faked plausible value.
    final c = (conf != null && i < conf.length) ? conf[i] : 0.0;
    bd.setUint16(o + 12, (c.clamp(0, 1) * 65535).round(), Endian.little);
    // byte 14: 4-bit return number (low) + 4-bit number of returns (high)
    // — 0x11 = "1 of 1". The legacy formats 0–5 packed these as 3+3 bits;
    // the extended formats widened both to 4.
    bd.setUint8(o + 14, 0x11);
    bd.setUint8(o + 15, 0x00); // classification flags 0, scanner channel 0
    // Classification: the per-point class when the cloud carries it — LAS
    // codes 0–31 pass through, the app-only codes ≥32 degrade to 1
    // (unclassified; see the class doc) — else the historical constant 1.
    final cls = (classes != null && i < classes.length) ? classes[i] : 1;
    bd.setUint8(o + 16, cls < 32 ? cls : 1);
    bd.setUint8(o + 17, 0); // user data
    bd.setInt16(o + 18, 0, Endian.little); // scan angle (0.006° units)
    bd.setUint16(o + 20, 0, Endian.little); // point source id
    bd.setFloat64(o + 22, 0.0, Endian.little); // GPS time
    // 8-bit RGB → 16-bit is exact (×257 = 65535/255); missing colour → white
    final hasColor = col.length >= (i + 1) * 4;
    bd.setUint16(o + 30, hasColor ? col[i * 4] * 257 : 65535, Endian.little);
    bd.setUint16(
      o + 32,
      hasColor ? col[i * 4 + 1] * 257 : 65535,
      Endian.little,
    );
    bd.setUint16(
      o + 34,
      hasColor ? col[i * 4 + 2] * 257 : 65535,
      Endian.little,
    );
    bd.setUint16(o + 36, 0, Endian.little); // NIR
    // bytes 38..66 (waveform packet descriptor) stay zero — no waveforms.
    o += _pointRecordLength;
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
