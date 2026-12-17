import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter/services.dart';

import '../export/exporters.dart';
import '../model/capture_report.dart';
import '../model/scan.dart';
import '../vectorize/persistence.dart';
import '../vectorize/point_claim.dart';
import 'review_bundle_formats.dart';

/// Everything needed to build a review bundle for one scan.
///
/// Privacy contract (fixed by the product owner, enforced by [buildReviewBundle]):
/// STR1 frame recordings are NEVER read or included; GPS coordinates are
/// included ONLY when [includeLocation] is true; everything else (mesh,
/// diagnostics, report, calibration, app/device info, notes) is included.
class ReviewBundleRequest {
  const ReviewBundleRequest({
    required this.scan,
    this.notes = '',
    this.includeLocation = false,
    this.appInfo = const {},
  });

  final Scan scan;

  /// The user's notes for this scan; empty means no notes file in the bundle.
  final String notes;

  /// Opt-in for the scan's GPS geotag (`location.json`). Default false —
  /// bundles carry no location unless the caller explicitly asks.
  final bool includeLocation;

  /// App/device facts for the manifest ("app": {...}), e.g. version, platform.
  final Map<String, String> appInfo;
}

/// Pure: builds the zip bytes of a self-describing review bundle in memory.
///
/// Never throws for missing data — missing pieces (no diagnostics, empty
/// mesh, no notes, no location …) are recorded in the manifest's "omitted"
/// list instead. The layout and the README text an engineer or AI agent reads
/// live in `review_bundle_formats.dart`.
///
/// [clock] injects the manifest creation time (tests fix it for determinism);
/// defaults to the current UTC time.
Future<Uint8List> buildReviewBundle(
  ReviewBundleRequest request, {
  DateTime Function()? clock,
}) async {
  final now = (clock ?? DateTime.now).call().toUtc();
  final scan = request.scan;
  final omitted = <String>[];
  final files = <_BundleFile>[];

  void addText(String path, String text) =>
      files.add(_BundleFile(path, Uint8List.fromList(utf8.encode(text))));

  // Location travels ONLY on an explicit opt-in AND when the scan has a fix.
  final locationIncluded = request.includeLocation && scan.geo != null;
  if (!locationIncluded) {
    omitted.add(
      scan.geo == null
          ? 'location.json — the scan has no geotag'
          : 'location.json — the scan is geotagged, but location was not '
              'requested for this bundle (manifest.locationIncluded is false)',
    );
  }
  if (scan.recordingPath != null) {
    // Named explicitly so the manifest is honest about the one artifact that
    // is never allowed into a bundle.
    omitted.add(
      'STR1 frame recording — never included '
      '(recordings contain camera frames)',
    );
  }

  // ── scan.json — the store's metadata shape, assembled from Scan fields ────
  // (ScanStore has no public helper for its JSON; this is the equivalent map,
  // minus recordingPath — which points at a STR1 recording — and minus geo
  // unless location was requested.)
  final meta = _scanMetadata(scan, includeLocation: locationIncluded);
  addText('scan.json', _prettyJson.convert(meta));

  // ── report.json — the facts the in-app Report tab shows ───────────────────
  addText(
    'report.json',
    _prettyJson.convert(_reportJson(scan, locationIncluded: locationIncluded)),
  );

  // ── diagnostics.json — the native pipeline report, verbatim ───────────────
  final diagnostics = _decodeJson(scan.diagnosticsJson);
  if (diagnostics == null) {
    omitted.add(
      scan.diagnosticsJson == null
          ? 'diagnostics.json — the scan has no diagnostics JSON'
          : 'diagnostics.json — the diagnostics JSON is corrupt and could '
              'not be parsed',
    );
  } else {
    addText('diagnostics.json', _prettyJson.convert(diagnostics));
  }

  // ── mesh.ply — the existing binary PLY encoder ────────────────────────────
  Uint8List? meshBytes;
  if (!scan.mesh.isEmpty) {
    try {
      meshBytes = MeshExporters.encodePlyMesh(scan.mesh);
    } catch (_) {
      meshBytes = null; // encoding must never lose the rest of the bundle
    }
  }
  if (meshBytes == null) {
    final missingCloud = scan.pointCloud;
    final cloudNote = missingCloud != null && !missingCloud.isEmpty
        ? (scan.pointCloudOrigin == PointCloudOrigin.fusedVoxels
            ? ' (a point cloud of ${missingCloud.count} points exists and is '
                'written as points.ply — unless its encoding fails, in which '
                'case points.ply is listed below as not encoded)'
            : ' (a point cloud of ${missingCloud.count} points exists; bundles '
                'carry the mesh only)')
        : '';
    omitted.add('mesh.ply — the scan has no mesh geometry$cloudNote');
  } else {
    files.add(_BundleFile('mesh.ply', meshBytes));
  }

  // ── points.ply — only for a `fused-voxels` scan ───────────────────────────
  // Decision (CONTRACT v2 section 1, "points are the scan"): the bundle
  // carries the geometry that IS the scan. For a `fused-voxels` scan the
  // plugin's points are that geometry — on iOS never the mesh's vertices;
  // on Android they ARE the Surface Nets vertices, so the cloud and the
  // mesh can hold the same positions there (CONTRACT §1). They travel
  // beside mesh.ply — written by the SAME PLY cloud encoder the point
  // export uses, no second writer; when the encode throws, points.ply is
  // listed under what could not be encoded (the catch below), never
  // silently dropped. For a meshed scan of the OTHER origins the saved
  // cloud is the vertex array the mesh pass derived (`cloudFromMesh`,
  // lib/mesh/scan_processor.dart), so mesh.ply already carries it and a
  // points.ply would duplicate the mesh — it is not written, and these
  // bundles stay byte-for-byte today's shape. A scan without a mesh never
  // reaches that argument: its cloud rides points.ply only when the origin
  // is `fused-voxels` (see the omitted-mesh note above for the other
  // origins). `primitives.json` is unaffected: it declares the mesh pass
  // it counts.
  final scanCloud = scan.pointCloud;
  if (scan.pointCloudOrigin == PointCloudOrigin.fusedVoxels &&
      scanCloud != null &&
      !scanCloud.isEmpty) {
    try {
      // The CLAIMED copy (D-8): unclassified points on a saved fitted plane
      // export under its class code — a copy, the stored scan is never
      // rewritten. Without fitted objects this is the same instance and the
      // bundle stays byte-for-byte today's.
      files.add(
        _BundleFile(
          'points.ply',
          MeshExporters.encodePlyCloud(
            claimPlaneClasses(scan) ?? scanCloud,
            origin: scan.pointCloudOrigin,
          ),
        ),
      );
    } catch (_) {
      omitted.add('points.ply — the point cloud could not be encoded');
    }
  }

  // ── measurements.json — scale calibrations (empty list + hint when none) ──
  final measurements = _referenceMeasurements(scan);
  addText(
    'measurements.json',
    _prettyJson.convert({
      'measurements': measurements,
      if (measurements.isEmpty) 'hint': reviewBundleMeasurementHint,
    }),
  );

  // ── primitives.json — the fitted vector objects' sidecar, verbatim shape ──
  final primitives = scan.primitives;
  if (primitives != null && primitives.isNotEmpty) {
    final vertexCount = scan.mesh.vertexCount;
    addText(
      primitivesFileName,
      encodePrimitivesJson(
        objects: primitives,
        fittedMesh: fittedMeshForScan(scan),
        voxelSizeMeters: voxelSizeFromDiagnosticsJson(scan.diagnosticsJson),
        pointCount: vertexCount,
        unclaimedPointCount: unclaimedPointCountFor(primitives, vertexCount),
      ),
    );
  } else {
    omitted.add(
      'primitives.json — the scan has no fitted vector objects '
      '(vectorizePlanes OFF, or an older scan)',
    );
  }

  // ── notes.txt — only when the user wrote something ────────────────────────
  final hasNotes = request.notes.trim().isNotEmpty;
  if (hasNotes) {
    addText('notes.txt', request.notes);
  } else {
    omitted.add('notes.txt — no notes were provided');
  }

  // ── location.json — opt-in only ───────────────────────────────────────────
  if (locationIncluded) {
    addText('location.json', _prettyJson.convert(scan.geo!.toJson()));
  }

  // ── README.txt — needs the final omitted list, so it is built last ────────
  addText(
    'README.txt',
    reviewBundleReadme(
      included: [
        'README.txt',
        for (final f in files) f.path,
        'manifest.json',
      ],
      omitted: omitted,
      locationIncluded: locationIncluded,
      // The opt-in colour estimate (ON only): the README is the bundle's
      // self-description for the reviewing engineer/agent, so it must say
      // that the mesh colours are an estimate, not measured appearance.
      colourNote: CaptureReport.fromScan(scan).colourSummary,
    ),
  );

  // ── manifest.json — indexes every other file (it cannot digest itself) ────
  final manifest = <String, dynamic>{
    'formatVersion': reviewBundleFormatVersion,
    'createdAt': now.toIso8601String(),
    'app': request.appInfo,
    'scan': {
      'id': scan.id,
      'name': scan.name,
      'createdAt': scan.createdAt.toIso8601String(),
      'quality': scan.quality.name,
    },
    'files': [
      for (final f in files)
        {
          'path': f.path,
          'bytes': f.bytes.length,
          'sha256': reviewBundleSha256Hex(f.bytes),
        },
    ],
    'omitted': omitted,
    'locationIncluded': locationIncluded,
    'notesIncluded': hasNotes,
    'referenceMeasurements': measurements,
  };
  addText('manifest.json', _prettyJson.convert(manifest));

  final archive = Archive();
  for (final f in files) {
    archive.addFile(ArchiveFile(f.path, f.bytes.length, f.bytes));
  }
  final zip = ZipEncoder().encode(archive);
  return Uint8List.fromList(zip ?? const <int>[]);
}

