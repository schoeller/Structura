import 'dart:convert';
import 'dart:typed_data';

import '../model/scan.dart';
import '../vectorize/point_claim.dart';

/// ASTM E2807-11 (E57 v1.0) point-cloud writer — the open route into Leica
/// Cyclone 3DR, CloudCompare, Autodesk ReCap, FARO SCENE, etc.
///
/// ## File structure (E2807-11 §6.3: header → binary sections → XML section)
///
/// Everything is little-endian except the per-page CRC bytes (§6.4 "Binary
/// portions … encoded using the little-endian byte order"; the CRC field
/// itself is stored big-endian, verified against real files — see below):
///
///  * **48-byte file header** (§7.1–7.2, Table 1):
///    `"ASTM-E57"` | u32 versionMajor=1 | u32 versionMinor=0 |
///    u64 fileLength (physical bytes, multiple of 1024) |
///    u64 xmlOffset (physical) | u64 xmlLength (logical) | u64 pageSize=1024.
///    (This is the layout libE57Format's `E57FileHeader` reads: the versions
///    are u32 at bytes 8/12 and the offsets u64 at 16/24/32/40 — byte-for-byte
///    identical to files that reader itself writes.)
///  * **One CompressedVector binary section per scan position** (§9.3): a
///    32-byte section header (`u8 sectionId=1`, 7 zero bytes, u64
///    sectionLogicalLength, u64 dataPhysicalOffset, u64 indexPhysicalOffset),
///    then DATA packets, then one level-0 index packet (as libE57Format does).
///  * **XML section**: `<?xml version="1.0" encoding="UTF-8"?>\n` + the
///    `e57Root` document + `</e57Root>\n`, space-padded so the logical length
///    is a multiple of 4 (what the reference writer emits at close()).
///    The standard's terminator is *not* the draft-era `"\f\n"`: a form feed
///    (U+000C) is not XML whitespace, so bytes after `</e57Root>` inside the
///    parsed range would make the section ill-formed XML 1.0 (§8.2) and break
///    Xerces/expat-based readers. Verified against three real files in the
///    libE57Format test corpus (`bunnyDouble.e57`, `ColouredCubeDouble.e57`
///    written by libE57Format itself, and `las2e57_colour.e57` written by the
///    committee's las2e57): all end `</e57Root>\n` + space padding, none
///    contains 0x0C inside `xmlLength`.
///  * **Page / CRC layer** (§6.2.1–6.2.3): the whole file is a sequence of
///    1024-byte pages = 1020 bytes of payload + 4-byte CRC-32C (iSCSI
///    polynomial, IETF RFC 3720) computed over those 1020 bytes, stored
///    big-endian (verified byte-for-byte against all three real files above).
///    Any unused payload of the final page is zero-filled (§6.2.2).
///
/// Logical byte positions count from 0 at physical offset 0 and skip the CRC
/// bytes: logical `l` lives physically at `(l ~/ 1020) * 1024 + (l % 1020)`.
///
/// ## Packet layout for uncompressed points — the spec answer
///
/// **A CompressedVector always stores its records in packets, even with no
/// compression.** §8.3.9.2 splits every CompressedVector into an XML portion
/// and "a binary section … described in 9.3, [which] stores the actual data
/// content"; §9.3 defines that binary section as a sequence of variable-length
/// **packets** (the XML fragment `<codec type="None"/>` seen in old drafts
/// does not exist in E2807-11: §8.3.9.3(5) — "If a terminal element in the
/// prototype is not listed as an input to a codec, it is implied that the
/// element is compressed by the bitPackCodec"). "Uncompressed" is therefore
/// expressed as an **empty `<codecs>` vector** and still means bit-packed
/// values inside DATA packets — there are no compression attributes to omit.
/// Packet framing (cross-checked field-by-field against libE57Format
/// `src/Packet.h` and by decoding real files): a 6-byte header
/// (`u8 packetType=1` DATA, `u8 packetFlags=0`, u16 packetLogicalLengthMinus1,
/// u16 bytestreamCount), then `bytestreamCount` u16 lengths, then the
/// concatenated bytestreams. With bitPackCodec, bytestream *i* holds the i-th
/// terminal prototype element for **every record of the packet** (SoA),
/// LSB-first: IEEE-754 doubles as 64 raw bits, 8-bit integers as 8 bits
/// (value − minimum). Packet length is a multiple of 4 (zero-padded) and
/// capped at 65536 (`packetLogicalLengthMinus1` is u16).
///
/// ## XML conventions honoured (§8.3, Tables 2–13)
///
/// Every element carries the required `type` attribute (§8.3.1.1); Strings are
/// CDATA (§8.3.5.2); Vector children are named `vectorChild` (§8.3.8.2); the
/// namespace declared on `e57Root` is the standard's
/// `http://www.astm.org/COMMIT/E57/2010-e57-v1.0` (§8.4.2.3 — the reference
/// implementation's `VERSION_1_0_URI`; CloudCompare/libE57Format and the
/// committee's own las2e57 both emit exactly this). `formatName` is the
/// mandated `"ASTM E57 3D Imaging Data File"` (Table 12). Each scan position
/// is a `vector3D` Structure with `guid`, `name`, sensor metadata, its own
/// `points` CompressedVector (`fileOffset` = physical offset of its binary
/// section, Table 9), the Cartesian bounding box and `colorLimits`.
///
/// ## Georeferencing
///
/// Points are stored in the scan's own ARCore world frame (gravity-aligned,
/// Y-up, metres), which is simply the E57 file-level coordinate system: per
/// §8.4.3.1(2) the `pose` element is then omitted and the identity transform
/// is implied. When the scan is geotagged AND the caller opted in
/// (`includeLocation`), the WGS84 origin and yaw are recorded in the
/// standard `coordinateMetadata` String (Table 12) — E57 v1.0
/// has no machine-readable CRS registry, so EPSG:4979 context is conveyed
/// descriptively rather than as a typed CRS element. Nothing is invented.
///
/// Determinism: GUIDs come from FNV-1a over [Scan.id] (same scheme as the LAS
/// exporter), never [Random]; re-encoding one scan is byte-identical.
const e57FileExtension = 'e57';

