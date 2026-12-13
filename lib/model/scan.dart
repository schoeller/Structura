import 'dart:typed_data';

import 'package:vector_math/vector_math_64.dart';

import '../vectorize/plane_objects.dart';

/// The capture quality Structura actually achieved for a scan. We label this
/// honestly and never present a depth-from-motion scan as LiDAR-clean.
enum CaptureQuality {
  /// Dedicated LiDAR / ToF sensor (iPhone Pro, iPad Pro, some Android ToF).
  lidar,

  /// ARCore Depth from a phone WITHOUT a ToF sensor (depth-from-motion). Noisier.
  depthFromMotion,

  /// Unknown / not reported by the platform.
  unknown,
}

extension CaptureQualityLabel on CaptureQuality {
  String get label => switch (this) {
        CaptureQuality.lidar => 'LiDAR',
        CaptureQuality.depthFromMotion => 'Depth (motion)',
        CaptureQuality.unknown => 'Unknown',
      };
}

/// Where a scan's SAVED point cloud ([Scan.pointCloud] — `cloud.stc1`, the
/// cloud every point-cloud export reads) actually comes from.
///
/// The honest provenance the capability docs used to conflate: on iOS the
/// native STC1 handed over at finish is ONE camera frame's `sceneDepth`
/// (with per-point confidence) — see
/// `ios/Runner/StructuraCapturePlugin.swift` (`fuseCloudToBlob`, fed from
/// `lastFrame` only) — while Android's native STC1 is the whole fused
/// TSDF surface (no per-point confidence). EITHER WAY, post-capture
/// processing ([ScanProcessor.process] / the viewer's Optimize, merge,
/// straighten and undo paths) REPLACES the saved cloud with the processed
/// mesh's vertices (`cloudFromMesh`), which carry no confidence at all.
/// The saved cloud is therefore described by the value stored here, never
/// by the capture quality label.
enum PointCloudOrigin {
  /// The native iOS STC1: points unprojected from the LAST camera frame's
  /// `sceneDepth` only — one field of view, per-point confidence kept.
  lastFrameDepth,

  /// The native Android STC1: the fused TSDF surface cloud of the whole
  /// scan (its vertices ARE the extracted mesh's vertices); no per-point
  /// confidence.
  fusedDepth,

  /// The processed mesh's vertices ([cloudFromMesh] and the viewer's
  /// Optimize / merge / straighten / undo paths) — no per-point confidence.
  processedMesh;

  /// The name written to scan.json / review bundles / export headers.
  /// Kebab-case, stable across releases — a persisted value, not [name].
  String get wireName => switch (this) {
        PointCloudOrigin.lastFrameDepth => 'last-frame-depth',
        PointCloudOrigin.fusedDepth => 'fused-depth',
        PointCloudOrigin.processedMesh => 'processed-mesh',
      };

  /// Tolerant parse of a persisted [wireName]: unknown, null or empty →
  /// null, never throws — old scan.json files carry no origin at all and
  /// future builds may add values this one doesn't know.
  static PointCloudOrigin? tryFromName(String? name) {
    for (final v in PointCloudOrigin.values) {
      if (v.wireName == name) return v;
    }
    return null;
  }

  /// The honest one-liner for reports/exports (the [count] of points goes
  /// in separately): what the cloud IS, and whether it carries confidence.
  String sentence({required int count, bool confidence = false}) {
    final tail = confidence
        ? 'per-point confidence kept'
        : 'no confidence values';
    return switch (this) {
      PointCloudOrigin.lastFrameDepth =>
        'last camera frame depth ($count points), $tail',
      PointCloudOrigin.fusedDepth =>
        'fused depth of the whole scan ($count points), $tail',
      PointCloudOrigin.processedMesh =>
        'derived from the processed mesh ($count points), $tail',
    };
  }
}