/// `structura-review-<sanitized scan name or id>-<yyyyMMdd-HHmm>.zip` — safe
/// for every file system: no spaces, slashes or other hostile characters.
String reviewBundleFileName(Scan scan) {
  final stamp = DateTime.now();
  String two(int v) => v.toString().padLeft(2, '0');
  final stampText =
      '${stamp.year}${two(stamp.month)}${two(stamp.day)}-'
      '${two(stamp.hour)}${two(stamp.minute)}';
  var base = _sanitizeFileName(scan.name);
  if (base.isEmpty) base = _sanitizeFileName(scan.id);
  if (base.isEmpty) base = 'scan';
  return 'structura-review-$base-$stampText.zip';
}

/// Pure SHA-256 (FIPS 180-4) of [bytes] as lowercase hex — the digest written
/// into the bundle manifest. `package:crypto` is a dev-only dependency, so
/// lib/ carries this small implementation;
/// `test/review_bundle_test.dart` cross-checks it against package:crypto and
/// the standard vectors on block-boundary sizes.
String reviewBundleSha256Hex(List<int> bytes) {
  const mask = 0xFFFFFFFF;
  const k = <int>[
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, //
    0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
    0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc,
    0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
    0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
    0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3,
    0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5,
    0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
    0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
  ];
  var h = <int>[
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, //
    0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
  ];

  // Padding: message + 0x80 + zeros + 64-bit big-endian bit length.
  final messageLen = bytes.length;
  final paddedLen = (messageLen + 8) ~/ 64 * 64 + 64;
  final data = Uint8List(paddedLen)..setRange(0, messageLen, bytes);
  data[messageLen] = 0x80;
  ByteData.sublistView(data).setUint64(
        paddedLen - 8,
        messageLen * 8,
        Endian.big,
      );

  final w = Uint32List(64);
  final bd = ByteData.sublistView(data);
  for (var block = 0; block < paddedLen; block += 64) {
    for (var t = 0; t < 16; t++) {
      w[t] = bd.getUint32(block + t * 4, Endian.big);
    }
    for (var t = 16; t < 64; t++) {
      final s0 =
          _rotr(w[t - 15], 7) ^ _rotr(w[t - 15], 18) ^ (w[t - 15] >> 3);
      final s1 =
          _rotr(w[t - 2], 17) ^ _rotr(w[t - 2], 19) ^ (w[t - 2] >> 10);
      w[t] = w[t - 16] + s0 + w[t - 7] + s1; // Uint32List wraps mod 2^32
    }
    var a = h[0], b = h[1], c = h[2], d = h[3];
    var e = h[4], f = h[5], g = h[6], hh = h[7];
    for (var t = 0; t < 64; t++) {
      final s1 = _rotr(e, 6) ^ _rotr(e, 11) ^ _rotr(e, 25);
      final ch = (e & f) ^ (~e & g);
      final temp1 = (hh + s1 + ch + k[t] + w[t]) & mask;
      final s0 = _rotr(a, 2) ^ _rotr(a, 13) ^ _rotr(a, 22);
      final maj = (a & b) ^ (a & c) ^ (b & c);
      final temp2 = (s0 + maj) & mask;
      hh = g;
      g = f;
      f = e;
      e = (d + temp1) & mask;
      d = c;
      c = b;
      b = a;
      a = (temp1 + temp2) & mask;
    }
    h = [
      (h[0] + a) & mask,
      (h[1] + b) & mask,
      (h[2] + c) & mask,
      (h[3] + d) & mask,
      (h[4] + e) & mask,
      (h[5] + f) & mask,
      (h[6] + g) & mask,
      (h[7] + hh) & mask,
    ];
  }
  return [for (final v in h) v.toRadixString(16).padLeft(8, '0')].join();
}