/// Maximum points in one `vector3D` "scan position" (bounded-size chunks keep
/// readers' memory flat; E57 places no count limit per record set).
const int maxPointsPerE57Vector3D = 1000000;

// --- ASTM E2807-11 constants ---
const int _pageSize = 1024; // §6.2.1
const int _pagePayload = 1020; // §6.2.1
const int _fileHeaderLength = 48; // §7.2, Table 1
const int _dataPacketMaxLength = 64 * 1024; // packetLogicalLengthMinus1 is u16

/// §8.4.2.3: the E57 v1.0 namespace (the reference implementation's
/// `VERSION_1_0_URI`).
const String _e57NamespaceUri = 'http://www.astm.org/COMMIT/E57/2010-e57-v1.0';
const int _gpsEpochSeconds = 315964800; // 1980-01-06T00:00:00Z (E57 DateTime)

/// Encodes a scan's points as a complete, spec-valid E57 v1.0 file.
///
/// Source points: the fused point cloud when it exists (non-empty), otherwise
/// the mesh vertices — the same rule as the LAS exporter. Colour is all or
/// nothing: if the source carries RGB for every point, `colorRed/Green/Blue`
/// (8-bit Integer) fields plus `colorLimits` are written; if any point lacks
/// colour, no colour fields are written at all — never invented.
///
/// The per-point arrays of a `fused-voxels` cloud ride when present (CONTRACT
/// v2 section 2): `sampleCount` (Integer 0..4294967295, one u32 per record)
/// and `classification` (Integer 0..255, one u8 — the app's class code,
/// verbatim). Both are non-standard prototype elements, legal per §8.3 and
/// written only when the cloud carries them, so every export of today stays
/// byte-identical.
///
/// [maxPointsPerVector3D] bounds the chunk size (defaults to
/// [maxPointsPerE57Vector3D]); it exists so tests can exercise multi-chunk
/// files without building million-point clouds.
///
/// When the scan states its saved cloud's origin ([Scan.pointCloudOrigin]),
/// every vectorChild carries the standard Table 13 `description` String with
/// that provenance (and the absence of per-point confidence, when absent) —
/// an unknown origin omits the element, keeping old exports byte-identical.
///
/// [includeLocation] gates the geotag, exactly like the PDF report and the
/// review bundle (default FALSE): `coordinateMetadata` is written only when
/// it is true AND the scan carries a geotag — the opt-out file is
/// byte-identical to the export of an un-geotagged scan.
Uint8List encodeE57PointCloud(
  Scan scan, {
  int maxPointsPerVector3D = maxPointsPerE57Vector3D,
  bool includeLocation = false,
}) {
  if (maxPointsPerVector3D < 1) {
    throw RangeError.range(maxPointsPerVector3D, 1, null, 'maxPointsPerVector3D');
  }
  // --- source points: the fused cloud when it exists, else mesh vertices ---
  // The exported cloud is the CLAIMED copy (D-8): unclassified points on a
  // saved fitted plane export under its class code — a copy, the stored
  // scan is never rewritten. Without fitted objects this is the same
  // instance and the bytes stay today's.
  final cloud = claimPlaneClasses(scan);
  final Float32List positions;
  final Uint8List colors;
  final Uint32List? samples;
  final Uint8List? classes;
  final int count;
  if (cloud != null && cloud.count > 0) {
    positions = cloud.positions;
    colors = cloud.colors;
    samples = cloud.sampleCount;
    classes = cloud.pointClass;
    count = cloud.count;
  } else {
    positions = scan.mesh.positions;
    colors = scan.mesh.colors;
    samples = null;
    classes = null;
    count = scan.mesh.vertexCount;
  }
  final bool hasColors = colors.length >= count * 4;
  final bool hasSamples = samples != null;
  final bool hasClass = classes != null;
  final chunks = e57PointChunks(count, maxPointsPerVector3D);

  // bitPack geometry: 3 × 64-bit doubles (+ 3 × 8-bit colour, + 1 × 32-bit
  // sample count, + 1 × 8-bit class) per record — the extra per-point fields
  // ride only when the cloud carries them, in the prototype's order below.
  final int streamCount =
      3 + (hasColors ? 3 : 0) + (hasSamples ? 1 : 0) + (hasClass ? 1 : 0);
  final int recordBytes =
      24 + (hasColors ? 3 : 0) + (hasSamples ? 4 : 0) + (hasClass ? 1 : 0);
  final int recordsPerPacket =
      (_dataPacketMaxLength - 6 - 2 * streamCount) ~/ recordBytes;

  // --- layout pass: logical position of every section (§9.3) ---------------
  final sections = <_SectionPlan>[];
  final boundsPerChunk = <_Bounds>[];
  var logical = _fileHeaderLength;
  for (final (chunkStart, chunkCount) in chunks) {
    final section = _SectionPlan(
      logicalStart: logical,
      dataLogicalStart: logical + 32,
      pointOffset: chunkStart,
      pointCount: chunkCount,
    );
    // DATA packets, then the 32-byte index packet.
    var p = section.dataLogicalStart;
    var remaining = chunkCount;
    while (remaining > 0) {
      final n = remaining < recordsPerPacket ? remaining : recordsPerPacket;
      p += _roundUp4(6 + 2 * streamCount + n * recordBytes);
      remaining -= n;
    }
    sections.add(section);
    boundsPerChunk.add(_boundsOf(positions, chunkStart, chunkCount));
    logical = p + 32;
    section
      ..logicalLength = logical - section.logicalStart
      ..indexLogicalStart = p;
  }
  final int xmlLogicalStart = logical;

  int logicalToPhysical(int l) =>
      (l ~/ _pagePayload) * _pageSize + (l % _pagePayload);

  // --- binary sections (each: section header, packets, index packet) -------
  final sectionBytes = <Uint8List>[];
  for (final section in sections) {
    sectionBytes.add(
      _buildSection(
        section,
        positions,
        hasColors ? colors : null,
        samples,
        classes,
        streamCount,
        recordsPerPacket,
        logicalToPhysical(section.dataLogicalStart),
        logicalToPhysical(section.indexLogicalStart),
      ),
    );
  }

  // --- XML section ----------------------------------------------------------
  final xmlText = _buildXml(
    scan,
    sections,
    boundsPerChunk,
    hasColors,
    hasSamples,
    hasClass,
    (int logicalStart) => logicalToPhysical(logicalStart),
    includeLocation: includeLocation,
  );
  var xmlBytes = utf8.encode(xmlText);
  // libE57Format pads the XML section with spaces to a multiple of 4 bytes.
  final int pad = (4 - (xmlBytes.length % 4)) % 4;
  if (pad > 0) {
    final padded = Uint8List(xmlBytes.length + pad);
    padded.setAll(0, xmlBytes);
    for (var i = xmlBytes.length; i < padded.length; i++) {
      padded[i] = 0x20;
    }
    xmlBytes = padded;
  }
  final int xmlLogicalLength = xmlBytes.length;
  final int totalLogical = xmlLogicalStart + xmlLogicalLength;

  // --- assemble the logical stream: header + sections + XML -----------------
  final logicalBuf = Uint8List(totalLogical);
  var cursor = _fileHeaderLength;
  for (final bytes in sectionBytes) {
    logicalBuf.setAll(cursor, bytes);
    cursor += bytes.length;
  }
  logicalBuf.setRange(xmlLogicalStart, totalLogical, xmlBytes);

  final logicalBd = ByteData.sublistView(logicalBuf);
  _writeAscii(logicalBuf, 0, 'ASTM-E57'); // Table 1: fileSignature
  logicalBd.setUint32(8, 1, Endian.little); // versionMajor shall be 1
  logicalBd.setUint32(12, 0, Endian.little); // versionMinor shall be 0
  // physical end of the last logical byte, then zero-fill to a full page.
  final int physicalEnd = logicalToPhysical(totalLogical - 1) + 1;
  final int fileLength = _roundUpTo(physicalEnd, _pageSize);
  logicalBd.setUint64(16, fileLength, Endian.little); // fileLength
  logicalBd.setUint64(
    24,
    logicalToPhysical(xmlLogicalStart),
    Endian.little,
  ); // xmlOffset (physical)
  logicalBd.setUint64(32, xmlLogicalLength, Endian.little); // xmlLength
  logicalBd.setUint64(40, _pageSize, Endian.little); // pageSize shall be 1024

  // --- page / CRC layer (§6.2.1–6.2.3): 1020 payload + 4-byte CRC-32C ------
  final out = Uint8List(fileLength);
  final outBd = ByteData.sublistView(out);
  for (var page = 0; page * _pageSize < fileLength; page++) {
    final int logicalBase = page * _pagePayload;
    var o = page * _pageSize;
    for (var j = 0; j < _pagePayload; j++) {
      final int l = logicalBase + j;
      out[o++] = l < totalLogical ? logicalBuf[l] : 0; // §6.2.2 zero fill
    }
    outBd.setUint32(
      page * _pageSize + _pagePayload,
      _crc32c(out, page * _pageSize, _pagePayload),
      Endian.big, // CRC stored big-endian (matches real-world writers)
    );
  }
  return out;
}

