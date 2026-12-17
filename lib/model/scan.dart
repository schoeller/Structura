import 'dart:math' as math;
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
/// TSDF surface (no per-point confidence). For BOTH of those, post-capture
/// processing ([ScanProcessor.process] / the viewer's Optimize, merge,
/// straighten and undo paths) REPLACES the saved cloud with the processed
/// mesh's vertices (`cloudFromMesh`), which carry no confidence at all.
/// For [fusedVoxels] the opposite holds: the cloud IS the scan's geometry,
/// so processing keeps it untouched (the mesh is the by-product). The saved
/// cloud is therefore described by the value stored here, never by the
/// capture quality label.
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
  processedMesh,

  /// The plugin's fused voxel cloud — "points are the scan": the mean of
  /// every valid depth sample per 1 cm voxel over the whole recording
  /// (iOS), or the fused field's surface vertices with their observation
  /// counts (Android), handed over with the result-map key
  /// `pointCloudOrigin: 'fused-voxels'`. These points keep their per-point
  /// arrays (confidence, sample count, class) and are NOT replaced by the
  /// mesh's vertices anywhere in the pipeline — the mesh stays the
  /// by-product. Never written for a cloud of zero points.
  fusedVoxels;

  /// The name written to scan.json / review bundles / export headers.
  /// Kebab-case, stable across releases — a persisted value, not [name].
  String get wireName => switch (this) {
        PointCloudOrigin.lastFrameDepth => 'last-frame-depth',
        PointCloudOrigin.fusedDepth => 'fused-depth',
        PointCloudOrigin.processedMesh => 'processed-mesh',
        PointCloudOrigin.fusedVoxels => 'fused-voxels',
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
      PointCloudOrigin.fusedVoxels =>
        'fused voxel points of the whole scan ($count points), $tail',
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
///
/// Two optional per-point arrays ride alongside the classic buffers:
/// [sampleCount] (STC1 flag `0x4`) and [pointClass] (STC1 flag `0x8`, the
/// app's class vocabulary — 0 none, 2 floor, 11 road, 32 wall, 33 ceiling,
/// 34 door, 35 window, 36 unclassified plane, 37 sheet pile, 38 furniture).
/// An array is kept only when it covers EVERY point: a buffer of any other
/// length is stored as null, so consumers can index per point without a
/// length re-check. Every copy and transform helper of this class carries
/// the arrays through unchanged (a rigid motion moves points, not their
/// attributes); a copy that rebuilds the cloud from a mesh ([cloudFromMesh])
/// naturally carries none.
class PointCloud {
  PointCloud({
    required this.positions,
    Uint8List? colors,
    Float32List? confidence,
    Uint32List? sampleCount,
    Uint8List? pointClass,
  })  : colors = colors ?? Uint8List(0),
        confidence = confidence ?? Float32List(0),
        sampleCount = _exactLength32(sampleCount, positions.length ~/ 3),
        pointClass = _exactLength8(pointClass, positions.length ~/ 3);

  /// 3 floats / point (x, y, z) metres.
  final Float32List positions;

  /// 4 bytes / point (r, g, b, a) — may be empty.
  final Uint8List colors;

  /// 1 float / point in [0, 1] — sensor confidence; may be empty.
  final Float32List confidence;

  /// 1 uint32 / point — the number of raw depth samples averaged into the
  /// point (iOS) or the number of observations the fusion made of the
  /// surface there (Android); null when the cloud carries none.
  final Uint32List? sampleCount;

  /// 1 uint8 / point — the app's point-class code (see [PointCloudOrigin]
  /// and the class doc); null when the cloud carries none.
  final Uint8List? pointClass;

  /// [v] exactly when it holds one entry per point, else null — a
  /// mismatched tail is worse than no data.
  static Uint32List? _exactLength32(Uint32List? v, int count) =>
      (v != null && v.length == count) ? v : null;

  /// [v] exactly when it holds one entry per point, else null.
  static Uint8List? _exactLength8(Uint8List? v, int count) =>
      (v != null && v.length == count) ? v : null;

  int get count => positions.length ~/ 3;
  bool get isEmpty => positions.isEmpty;

  /// Whether the cloud carries a sample count for every point.
  bool get hasSampleCount => sampleCount != null;

  /// Whether the cloud carries a class for every point.
  bool get hasPointClass => pointClass != null;

  /// A copy of this cloud, every array carried over verbatim. Pass a
  /// replacement buffer only when it matches the new [positions]; buffers
  /// of a foreign length are dropped ([_exactLength32]/[_exactLength8]).
  PointCloud copyWith({
    Float32List? positions,
    Uint8List? colors,
    Float32List? confidence,
    Uint32List? sampleCount,
    Uint8List? pointClass,
  }) =>
      PointCloud(
        positions: positions ?? this.positions,
        colors: colors ?? this.colors,
        confidence: confidence ?? this.confidence,
        sampleCount: sampleCount ?? this.sampleCount,
        pointClass: pointClass ?? this.pointClass,
      );

  /// A rigid transform of every point through [t] (rotation + translation,
  /// the same [Matrix4] applied to the mesh's vertices). The per-point
  /// arrays — colours, confidence, sample count, class — are carried
  /// UNCHANGED: a rigid motion moves points, not their attributes.
  PointCloud transformedBy(Matrix4 t) {
    final out = Float32List(positions.length);
    final v = Vector3.zero();
    for (var i = 0; i < count; i++) {
      v
        ..x = positions[i * 3]
        ..y = positions[i * 3 + 1]
        ..z = positions[i * 3 + 2];
      t.transform3(v);
      out[i * 3] = v.x;
      out[i * 3 + 1] = v.y;
      out[i * 3 + 2] = v.z;
    }
    return copyWith(positions: out);
  }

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

/// Role of a user-measured span in the accuracy check (review plan I03): a
/// CONTROL span takes part in the scale fit, a CHECK span is withheld from
/// the fit and only tests it — the honest way to state a scan's scale
/// accuracy against independent tape measurements. Absent roles in old or
/// half-written JSON read as control (all spans usable, nothing withheld).
enum SpanRole {
  control,
  check;

  /// The name written to scan.json / review bundles (stable, lowercase).
  String get wireName => name;

  /// Tolerant parse of a persisted [wireName]: null/unknown → null, so the
  /// caller can default to control. Never throws.
  static SpanRole? tryFromName(String? name) {
    for (final v in SpanRole.values) {
      if (v.name == name) return v;
    }
    return null;
  }
}

/// One user-measured span: its true (tape) length, the length the scan
/// measured for the same two points, and the span's role in the accuracy
/// check. A measurement record only — recording a span never changes the
/// geometry; the separate scale CALIBRATION ([ScanCalibration]) remains the
/// one action that rescales the scan.
class MeasuredSpan {
  const MeasuredSpan({
    required this.tapeMeters,
    required this.scanMeters,
    this.role = SpanRole.control,
    required this.createdAt,
    this.label,
  });

  factory MeasuredSpan.fromJson(Map<String, dynamic> j) => MeasuredSpan(
        tapeMeters: (j['tapeMeters'] as num?)?.toDouble() ?? 0,
        scanMeters: (j['scanMeters'] as num?)?.toDouble() ?? 0,
        role: SpanRole.tryFromName(j['role'] as String?) ?? SpanRole.control,
        createdAt: DateTime.tryParse(j['createdAt'] as String? ?? '') ??
            DateTime.fromMillisecondsSinceEpoch(0),
        label: j['label'] as String?,
      );

  /// The true length the user measured with a tape (metres) — the
  /// independent reference, NOT derived from the scan.
  final double tapeMeters;

  /// What the scan measured between the same two points (metres).
  final double scanMeters;

  /// Control (fits the scale) or check (withheld, tests the fit).
  final SpanRole role;
  final DateTime createdAt;

  /// Optional user label ("door leaf", "kitchen wall"), for the report.
  final String? label;

  Map<String, dynamic> toJson() => {
        'tapeMeters': tapeMeters,
        'scanMeters': scanMeters,
        'role': role.wireName,
        'createdAt': createdAt.toIso8601String(),
        if (label != null) 'label': label,
      };
}

/// One withheld (check) span's outcome under the scale fit: what the fitted
/// scale predicts the scan would measure, the signed difference
/// (tape − fitted scan — positive when the scan under-measures) and the
/// difference relative to the tape length in percent.
class SpanCheck {
  const SpanCheck({
    required this.span,
    required this.expectedMeters,
    required this.differenceMeters,
    required this.relativePercent,
  });

  final MeasuredSpan span;
  final double expectedMeters;
  final double differenceMeters;
  final double relativePercent;
}

/// The scale fit behind the accuracy check (review plan I03): the CONTROL
/// spans fit one scale factor (least squares through the origin — true =
/// factor × scan), and every withheld CHECK span is then compared against
/// that fit. Pure arithmetic over the recorded [MeasuredSpan]s; it never
/// touches geometry.
class ScaleFit {
  factory ScaleFit.fromSpans(List<MeasuredSpan> spans) {
    final control = spans
        .where((s) => s.role == SpanRole.control && s.scanMeters > 0)
        .toList();
    var num = 0.0, den = 0.0;
    for (final s in control) {
      num += s.tapeMeters * s.scanMeters;
      den += s.scanMeters * s.scanMeters;
    }
    // No usable control spans → identity fit (the scan's own scale).
    final factor = den > 0 ? num / den : 1.0;
    SpanCheck outcome(MeasuredSpan s) {
      final expected = factor * s.scanMeters;
      final diff = s.tapeMeters - expected;
      return SpanCheck(
        span: s,
        expectedMeters: expected,
        differenceMeters: diff,
        relativePercent: s.tapeMeters > 0 ? diff / s.tapeMeters * 100 : 0,
      );
    }

    // Every span gets an outcome row (a control span's difference is the
    // fit's own residual); the CHECK subset is what the verdict is built
    // from.
    final all = [for (final s in spans) outcome(s)];
    final checks = [
      for (final c in all)
        if (c.span.role == SpanRole.check) c,
    ];
    var sumSq = 0.0;
    for (final c in checks) {
      sumSq += c.differenceMeters * c.differenceMeters;
    }
    return ScaleFit._(
      factor: factor,
      controlCount: control.length,
      all: all,
      checks: checks,
      rmsMeters: checks.isEmpty ? null : math.sqrt(sumSq / checks.length),
    );
  }

  const ScaleFit._({
    required this.factor,
    required this.controlCount,
    required this.all,
    required this.checks,
    required this.rmsMeters,
  });

  /// The fitted scale: multiply a scan length by this to predict the true
  /// length (identity 1.0 when no control span was recorded).
  final double factor;

  /// How many control spans the fit used.
  final int controlCount;

  /// An outcome for EVERY recorded span, in recorded order (control spans'
  /// differences are the fit's own residuals).
  final List<SpanCheck> all;

  /// The withheld spans' outcomes, in recorded order — the verdict's source.
  final List<SpanCheck> checks;

  /// Root mean square of the check differences (metres); null when no check
  /// span exists.
  final double? rmsMeters;

  /// The plan's bar for stating a number: at least two spans WITHHELD from
  /// the fit. Below that the report says the accuracy is not checked.
  bool get checked => checks.length >= 2;
}

/// One stored camera pose for the loop-seam measurement (review plan I03):
/// a position in the scan's world frame. The iPhone side does NOT write
/// these today (see [LoopSeamMeasurement.methodName] and the field doc on
/// [Scan.loopPoses]) — the class exists so the Dart measurement and its
/// report line are built and tested up to that data seam.
class LoopSeamPose {
  const LoopSeamPose({
    required this.x,
    required this.y,
    required this.z,
    this.trackingNormal = true,
    this.tSeconds,
  });

  factory LoopSeamPose.fromJson(Map<String, dynamic> j) => LoopSeamPose(
        x: (j['x'] as num?)?.toDouble() ?? 0,
        y: (j['y'] as num?)?.toDouble() ?? 0,
        z: (j['z'] as num?)?.toDouble() ?? 0,
        trackingNormal: j['normal'] as bool? ?? true,
        tSeconds: (j['t'] as num?)?.toDouble(),
      );

  final double x, y, z;

  /// False for poses taken while tracking was NOT normal (e.g. limited) —
  /// those are excluded from the measurement, exactly like the Android
  /// tracker only measures during normal tracking.
  final bool trackingNormal;

  /// Pose timestamp in seconds since scan start, when known (ordering aid
  /// only; the measurement uses list order).
  final double? tSeconds;

  Map<String, dynamic> toJson() => {
        'x': x,
        'y': y,
        'z': z,
        'normal': trackingNormal,
        if (tSeconds != null) 't': tSeconds,
      };
}

/// The loop-seam measurement FROM STORED POSES (review plan I03): the gap
/// between the walk's last stored position and the loop's first stored pose
/// — the first pose predicts where closure should land — plus the walked
/// path over the stored poses, in the style of Android's native
/// `LoopClosureTracker` but computed AFTER the fact from data on disk.
/// A measurement only: nothing merges the loop or corrects geometry.
class LoopSeamMeasurement {
  const LoopSeamMeasurement._({
    required this.gapMeters,
    required this.pathMeters,
    required this.poseCount,
  });

  /// The method name the report must state with the number.
  static const String methodName =
      'first vs last stored camera pose (iPhone poses)';

  /// Build from stored poses, or null when fewer than two normal-tracking
  /// poses are stored (a seam cannot be measured from less). Non-normal
  /// poses are skipped.
  static LoopSeamMeasurement? fromPoses(List<LoopSeamPose> poses) {
    final normal = poses.where((p) => p.trackingNormal).toList();
    if (normal.length < 2) return null;
    final first = normal.first, last = normal.last;
    final dx = last.x - first.x, dy = last.y - first.y, dz = last.z - first.z;
    var path = 0.0;
    for (var i = 1; i < normal.length; i++) {
      final a = normal[i - 1], b = normal[i];
      final ex = b.x - a.x, ey = b.y - a.y, ez = b.z - a.z;
      path += math.sqrt(ex * ex + ey * ey + ez * ez);
    }
    return LoopSeamMeasurement._(
      gapMeters: math.sqrt(dx * dx + dy * dy + dz * dz),
      pathMeters: path,
      poseCount: normal.length,
    );
  }

  /// Distance between the position at closure and the loop's first pose.
  final double gapMeters;

  /// Walking distance accumulated over the stored poses (context, like
  /// Android's pathMeters — the gap grows with it).
  final double pathMeters;

  /// How many normal-tracking poses the measurement used.
  final int poseCount;

  /// One-line honest summary for the report (method included).
  String get summary =>
      'Ends were ${(gapMeters * 100).toStringAsFixed(0)} cm apart after '
      '${pathMeters.toStringAsFixed(1)} m — method: $methodName '
      '($poseCount poses).';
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
    this.spans = const [],
    this.loopPoses,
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

  /// User-measured spans with a role in the accuracy check (see
  /// [MeasuredSpan]): control spans fit the scan's scale, check spans are
  /// withheld and only test the fit ([ScaleFit]). Empty for scans captured
  /// before the feature and when nothing was measured — the report then
  /// states the accuracy is not checked. Recording a span never changes
  /// geometry.
  List<MeasuredSpan> spans;

  /// A copy of this scan with every position scaled by [factor] about the
  /// world origin — the reference-distance scale calibration the viewer's
  /// `_calibrateScale` applies. The mesh's vertices are scaled into a new
  /// buffer; the point cloud is scaled ONCE: when the cloud shares the
  /// mesh's positions buffer (today's mesh-derived clouds do —
  /// `cloudFromMesh` passes the mesh's own `Float32List` through), the
  /// already-scaled mesh buffer is reused for the cloud too, so a calibrated
  /// scan's geometry is `factor ×` the original, never `factor² ×`. A cloud
  /// with its own buffer (a `fused-voxels` scan) is scaled separately. The
  /// per-point arrays — colours, confidence, sample count, class — the
  /// origin, the calibration, spans and every other field ride through
  /// unchanged (a uniform scale moves positions, not attributes; normals are
  /// directions and stay). The structural planes are scaled via
  /// [ScanPlaneInfo.scaledBy] so centres, extents and outlines move with the
  /// geometry, and the fitted vector objects ([primitives]) via
  /// [PrimitiveObject.scaledBy] with the same factor — every value in
  /// metres of the fit (offset, frame, outline, bbox extent, ripple,
  /// thickness) scales about the origin, so claims and exports tested
  /// against the scaled cloud keep holding away from the origin too.
  ///
  /// Pure: reads `this`, returns a new [Scan]; nothing shared with the
  /// receiver is mutated.
  Scan scaledBy(double factor) {
    final oldMesh = mesh;
    final meshPositions = Float32List(oldMesh.positions.length);
    for (var i = 0; i < meshPositions.length; i++) {
      meshPositions[i] = oldMesh.positions[i] * factor;
    }
    final newMesh = MeshData(
      positions: meshPositions,
      indices: oldMesh.indices,
      normals: oldMesh.normals,
      colors: oldMesh.colors,
    );
    final oldCloud = pointCloud;
    final PointCloud? newCloud;
    if (oldCloud == null) {
      newCloud = null;
    } else {
      // The cloud's positions ARE the mesh's buffer on today's mesh-derived
      // clouds (`cloudFromMesh`): reuse the scaled buffer — scaling the cloud
      // separately would scale the SAME floats a second time (×factor²).
      final cloudPositions =
          identical(oldCloud.positions, oldMesh.positions)
              ? meshPositions
              : _scaleF32(oldCloud.positions, factor);
      newCloud = oldCloud.copyWith(positions: cloudPositions);
    }
    return Scan(
      id: id,
      createdAt: createdAt,
      quality: quality,
      mesh: newMesh,
      pointCloud: newCloud,
      name: name,
      gravityAligned: gravityAligned,
      geo: geo,
      preset: preset,
      planes: [for (final plane in planes) plane.scaledBy(factor)],
      loop: loop,
      calibration: calibration,
      diagnosticsJson: diagnosticsJson,
      recordingPath: recordingPath,
      processMetricsJson: processMetricsJson,
      primitives: primitives == null
          ? null
          : [for (final o in primitives!) o.scaledBy(factor)],
      pointCloudOrigin: pointCloudOrigin,
      spans: List.of(spans),
      loopPoses: loopPoses,
    );
  }

  /// Stored camera poses for the loop-seam measurement
  /// ([LoopSeamMeasurement.fromPoses]). DATA SEAM, not built end-to-end:
  /// NO build writes this today. The iPhone plugin keeps no pose history
  /// with the saved scan (only ≤144 in-memory colour-keyframe poses and a
  /// transient last frame; the ≤10 fps pose stream of the STR1 recording is
  /// writer-only, and no Dart/iOS STR1 reader exists). For this field to
  /// carry data, the iPhone side would have to retain the per-frame camera
  /// positions during a capture and add them — e.g. a `poses` array of
  /// `{x, y, z, normal, t}` — to the finish/checkpoint result map, which
  /// Dart would persist here like any other result key. That writer is NOT
  /// built; the field stays null and the seam is only measurable once it
  /// exists (Android keeps its own native seam measurement in [loop]).
  final List<LoopSeamPose>? loopPoses;
}

/// A new [Float32List] with every entry of [src] multiplied by [factor].
Float32List _scaleF32(Float32List src, double factor) {
  final out = Float32List(src.length);
  for (var i = 0; i < src.length; i++) {
    out[i] = src[i] * factor;
  }
  return out;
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