/// The capture preset a scan was made with (Room / Object / Outdoor).
///
/// Deliberately declared HERE and not in `capture_channel.dart`: that file
/// already imports this one for [Scan]/[ScanPlaneInfo], so importing it back
/// would be a cycle. The values mirror `CaptureMode`'s names one-to-one;
/// `capture_channel.dart` maps between the two ([captureModeAsPreset] /
/// [ScanPreset.asCaptureMode]).
enum ScanPreset {
  room,
  object,
  outdoor;

  /// Parse a persisted/transport name ("room" | "object" | "outdoor").
  /// Unknown or missing names → null, never throws — old scan.json files
  /// carry no preset at all and future natives may add modes this build
  /// doesn't know.
  static ScanPreset? tryFromName(String? name) {
    for (final v in ScanPreset.values) {
      if (v.name == name) return v;
    }
    return null;
  }

  /// The preset recorded in a native diagnostics JSON object — the
  /// `settings.mode` entry the Android plugin serializes at start. Tolerant:
  /// anything but a decoded map with a known mode name yields null, so old
  /// files and replay reports without settings degrade cleanly.
  static ScanPreset? fromDiagnostics(Object? diagnostics) {
    if (diagnostics is! Map) return null;
    final settings = diagnostics['settings'];
    if (settings is! Map) return null;
    final mode = settings['mode'];
    return mode is String ? ScanPreset.tryFromName(mode) : null;
  }

  /// Display label, matching [captureModeLabel]'s wording ("Room",
  /// "Object", "Outdoor").
  String get label => switch (this) {
        ScanPreset.room => 'Room',
        ScanPreset.object => 'Object',
        ScanPreset.outdoor => 'Outdoor',
      };

  /// The honest one-liner for reports: "Captured as Room" etc.
  String get capturedAsLabel => 'Captured as $label';
}

/// A triangle mesh in Structura's canonical form. Right-handed, Y-up, metres.
///
/// Buffers are flat and typed so they cross the platform channel and feed the GL
/// viewer + exporters without per-vertex object churn:
///   - [positions]  3 floats / vertex  (x, y, z) in metres
///   - [normals]    3 floats / vertex  (unit)          — may be empty (derived)
///   - [colors]     4 bytes  / vertex  (r, g, b, a)    — may be empty (untextured)
///   - [indices]    3 uints  / triangle
class MeshData {
  MeshData({
    required this.positions,
    required this.indices,
    Float32List? normals,
    Uint8List? colors,
  })  : normals = normals ?? Float32List(0),
        colors = colors ?? Uint8List(0);

  final Float32List positions;
  final Uint32List indices;
  Float32List normals;
  Uint8List colors;

  int get vertexCount => positions.length ~/ 3;
  int get triangleCount => indices.length ~/ 3;
  bool get hasNormals => normals.isNotEmpty;
  bool get hasColors => colors.isNotEmpty;
  bool get isEmpty => positions.isEmpty || indices.isEmpty;

  /// Axis-aligned bounds in metres. Returns (min, max); zero-vectors when
  /// there are no positions. Bounds cover the POSITIONS, not the index buffer
  /// — an index-less (positions-only) mesh, such as the live fitter's point
  /// clouds, still bounds its points instead of degenerating to zero.
  ///
  /// Vertices with a NaN or infinite coordinate are skipped: a single one
  /// would otherwise poison both corners (min = -inf or NaN, max = +inf or
  /// NaN) and with them every height range derived from the box, such as
  /// the plane classing. When nothing finite remains the result is the same
  /// as for an empty mesh: two zero vectors.
  (Vector3, Vector3) bounds() {
    if (positions.isEmpty) return (Vector3.zero(), Vector3.zero());
    final min = Vector3.all(double.infinity);
    final max = Vector3.all(double.negativeInfinity);
    var finite = 0;
    for (var i = 0; i < positions.length; i += 3) {
      final x = positions[i], y = positions[i + 1], z = positions[i + 2];
      if (!x.isFinite || !y.isFinite || !z.isFinite) continue;
      finite++;
      if (x < min.x) min.x = x;
      if (y < min.y) min.y = y;
      if (z < min.z) min.z = z;
      if (x > max.x) max.x = x;
      if (y > max.y) max.y = y;
      if (z > max.z) max.z = z;
    }
    if (finite == 0) return (Vector3.zero(), Vector3.zero());
    return (min, max);
  }