/// Splits [pointCount] points into `(offset, count)` chunks of at most
/// [maxPointsPerChunk] — the bounded "scan positions" of the export.
///
/// Exposed (and parameterised) so tests can exercise multi-vector3D grouping
/// without building a million-point cloud.
List<(int, int)> e57PointChunks(int pointCount, int maxPointsPerChunk) {
  if (maxPointsPerChunk < 1) {
    throw RangeError.range(maxPointsPerChunk, 1, null, 'maxPointsPerChunk');
  }
  final chunks = <(int, int)>[];
  var start = 0;
  while (start < pointCount) {
    final count = (pointCount - start) < maxPointsPerChunk
        ? (pointCount - start)
        : maxPointsPerChunk;
    chunks.add((start, count));
    start += count;
  }
  return chunks;
}

// ---------------------------------------------------------------------------
// Binary section: CompressedVectorSectionHeader + DATA packets + index packet
// ---------------------------------------------------------------------------

Uint8List _buildSection(
  _SectionPlan section,
  Float32List positions,
  Uint8List? colors,
  Uint32List? samples,
  Uint8List? classes,
  int streamCount,
  int recordsPerPacket,
  int dataPhysicalOffset,
  int indexPhysicalOffset,
) {
  // Copies on add: `packet` below is one reused 64 KB buffer, so a zero-copy
  // builder would keep views into it and every earlier packet would silently
  // become a copy of the last one written (files with more than one DATA
  // packet were unreadable — caught by the libE57Format-based reader).
  final body = BytesBuilder();
  final packet = Uint8List(_dataPacketMaxLength);
  final packetBd = ByteData.sublistView(packet);
  // Lane widths of one record: 8 (x) + 8 (y) + 8 (z) [+ 3 × colour]
  // [+ 4 sample count] [+ 1 class].
  const int colorBase = 24;
  final int sampleBase = colorBase + (colors != null ? 3 : 0);
  final int classBase = sampleBase + (samples != null ? 4 : 0);
  final int recordBytes = classBase + (classes != null ? 1 : 0);

  var remaining = section.pointCount;
  var i = section.pointOffset;
  while (remaining > 0) {
    final n = remaining < recordsPerPacket ? remaining : recordsPerPacket;
    // SoA fill: bytestreams in prototype order — 0..2 X/Y/Z doubles,
    // 3..5 R/G/B bytes, 6 the u32 sample count, 7 the u8 class. Lanes
    // start at `base`; record k sits at base + laneWidth*k within each lane.
    final int base = 6 + 2 * streamCount;
    for (var k = 0; k < n; k++) {
      packetBd.setFloat64(base + 8 * k, positions[i * 3], Endian.little);
      packetBd.setFloat64(
        base + 8 * n + 8 * k,
        positions[i * 3 + 1],
        Endian.little,
      );
      packetBd.setFloat64(
        base + 16 * n + 8 * k,
        positions[i * 3 + 2],
        Endian.little,
      );
      if (colors != null) {
        packet[base + colorBase * n + k] = colors[i * 4];
        packet[base + (colorBase + 1) * n + k] = colors[i * 4 + 1];
        packet[base + (colorBase + 2) * n + k] = colors[i * 4 + 2];
      }
      if (samples != null) {
        packetBd.setUint32(
          base + sampleBase * n + 4 * k,
          samples[i],
          Endian.little,
        );
      }
      if (classes != null) {
        packet[base + classBase * n + k] = classes[i];
      }
      i++;
    }
    // Header + per-bytestream lengths, then zero-pad to a multiple of 4.
    packetBd.setUint8(0, 1); // packetType: DATA_PACKET
    packetBd.setUint8(1, 0); // packetFlags: none
    for (var s = 0; s < streamCount; s++) {
      packetBd.setUint16(
        6 + 2 * s,
        s < 3 ? 8 * n : (s >= 6 && samples != null ? 4 * n : n),
        Endian.little,
      );
    }
    final int rawLength = 6 + 2 * streamCount + n * recordBytes;
    final int packetLength = _roundUp4(rawLength);
    for (var z = rawLength; z < packetLength; z++) {
      packet[z] = 0;
    }
    packetBd.setUint16(2, packetLength - 1, Endian.little);
    packetBd.setUint16(4, streamCount, Endian.little);
    body.add(Uint8List.sublistView(packet, 0, packetLength));
    remaining -= n;
  }

  // One level-0 index packet (as libE57Format writes): 16-byte header +
  // one 16-byte entry pointing at the first data packet.
  final index = Uint8List(32);
  final indexBd = ByteData.sublistView(index);
  indexBd.setUint8(0, 0); // packetType: INDEX_PACKET
  indexBd.setUint8(1, 0); // packetFlags
  indexBd.setUint16(2, 31, Endian.little); // packetLogicalLengthMinus1
  indexBd.setUint16(4, 1, Endian.little); // entryCount
  indexBd.setUint8(6, 0); // indexLevel 0
  indexBd.setUint64(16, 0, Endian.little); // chunkRecordNumber 0
  indexBd.setUint64(24, dataPhysicalOffset, Endian.little);

  final int sectionLength = 32 + body.length + 32;
  final header = Uint8List(32);
  final headerBd = ByteData.sublistView(header);
  headerBd.setUint8(0, 1); // sectionId: COMPRESSED_VECTOR_SECTION
  headerBd.setUint64(8, sectionLength, Endian.little); // sectionLogicalLength
  headerBd.setUint64(16, dataPhysicalOffset, Endian.little);
  headerBd.setUint64(24, indexPhysicalOffset, Endian.little);

  final out = BytesBuilder(copy: false)
    ..add(header)
    ..add(body.toBytes())
    ..add(index);
  return out.toBytes();
}