int _rotr(int x, int n) => ((x >> n) | (x << (32 - n))) & 0xFFFFFFFF;

/// Native side of the review-bundle export. The Dart side stays pure; this
/// channel only moves finished bytes to a folder the user picked.
class ReviewBundleExporter {
  const ReviewBundleExporter._();

  /// Android: launches a folder picker, writes the zip there, returns
  /// {folderName, fileName}. Null when the user cancelled the picker.
  /// Throws PlatformException('exportFailed') on failure; throws
  /// [UnsupportedError] when the platform has no implementation (iOS, tests)
  /// — detected via MissingPluginException.
  static Future<Map<String, String>?> export({
    required Uint8List bytes,
    required String suggestedName,
  }) async {
    final Object? r;
    try {
      r = await channel.invokeMethod<Object?>('exportReviewBundle', {
        'bytes': bytes,
        'suggestedName': suggestedName,
      });
    } on MissingPluginException {
      throw UnsupportedError(
        'structura/review_bundle has no implementation on this platform.',
      );
    }
    if (r == null) return null; // user cancelled the folder picker
    return _stringMap(r as Map);
  }

  /// App/device facts for the bundle manifest. Empty map when the platform
  /// has no implementation or reports none.
  static Future<Map<String, String>> appInfo() async {
    final Object? r;
    try {
      r = await channel.invokeMethod<Object?>('appInfo');
    } on MissingPluginException {
      return const {};
    } on PlatformException {
      return const {};
    }
    if (r == null) return const {};
    return _stringMap(r as Map);
  }