  /// Bounding-box dimensions (metres): width (x), height (y), depth (z).
  Vector3 dimensions() {
    final (min, max) = bounds();
    return max - min;
  }

  /// Rough on-disk cost estimate for the UI budget meter (uncompressed, bytes).
  int get approxBytes =>
      positions.lengthInBytes +
      normals.lengthInBytes +
      colors.lengthInBytes +
      indices.lengthInBytes;
}

/// A colored point cloud — the raw fusion product before/besides meshing.
class PointCloud {
  PointCloud({
    required this.positions,
    Uint8List? colors,
    Float32List? confidence,
  })  : colors = colors ?? Uint8List(0),
        confidence = confidence ?? Float32List(0);

  /// 3 floats / point (x, y, z) metres.
  final Float32List positions;

  /// 4 bytes / point (r, g, b, a) — may be empty.
  final Uint8List colors;

  /// 1 float / point in [0, 1] — sensor confidence; may be empty.
  final Float32List confidence;

  int get count => positions.length ~/ 3;
  bool get isEmpty => positions.isEmpty;

  /// Bounding-box dimensions (metres): width (x), height (y), depth (z).
  Vector3 dimensions() {
    if (isEmpty) return Vector3.zero();
    var minX = double.infinity, minY = double.infinity, minZ = double.infinity;
    var maxX = -double.infinity,
        maxY = -double.infinity,
        maxZ = -double.infinity;
    for (var i = 0; i < count; i++) {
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
    return Vector3(maxX - minX, maxY - minY, maxZ - minZ);
  }
}

/// A structural surface tracked by ARCore (wall/floor/ceiling/table).
/// ARCore's strongest indoor primitive: metric extents + plane normal in the
/// ARCore world frame (Y-up, gravity-aligned).
class ScanPlaneInfo {
  const ScanPlaneInfo({
    required this.type,
    required this.cx,
    required this.cy,
    required this.cz,
    required this.nx,
    required this.ny,
    required this.nz,
    required this.extentX,
    required this.extentZ,
    required this.polygonVertices,
    this.polygon = const [],
  });

  /// HORIZONTAL_UPWARD (floor/table), HORIZONTAL_DOWNWARD (ceiling), VERTICAL (wall).
  final String type;
  final double cx, cy, cz; // plane centre (ARCore world, metres)
  final double nx, ny, nz; // plane normal (unit)
  final double extentX, extentZ; // metric extents along the plane axes
  final int polygonVertices;

  /// The plane's boundary outline in WORLD coordinates (flat xyz triplets,
  /// CCW when viewed from the normal side) — real outline geometry for CAD
  /// export (§6.4). Empty on scans captured before this field existed (older
  /// files record only the vertex count).
  final List<double> polygon;

  String get surfaceKind => switch (type) {
        'HORIZONTAL_UPWARD' => 'Floor / table',
        'HORIZONTAL_DOWNWARD' => 'Ceiling',
        'VERTICAL' => 'Wall',
        _ => 'Plane',
      };

  /// Scale-corrected copy: centre, extents AND the world-space outline, so a
  /// reference-distance calibration moves every structural product together
  /// with the mesh (normals are directions — unchanged).
  ScanPlaneInfo scaledBy(double factor) => ScanPlaneInfo(
        type: type,
        cx: cx * factor,
        cy: cy * factor,
        cz: cz * factor,
        nx: nx,
        ny: ny,
        nz: nz,
        extentX: extentX * factor,
        extentZ: extentZ * factor,
        polygonVertices: polygonVertices,
        polygon: [for (final v in polygon) v * factor],
      );