// ---------------------------------------------------------------------------
// XML section
// ---------------------------------------------------------------------------

/// The Data3D `description` sentence for [scan]'s saved cloud (Table 13's
/// optional String element), or null when the scan states no origin — the
/// element is then omitted and the XML stays byte-identical to before.
String? _e57Description(Scan scan, int pointCount) {
  final origin = scan.pointCloudOrigin;
  if (origin == null) return null;
  final confidence = origin == PointCloudOrigin.lastFrameDepth;
  return 'Point cloud ${origin.sentence(count: pointCount, confidence: confidence)}; '
      'points in the scan-local world frame (gravity-aligned, Y up, metres).';
}

String _buildXml(
  Scan scan,
  List<_SectionPlan> sections,
  List<_Bounds> bounds,
  bool hasColors,
  bool hasSamples,
  bool hasClass,
  int Function(int logicalStart) physicalOffsetOf, {
  required bool includeLocation,
}) {
  final sb = StringBuffer();
  sb.write('<?xml version="1.0" encoding="UTF-8"?>\n');
  sb.write('<e57Root type="Structure"\n');
  sb.write('         xmlns="$_e57NamespaceUri">\n');
  sb.write(
    '  <formatName type="String">'
    "${_cdata('ASTM E57 3D Imaging Data File')}</formatName>\n",
  );
  sb.write('  <guid type="String">${_cdata(_guidOf(scan, -1))}</guid>\n');
  sb.write('  <versionMajor type="Integer">1</versionMajor>\n');
  sb.write('  <versionMinor type="Integer">0</versionMinor>\n');
  sb.write(
    '  <e57LibraryVersion type="String">'
    "${_cdata('Structura E57 exporter 1.0')}</e57LibraryVersion>\n",
  );
  // DateTime Structure: seconds since the GPS epoch (1980-01-06 UTC),
  // §8.4 DateTime; phone clock → isAtomicClockReferenced 0 (honest).
  final double gpsSeconds =
      scan.createdAt.toUtc().millisecondsSinceEpoch / 1000 - _gpsEpochSeconds;
  sb.write('  <creationDateTime type="Structure">\n');
  sb.write(
      '    <dateTimeValue type="Float">${_floatText(gpsSeconds)}</dateTimeValue>\n',);
  sb.write(
      '    <isAtomicClockReferenced type="Integer">0</isAtomicClockReferenced>\n',);
  sb.write('  </creationDateTime>\n');
  // The GPS origin leaves the device only when the caller opted in (the
  // same per-export choice the PDF report and review bundle offer).
  if (scan.geo != null && includeLocation) {
    final geo = scan.geo!;
    sb.write(
      '  <coordinateMetadata type="String">'
      '${_cdata(
        'Points are in the scan-local ARCore world frame (gravity-aligned, '
        'Y up, metres). WGS84 (EPSG:4979) origin of the scan frame: '
        'lat=${geo.latitude}, lon=${geo.longitude}, '
        'alt=${geo.altitude} m (horizontal accuracy ${geo.horizontalAccuracy} m). '
        'ARCore +X bearing ${geo.worldYawOffsetDegrees} degrees clockwise from East.',
      )}</coordinateMetadata>\n',
    );
  }
  if (sections.isEmpty) {
    // A Vector may have zero children (§8.3.8.2) — nothing to export.
    sb.write('  <data3D type="Vector" allowHeterogeneousChildren="1"/>\n');
  } else {
    sb.write('  <data3D type="Vector" allowHeterogeneousChildren="1">\n');
    for (var s = 0; s < sections.length; s++) {
      final section = sections[s];
      final b = bounds[s];
      sb.write('    <vectorChild type="Structure">\n');
      sb.write(
          '      <guid type="String">${_cdata(_guidOf(scan, s))}</guid>\n',);
      final name = scan.name.isEmpty ? 'Scan' : scan.name;
      sb.write(
        "      <name type=\"String\">${_cdata('$name #${s + 1} of ${sections.length}')}"
        "</name>\n",
      );
      // Table 13's optional `description` String: where the saved cloud
      // comes from, when the scan states it (old scans omit the element —
      // byte-identical export). One honest sentence, e.g. "Point cloud
      // derived from the processed mesh (67,884 points); no per-point
      // confidence values."
      final description = _e57Description(scan, section.pointCount);
      if (description != null) {
        sb.write(
          '      <description type="String">${_cdata(description)}</description>\n',
        );
      }
      // Standard Data3D sensor elements only (Table 13): there is no
      // `sensorSoftware` element in E2807-11, so the producing app is named
      // via sensorVendor and sensorSoftwareVersion.
      sb.write(
        "      <sensorVendor type=\"String\">${_cdata('Structura')}</sensorVendor>\n",
      );
      sb.write(
        '      <sensorSoftwareVersion type="String">'
        "${_cdata('Structura ${scan.quality.label}')}</sensorSoftwareVersion>\n",
      );
      // pose omitted: points are in the file-level coordinate system, so the
      // identity transform is implied (§8.4.3.1(2)).
      sb.write(
        '      <points type="CompressedVector" '
        'fileOffset="${physicalOffsetOf(section.logicalStart)}" '
        'recordCount="${section.pointCount}">\n',
      );
      sb.write('        <prototype type="Structure">\n');
      sb.write('          <cartesianX type="Float" precision="double"/>\n');
      sb.write('          <cartesianY type="Float" precision="double"/>\n');
      sb.write('          <cartesianZ type="Float" precision="double"/>\n');
      if (hasColors) {
        sb.write(
            '          <colorRed type="Integer" minimum="0" maximum="255"/>\n',);
        sb.write(
            '          <colorGreen type="Integer" minimum="0" maximum="255"/>\n',);
        sb.write(
            '          <colorBlue type="Integer" minimum="0" maximum="255"/>\n',);
      }
      // Two non-standard per-point fields, written ONLY when the cloud
      // carries them (E2807-11 §8.3: prototype elements beyond the standard
      // ones are legal; readers keep or drop unknown fields, they never
      // break). `sampleCount` — how many samples or observations were fused
      // into the point (u32, bitPack = 32 raw bits). `classification` — the
      // app's class code (u8), the same vocabulary the LAS exporter writes
      // into its classification byte (LAS-valid codes 0–31 pass through,
      // app-only codes 32+ degrade to 1 = unclassified there; here the
      // code is kept verbatim).
      if (hasSamples) {
        sb.write(
          '          <sampleCount type="Integer" minimum="0" '
          'maximum="4294967295"/>\n',
        );
      }
      if (hasClass) {
        sb.write(
          '          <classification type="Integer" minimum="0" '
          'maximum="255"/>\n',
        );
      }
      sb.write('        </prototype>\n');
      // Empty codecs vector: every prototype element uses the default
      // bitPackCodec (§8.3.9.3(5)) — uncompressed in E57 terms.
      sb.write(
          '        <codecs type="Vector" allowHeterogeneousChildren="1"/>\n',);
      sb.write('      </points>\n');
      sb.write('      <cartesianBounds type="Structure">\n');
      sb.write(
          '        <xMinimum type="Float">${_floatText(b.minX)}</xMinimum>\n',);
      sb.write(
          '        <xMaximum type="Float">${_floatText(b.maxX)}</xMaximum>\n',);
      sb.write(
          '        <yMinimum type="Float">${_floatText(b.minY)}</yMinimum>\n',);
      sb.write(
          '        <yMaximum type="Float">${_floatText(b.maxY)}</yMaximum>\n',);
      sb.write(
          '        <zMinimum type="Float">${_floatText(b.minZ)}</zMinimum>\n',);
      sb.write(
          '        <zMaximum type="Float">${_floatText(b.maxZ)}</zMaximum>\n',);
      sb.write('      </cartesianBounds>\n');
      if (hasColors) {
        sb.write('      <colorLimits type="Structure">\n');
        for (final channel in const ['Red', 'Green', 'Blue']) {
          sb.write(
              '        <color${channel}Minimum type="Integer">0</color${channel}Minimum>\n',);
          sb.write(
              '        <color${channel}Maximum type="Integer">255</color${channel}Maximum>\n',);
        }
        sb.write('      </colorLimits>\n');
      }
      sb.write('    </vectorChild>\n');
    }
    sb.write('  </data3D>\n');
  }
  sb.write('</e57Root>\n');
  return sb.toString();
}