  static const MethodChannel channel = MethodChannel('structura/review_bundle');

  static Map<String, String> _stringMap(Map<Object?, Object?> raw) => {
        for (final e in raw.entries) e.key.toString(): e.value?.toString() ?? '',
      };
}

// ── internals ────────────────────────────────────────────────────────────────

class _BundleFile {
  const _BundleFile(this.path, this.bytes);

  final String path;
  final Uint8List bytes;
}

const JsonEncoder _prettyJson = JsonEncoder.withIndent('  ');

String _sanitizeFileName(String raw) => raw
    .replaceAll(RegExp(r'[^A-Za-z0-9_-]+'), '_')
    .replaceAll(RegExp(r'^_+|_+$'), '');

Object? _decodeJson(String? raw) {
  if (raw == null) return null;
  try {
    final decoded = json.decode(raw);
    if (decoded is Map) return Map<String, dynamic>.from(decoded);
    return decoded;
  } catch (_) {
    return null;
  }
}

/// The scan metadata exactly as `ScanStore.save` writes it — assembled from
/// the in-memory [Scan] (the store has no public helper for its JSON), with
/// `geo` gated behind the location opt-in and `recordingPath` stripped (it
/// points at a STR1 recording, which bundles never carry).
Map<String, dynamic> _scanMetadata(
  Scan scan, {
  required bool includeLocation,
}) {
  final m = scan.mesh;
  final cloud = scan.pointCloud;
  final bbox = !m.isEmpty
      ? m.dimensions()
      : (cloud != null && !cloud.isEmpty ? cloud.dimensions() : null);
  return {
    'version': 1,
    'id': scan.id,
    'name': scan.name,
    'createdAt': scan.createdAt.toIso8601String(),
    'quality': scan.quality.name,
    'gravityAligned': scan.gravityAligned,
    'triangleCount': m.indices.length ~/ 3,
    'pointCount': cloud?.count ?? 0,
    if (bbox != null)
      'bboxMeters': {'x': bbox.x, 'y': bbox.y, 'z': bbox.z},
    if (includeLocation && scan.geo != null) 'geo': scan.geo!.toJson(),
    'planes': [for (final p in scan.planes) p.toJson()],
    if (scan.loop != null) 'loop': scan.loop!.toJson(),
    if (scan.calibration != null) 'calibration': scan.calibration!.toJson(),
    // Same keys ScanStore.save writes: the accuracy-check spans and the
    // stored loop poses (poses: null until a build writes them).
    if (scan.spans.isNotEmpty)
      'spans': [for (final s in scan.spans) s.toJson()],
    if (scan.loopPoses != null && scan.loopPoses!.isNotEmpty)
      'poses': [for (final p in scan.loopPoses!) p.toJson()],
    // Same key ScanStore.save writes: where the saved cloud comes from.
    if (scan.pointCloudOrigin != null)
      'pointCloudOrigin': scan.pointCloudOrigin!.wireName,
    if (_decodeJson(scan.diagnosticsJson) != null)
      'diagnostics': _decodeJson(scan.diagnosticsJson),
    if (_decodeJson(scan.processMetricsJson) != null)
      'processMetrics': _decodeJson(scan.processMetricsJson),
  };
}