  Map<String, dynamic> toJson() => {
        'type': type,
        'cx': cx,
        'cy': cy,
        'cz': cz,
        'nx': nx,
        'ny': ny,
        'nz': nz,
        'extentX': extentX,
        'extentZ': extentZ,
        'polygonVertices': polygonVertices,
        if (polygon.isNotEmpty) 'polygon': polygon,
      };

  /// Tolerant parse, in the style of [ScanCalibration.fromJson]: missing or
  /// null numbers read as 0 (extents as 0, [type] as ''), the polygon only
  /// keeps its numeric entries. Never throws on old or half-written fields —
  /// callers that need stricter validation guard the JSON itself.
  static ScanPlaneInfo fromJson(Map<String, dynamic> j) => ScanPlaneInfo(
        type: j['type'] as String? ?? '',
        cx: (j['cx'] as num?)?.toDouble() ?? 0,
        cy: (j['cy'] as num?)?.toDouble() ?? 0,
        cz: (j['cz'] as num?)?.toDouble() ?? 0,
        nx: (j['nx'] as num?)?.toDouble() ?? 0,
        ny: (j['ny'] as num?)?.toDouble() ?? 0,
        nz: (j['nz'] as num?)?.toDouble() ?? 0,
        extentX: (j['extentX'] as num?)?.toDouble() ?? 0,
        extentZ: (j['extentZ'] as num?)?.toDouble() ?? 0,
        polygonVertices: (j['polygonVertices'] as num?)?.toInt() ?? 0,
        polygon: [
          for (final v in (j['polygon'] as List? ?? const []))
            if (v is num) v.toDouble(),
        ],
      );
}

/// Loop-closure metadata for a scan that walked a full 360° circuit: the
/// tracker detected the return to start and measured how far ARCore's world
/// thinks the two spots are apart — the seam offset the de-drift pass fuses.
/// Null when the scan never closed a loop (or ran on a build without the
/// tracker).
class ScanLoopInfo {
  const ScanLoopInfo({
    required this.closed,
    required this.driftMeters,
    this.pathMeters = 0,
  });

  factory ScanLoopInfo.fromJson(Map<String, dynamic> j) => ScanLoopInfo(
        closed: j['closed'] as bool? ?? false,
        driftMeters: (j['driftMeters'] as num?)?.toDouble() ?? 0,
        pathMeters: (j['pathMeters'] as num?)?.toDouble() ?? 0,
      );

  final bool closed;
  final double driftMeters;

  /// Walking distance accumulated before closure — drift grows with it, so
  /// it's the honest context for [driftMeters].
  final double pathMeters;

  Map<String, dynamic> toJson() => {
        'closed': closed,
        'driftMeters': driftMeters,
        'pathMeters': pathMeters,
      };

  /// One-line honest summary for the viewer/home UI.
  String get summary => closed
      ? 'Loop closed after ${pathMeters.toStringAsFixed(1)} m — '
          'seam offset ≈ ${(driftMeters * 100).toStringAsFixed(0)} cm'
      : 'No loop closure detected';
}

/// Provable-scale calibration: the user measured a span in the scan whose
/// real-world length they know (door frame, tile, tape-measured wall). The
/// ratio measured/reference is ARCore's scale error for that session; the
/// scan carries it for audit and exports can be scaled to match.
class ScanCalibration {
  const ScanCalibration({
    required this.referenceMeters,
    required this.measuredMeters,
    required this.factor,
    required this.createdAt,
  });

  factory ScanCalibration.fromJson(Map<String, dynamic> j) => ScanCalibration(
        referenceMeters: (j['referenceMeters'] as num?)?.toDouble() ?? 0,
        measuredMeters: (j['measuredMeters'] as num?)?.toDouble() ?? 0,
        factor: (j['factor'] as num?)?.toDouble() ?? 1,
        createdAt: DateTime.tryParse(j['createdAt'] as String? ?? '') ??
            DateTime.fromMillisecondsSinceEpoch(0),
      );