// ---------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------

class _SectionPlan {
  _SectionPlan({
    required this.logicalStart,
    required this.dataLogicalStart,
    required this.pointOffset,
    required this.pointCount,
  });

  /// Logical offset of the 32-byte CompressedVector section header.
  final int logicalStart;

  /// Logical offset of the first DATA packet.
  final int dataLogicalStart;

  final int pointOffset;
  final int pointCount;

  late final int indexLogicalStart;
  late int logicalLength;
}

class _Bounds {
  const _Bounds(
    this.minX,
    this.maxX,
    this.minY,
    this.maxY,
    this.minZ,
    this.maxZ,
  );

  final double minX, maxX, minY, maxY, minZ, maxZ;
}

_Bounds _boundsOf(Float32List positions, int start, int count) {
  var minX = double.infinity, minY = double.infinity, minZ = double.infinity;
  var maxX = -double.infinity, maxY = -double.infinity, maxZ = -double.infinity;
  for (var i = start; i < start + count; i++) {
    final x = positions[i * 3],
        y = positions[i * 3 + 1],
        z = positions[i * 3 + 2];
    if (x < minX) minX = x;
    if (y < minY) minY = y;
    if (z < minZ) minZ = z;
    if (x > maxX) maxX = x;
    if (y > maxY) maxY = y;
    if (z > maxZ) maxZ = z;
  }
  if (!minX.isFinite ||
      !maxX.isFinite ||
      !minY.isFinite ||
      !maxY.isFinite ||
      !minZ.isFinite ||
      !maxZ.isFinite) {
    throw ArgumentError(
      'E57 export requires finite coordinates '
      '(found NaN/infinity in the scan geometry)',
    );
  }
  return _Bounds(minX, maxX, minY, maxY, minZ, maxZ);
}