/// The report facts, assembled from the typed [CaptureReport] (the same
/// source the Report tab renders). The GPS accuracy figure is derived from
/// the geotag, so it travels behind the same location opt-in.
Map<String, dynamic> _reportJson(
  Scan scan, {
  required bool locationIncluded,
}) {
  final r = CaptureReport.fromScan(scan);
  final dims = r.dimensionsMeters;
  final cam = r.camera;
  final session = r.session;
  final frames = r.frames;
  final depth = r.depth;
  final fit = r.scaleFit;
  return {
    'quality': scan.quality.name,
    'technologyLabel': r.technologyLabel,
    'simulated': r.simulated,
    'camera': cam == null
        ? null
        : {
            'cameraId': cam.cameraId,
            'cpuWidth': cam.cpuWidth,
            'cpuHeight': cam.cpuHeight,
          },
    'session': session == null
        ? null
        : {
            'durationMs': session.durationMs,
            'trackingMs': session.trackingMs,
            'trackingLostTransitions': session.trackingLostTransitions,
            'depthMs': session.depthMs,
            'freshDepthFrames': session.freshDepthFrames,
          },
    'frames': frames == null
        ? null
        : {
            'acquired': frames.acquired,
            'fresh': frames.fresh,
            'submitted': frames.submitted,
            'integrated': frames.integrated,
            'droppedQueueFull': frames.droppedQueueFull,
            'droppedNoBuffer': frames.droppedNoBuffer,
            'failedFrames': frames.failedFrames,
          },
    'depth': depth == null
        ? null
        : {
            'meanDepthMeters': depth.meanDepthMeters,
            'maxDepthMeters': depth.maxDepthMeters,
            'confidenceGated': depth.confidenceGated,
            'framesNoConfidence': depth.framesNoConfidence,
          },
    'pointCount': r.pointCount,
    'pointCloudOrigin': scan.pointCloudOrigin?.wireName,
    'triangleCount': r.triangleCount,
    'planeCount': r.planeCount,
    'keyframeCount': r.keyframeCount,
    'dimensionsMeters':
        dims == null ? null : {'x': dims.x, 'y': dims.y, 'z': dims.z},
    'approximateDimensions': r.approximateDimensions,
    'geoAccuracyMeters': locationIncluded ? r.geoAccuracyMeters : null,
    'recommendations': r.recommendations,
    // The span accuracy check (plan I03): every span with its role, tape
    // and scan lengths, the withheld spans' signed differences in metres
    // and percent, the fit, and the verdict ("not checked" when fewer than
    // two check spans were withheld) — no accuracy claim beyond these.
    'accuracy': {
      'spans': [
        for (final s in scan.spans)
          {
            'role': s.role.wireName,
            'tapeMeters': s.tapeMeters,
            'scanMeters': s.scanMeters,
            'createdAt': s.createdAt.toIso8601String(),
            if (s.label != null) 'label': s.label,
          },
      ],
      'scaleFit': fit == null
          ? null
          : {
              'factor': fit.factor,
              'controlSpans': fit.controlCount,
              'withheldCheckSpans': fit.checks.length,
              if (fit.checked) 'rmsMeters': fit.rmsMeters,
            },
      'verdict': r.accuracyVerdict,
      // Loop seam from stored poses (null until a build stores poses).
      'loopSeam': r.loopSeam == null
          ? null
          : {
              'method': LoopSeamMeasurement.methodName,
              'gapMeters': r.loopSeam!.gapMeters,
              'pathMeters': r.loopSeam!.pathMeters,
              'poseCount': r.loopSeam!.poseCount,
              'summary': r.loopSeamSummary,
            },
    },
    // Absolute coverage (I04): the three measured shares under the named
    // `coverage` key — present ONLY for scans that recorded them, so older
    // bundles are byte-identical to before.
    if (r.coverageShares != null) 'coverage': r.coverageShares!.toJson(),
    // The opt-in colour estimate (ON only): the bundle states plainly that
    // mesh.ply's vertex colours were neutralised by estimate, with the
    // applied chroma offsets. Absent for "as seen" scans.
    if (r.colourSummary != null)
      'colour': {
        'neutralisedByEstimate': true,
        'appliedCbOffset': r.colourCbOffset,
        'appliedCrOffset': r.colourCrOffset,
        'note': r.colourSummary,
      },
  };
}