  /// The true length the user says the measured span has (metres).
  final double referenceMeters;

  /// What the scan measured for that span before correction (metres).
  final double measuredMeters;

  /// reference / measured — multiply geometry by this to match reality.
  final double factor;
  final DateTime createdAt;

  Map<String, dynamic> toJson() => {
        'referenceMeters': referenceMeters,
        'measuredMeters': measuredMeters,
        'factor': factor,
        'createdAt': createdAt.toIso8601String(),
      };

  /// Honest one-liner: ARCore's scale error, signed.
  String get summary {
    final pct = (factor - 1) * 100;
    final sign = pct >= 0 ? '+' : '';
    return 'ARCore scale was $sign${pct.toStringAsFixed(1)}% off '
        '(measured ${measuredMeters.toStringAsFixed(3)} m vs '
        '${referenceMeters.toStringAsFixed(3)} m reference) — geometry '
        'corrected ×${factor.toStringAsFixed(4)}';
  }
}

/// A completed capture: the mesh (primary), the point cloud, quality, and meta.
class Scan {
  Scan({
    required this.id,
    required this.createdAt,
    required this.quality,
    required this.mesh,
    this.pointCloud,
    this.name = 'Scan',
    this.gravityAligned = false,
    this.geo,
    this.preset,
    this.planes = const [],
    this.loop,
    this.calibration,
    this.diagnosticsJson,
    this.recordingPath,
    this.processMetricsJson,
    this.primitives,
    this.pointCloudOrigin,
  });

  final String id;
  final DateTime createdAt;
  final CaptureQuality quality;

  /// The capture preset this scan was made with (Room / Object / Outdoor) —
  /// the same choice the native `start` applied. Null for scans captured
  /// before presets were recorded and for sources without a preset; old saved
  /// files derive it from the diagnostics' `settings.mode` at load time
  /// ([ScanPreset.fromDiagnostics]).
  final ScanPreset? preset;

  /// The reconstructed mesh — the primary artifact.
  MeshData mesh;

  /// The colored point cloud, kept for point-cloud export + heatmap view.
  PointCloud? pointCloud;

  String name;

  /// Whether the scan's Y axis has been aligned to gravity (from the sensor).
  bool gravityAligned;

  /// WGS84 geotag captured at scan start (opt-in). Null when geotagging is
  /// disabled or unavailable — scans work identically without it.
  ScanGeo? geo;

  /// Structural surfaces tracked by ARCore during the capture (walls, floors,
  /// ceilings, tables) — the indoor recognition layer.
  List<ScanPlaneInfo> planes;

  /// Loop-closure measurement, when the capture walked a full circuit (see
  /// [ScanLoopInfo]). Null for open scans and older saved files.
  ScanLoopInfo? loop;

  /// Provable-scale calibration from a user-measured reference, when set.
  /// Null until the user calibrates; see [ScanCalibration].
  ScanCalibration? calibration;

  /// Native pipeline diagnostics for this capture (counters, timings, voxel
  /// state) as the JSON the plugin reported at finish — or a replay report.
  /// Kept verbatim for audit; null on older/simulated scans.
  String? diagnosticsJson;

  /// Absolute path of the opt-in STR1 frame recording for this scan, when
  /// recording was enabled — the deterministic replay input.
  String? recordingPath;

  /// Dart-side processing metrics (weld/islands/decimate before→after counts),
  /// JSON-encoded for persistence. Null on unprocessed scans.
  String? processMetricsJson;

  /// Fitted vector objects (parametric planes) from the Phase-1 vectorize
  /// pass (`vectorizePlanes` flag, lib/vectorize/). Null when the flag was
  /// OFF or the scan carries no fit.
  ///
  /// Persisted ONLY in the versioned `primitives.json` sidecar beside the
  /// scan — never in scan.json — so old scans load unchanged and the file is
  /// the single source of truth for the object model (see
  /// lib/vectorize/persistence.dart). Missing/corrupt/newer sidecars load as
  /// null, never throw. The sidecar's header facts (fittedMesh, voxel size,
  /// point counts) are re-derived at save time from this scan's own state.
  List<PrimitiveObject>? primitives;