/// xsd:double text (§8.3.4.2): round-trip shortest form, no negative zero,
/// no INF/NaN.
String _floatText(double v) {
  if (v.isNaN || v.isInfinite) {
    throw ArgumentError.value(v, 'value', 'E57 Float values must be finite');
  }
  if (v == 0) {
    return '0'; // §8.3.4.2 forbids "-0"
  }
  return v.toString();
}

/// CDATA body with `]]>` split so the section cannot terminate early
/// (§8.3.5.2). The markers live in constants because Dart's scanner chokes
/// on this bracket-laden text inside a string interpolation.
String _cdata(String s) {
  const open = '<![CDATA[';
  const close = ']]>';
  const escaped = ']]]]><![CDATA[>';
  return '$open${s.replaceAll(close, escaped)}$close';
}

/// Deterministic GUID for the file (`which < 0`) or scan position [which]:
/// FNV-1a over the scan id — same scheme as the LAS exporter, no [Random].
String _guidOf(Scan scan, int which) {
  final seed = which < 0 ? '${scan.id}|e57-root' : '${scan.id}|e57-$which';
  final a = _fnv1a32('$seed|guid1');
  final b = _fnv1a32('$seed|guid2');
  final c = _fnv1a32('$seed|guid3');
  final d = _fnv1a32('$seed|guid4');
  String hex(int v, int width) => v.toRadixString(16).padLeft(width, '0');
  return '${hex(a, 8)}-${hex(b >> 16, 4)}-${hex(b & 0xFFFF, 4)}-'
      '${hex(c >> 16, 4)}-${hex(c & 0xFFFF, 4)}${hex(d, 8)}';
}