/// The user's scale calibrations and accuracy spans as plain facts: the
/// calibration (measured vs reference length, signed error, correction
/// factor, date), then one entry per span (role, tape vs scan length, and
/// for withheld check spans the signed difference under the fit) and the
/// fit summary when any span exists.
List<Map<String, dynamic>> _referenceMeasurements(Scan scan) {
  final cal = scan.calibration;
  final out = <Map<String, dynamic>>[
    if (cal != null)
      {
        'kind': 'scaleCalibration',
        'referenceMeters': cal.referenceMeters,
        'measuredMeters': cal.measuredMeters,
        'errorMeters': cal.measuredMeters - cal.referenceMeters,
        'errorPercent': (cal.factor - 1) * 100,
        'factor': cal.factor,
        'createdAt': cal.createdAt.toIso8601String(),
      },
  ];
  if (scan.spans.isEmpty) return out;
  final fit = ScaleFit.fromSpans(scan.spans);
  for (final c in fit.all) {
    final s = c.span;
    out.add({
      'kind': 'span',
      'role': s.role.wireName,
      'tapeMeters': s.tapeMeters,
      'scanMeters': s.scanMeters,
      'differenceMeters': c.differenceMeters,
      'relativePercent': c.relativePercent,
      'createdAt': s.createdAt.toIso8601String(),
      if (s.label != null) 'label': s.label,
    });
  }
  out.add({
    'kind': 'scaleFit',
    'factor': fit.factor,
    'controlSpans': fit.controlCount,
    'withheldCheckSpans': fit.checks.length,
    'checked': fit.checked,
    if (fit.checked) 'rmsMeters': fit.rmsMeters,
  });
  return out;
}