  /// Where the SAVED point cloud ([pointCloud] — `cloud.stc1` and every
  /// point-cloud export) actually comes from. Null for scans captured
  /// before this was recorded (old saved files, simulated scans before
  /// processing) — absent means "unknown", never a guess; see
  /// [PointCloudOrigin] for the values.
  PointCloudOrigin? pointCloudOrigin;
}

/// Where a scan was taken, and how its ARCore world frame sits on the Earth.
///
/// No VPS/Geospatial dependency: ARCore's world frame is gravity-aligned with
/// an arbitrary yaw, defined at session start so that `-Z` points along the
/// device's initial facing direction (projected to horizontal) and `+X` to its
/// right. [worldYawOffsetDegrees] records the bearing of ARCore `+X` measured
/// clockwise from East — derived from the compass heading at session start —
/// which is the full ARCore-world → East-North-Up yaw alignment. Combined with
/// the WGS84 position of the world origin (≈ device position at start), a scan
/// can be placed on the planet without ever touching the network.
///
/// Accuracy is reported honestly (phone GPS is ±3–5 m typically) — never
/// implied survey-grade.
class ScanGeo {
  const ScanGeo({
    required this.latitude,
    required this.longitude,
    required this.altitude,
    required this.horizontalAccuracy,
    this.verticalAccuracy,
    required this.headingDegrees,
    required this.worldYawOffsetDegrees,
    required this.capturedAt,
  });

  final double latitude;
  final double longitude;
  final double altitude;
  final double horizontalAccuracy;

  /// GPS vertical accuracy in metres, when the provider reports it.
  final double? verticalAccuracy;

  /// Device compass bearing (degrees clockwise from North) at capture start —
  /// the device's facing direction, which ARCore `-Z` is aligned to.
  final double headingDegrees;

  /// Bearing of ARCore `+X` clockwise from East: ARCore-world → ENU yaw.
  /// Derived: worldYawOffset = heading (see class doc).
  final double worldYawOffsetDegrees;

  final DateTime capturedAt;

  Map<String, dynamic> toJson() => {
        'latitude': latitude,
        'longitude': longitude,
        'altitude': altitude,
        'horizontalAccuracy': horizontalAccuracy,
        if (verticalAccuracy != null) 'verticalAccuracy': verticalAccuracy,
        'headingDegrees': headingDegrees,
        'worldYawOffsetDegrees': worldYawOffsetDegrees,
        'capturedAt': capturedAt.toIso8601String(),
      };

  /// Tolerant parse, in the style of [ScanCalibration.fromJson]: missing or
  /// null numbers read as 0, an unreadable `capturedAt` falls back to the
  /// epoch instead of throwing ([DateTime.tryParse]). Never throws on old or
  /// half-written geo fields.
  static ScanGeo fromJson(Map<String, dynamic> j) {
    final heading = (j['headingDegrees'] as num?)?.toDouble() ?? 0;
    return ScanGeo(
      latitude: (j['latitude'] as num?)?.toDouble() ?? 0,
      longitude: (j['longitude'] as num?)?.toDouble() ?? 0,
      altitude: (j['altitude'] as num?)?.toDouble() ?? 0,
      horizontalAccuracy: (j['horizontalAccuracy'] as num?)?.toDouble() ?? 0,
      verticalAccuracy: (j['verticalAccuracy'] as num?)?.toDouble(),
      headingDegrees: heading,
      worldYawOffsetDegrees:
          (j['worldYawOffsetDegrees'] as num?)?.toDouble() ?? heading,
      capturedAt: DateTime.tryParse(j['capturedAt'] as String? ?? '') ??
          DateTime.fromMillisecondsSinceEpoch(0),
    );
  }
}