void _writeAscii(Uint8List target, int offset, String s) {
  for (var i = 0; i < s.length; i++) {
    target[offset + i] = s.codeUnitAt(i) & 0x7F;
  }
}

int _roundUp4(int v) => (v + 3) & ~3;

int _roundUpTo(int v, int multiple) =>
    ((v + multiple - 1) ~/ multiple) * multiple;

final List<int> _crc32cTable = _buildCrc32cTable();

/// CRC-32C (Castagnoli, iSCSI — IETF RFC 3720 §B.4), the page checksum
/// polynomial mandated by §6.2.3.
List<int> _buildCrc32cTable() {
  final table = List<int>.filled(256, 0);
  for (var i = 0; i < 256; i++) {
    var c = i;
    for (var b = 0; b < 8; b++) {
      c = (c & 1) != 0 ? (c >>> 1) ^ 0x82F63B78 : c >>> 1;
    }
    table[i] = c;
  }
  return table;
}

int _crc32c(Uint8List data, int start, int length) {
  var crc = 0xFFFFFFFF;
  for (var i = start; i < start + length; i++) {
    crc = (crc >>> 8) ^ _crc32cTable[(crc ^ data[i]) & 0xFF];
  }
  return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}

/// FNV-1a 32-bit — stable across runs and platforms (mirrors las_exporter).
int _fnv1a32(String s) {
  var h = 0x811C9DC5;
  for (var i = 0; i < s.length; i++) {
    final cu = s.codeUnitAt(i);
    h = _fnvMix(h, cu & 0xFF);
    h = _fnvMix(h, (cu >> 8) & 0xFF);
  }
  return h;
}

int _fnvMix(int h, int byte) {
  h ^= byte & 0xFF;
  final lo = h & 0xFFFF, hi = h >> 16;
  return ((lo * 0x01000193) + ((hi * 0x01000193) << 16)) & 0xFFFFFFFF;
}
