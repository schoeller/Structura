import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show Size;

import 'package:flutter/foundation.dart' show debugPrint, kDebugMode;
import 'package:path/path.dart' as p;
import 'package:vector_math/vector_math_64.dart' as vm;
import 'package:path_provider/path_provider.dart';

import '../capture/capture_channel.dart';
import '../model/scan.dart';
import '../ui/mesh_view.dart' show renderScanToPng;
import '../vectorize/persistence.dart';
import '../vectorize/plane_objects.dart';

/// The pre-straightening state of a scan, archived by
/// [ScanStore.saveStraightenBackup] and restored by "Undo straighten":
/// the mesh exactly as it was before the viewer's "Straighten walls" action
/// replaced it, the planes it was measured against, the processing
/// metrics as they were — and, for a `fused-voxels` scan, the point cloud
/// exactly as it was (the straighten snaps those points, so undo must give
/// them back; every other origin re-derives its cloud from the mesh).
/// [cloud] is null for every other origin and for backups written before
/// the cloud archive existed.
class StraightenBackup {
  const StraightenBackup({
    required this.mesh,
    required this.planes,
    this.processMetricsJson,
    this.cloud,
  });

  final MeshData mesh;
  final List<ScanPlaneInfo> planes;
  final String? processMetricsJson;

  /// The pre-straightening cloud of a `fused-voxels` scan, or null. The
  /// straighten never mutates a cloud in place (it builds a copy —
  /// `copyWith` at lib/mesh/straighten.dart:122 into a fresh positions
  /// array), so holding the old instance here is exactly the old state.
  final PointCloud? cloud;
}

/// One-line summary for the home grid — no geometry parsing.
class ScanSummary {
  ScanSummary({
    required this.id,
    required this.name,
    required this.createdAt,
    required this.quality,
    required this.pointCount,
    required this.triangleCount,
    required this.thumbPath,
    required this.hasGeo,
  });

  final String id;
  final String name;
  final DateTime createdAt;
  final String quality;
  final int pointCount;
  final int triangleCount;
  final String? thumbPath; // null when the render failed at save time
  final bool hasGeo;
}

/// Local scan persistence: one directory per scan under
/// `<documents>/scans/<id>/` — `scan.json` metadata, `mesh.stm1` +
/// `cloud.stc1` (the same binary codecs the capture channel uses), a
/// `thumb.png` render, a `scan.geojson` sidecar when the scan is
/// geotagged, and a versioned `primitives.json` sidecar when the scan
/// carries fitted vector objects (vectorizePlanes ON; see
/// lib/vectorize/persistence.dart). Listing reads only the metadata, so the
/// home grid never parses geometry.
///
/// The save root is injectable (`setOverrideRoot`) so tests run without the
/// path_provider platform channel.
class ScanStore {
  ScanStore._();

  static Directory? _overrideRoot;

  /// Call in tests to point the store at a temp directory.
  static void setOverrideRoot(Directory? dir) => _overrideRoot = dir;

  static Future<Directory> root() async {
    final override = _overrideRoot;
    if (override != null) return override;
    final docs = await getApplicationDocumentsDirectory();
    return Directory(p.join(docs.path, 'scans'));
  }

  static Directory _scanDir(Directory base, String id) =>
      Directory(p.join(base.path, id));

  // ── save ─────────────────────────────────────────────────────────────────

  /// Persist [scan]. Creates the directory, writes metadata + geometry + a
  /// best-effort thumbnail + a GeoJSON sidecar when geotagged. When
  /// [rawMeshBlob]/[rawCloudBlob] are given (the exact bytes the native packers
  /// produced at finish), they are archived as `raw_mesh.stm1`/`raw_cloud.stc1`
  /// NEXT TO the processed geometry — the raw surface stays comparable even
  /// after processing. Returns the scan's directory path. Throws on I/O
  /// failure — callers decide how hard to treat that (the capture screen shows
  /// a snackbar, the viewer keeps the scan open).
  static Future<String> save(
    Scan scan, {
    Uint8List? rawMeshBlob,
    Uint8List? rawCloudBlob,
  }) async {
    final base = await root();
    await base.create(recursive: true);
    final dir = _scanDir(base, scan.id);
    await dir.create(recursive: true);

    // geometry
    await File(p.join(dir.path, 'mesh.stm1'))
        .writeAsBytes(MeshCodec.encodeMesh(scan.mesh), flush: true);
    if (scan.pointCloud != null) {
      await File(p.join(dir.path, 'cloud.stc1'))
          .writeAsBytes(MeshCodec.encodeCloud(scan.pointCloud!), flush: true);
    }
    // raw artifacts for raw-vs-processed comparison (milestone 9)
    if (rawMeshBlob != null) {
      await File(p.join(dir.path, 'raw_mesh.stm1'))
          .writeAsBytes(rawMeshBlob, flush: true);
    }
    if (rawCloudBlob != null) {
      await File(p.join(dir.path, 'raw_cloud.stc1'))
          .writeAsBytes(rawCloudBlob, flush: true);
    }
    if (scan.recordingPath != null) {
      // The STR1 recording stays where the capture session wrote it; note the
      // absolute path so a replay can find it later.
      final note = {'recordingPath': scan.recordingPath};
      await File(p.join(dir.path, 'recording.json'))
          .writeAsString(json.encode(note), flush: true);
    }

    // thumbnail — best effort; a failed render must never lose a scan
    try {
      final png = await renderScanToPng(scan, size: const Size(480, 360));
      await File(p.join(dir.path, 'thumb.png')).writeAsBytes(png, flush: true);
    } catch (_) {
      // no thumbnail this time; the list shows a placeholder
    }

    // GeoJSON sidecar for geotagged scans (lon, lat, alt — RFC 7946 order)
    if (scan.geo != null) {
      final g = scan.geo!;
      final geojson = {
        'type': 'Feature',
        'geometry': {
          'type': 'Point',
          'coordinates': [g.longitude, g.latitude, g.altitude],
        },
        'properties': {
          'name': scan.name,
          'capturedAt': g.capturedAt.toIso8601String(),
          'horizontalAccuracyMeters': g.horizontalAccuracy,
          'headingDegrees': g.headingDegrees,
        },
      };
      await File(p.join(dir.path, 'scan.geojson'))
          .writeAsString(json.encode(geojson), flush: true);
    }

    // Vectorize sidecar: the fitted plane objects (flag ON only — a scan
    // without fit objects never writes the file, so old scans stay
    // byte-identical on disk). The header facts are derived from the scan's
    // own state (see persistence.dart): fittedMesh follows the straighten
    // record, the voxel size the diagnostics' capture setting, and the
    // point counts the mesh itself — re-saves after straightening / road
    // tagging therefore update the envelope while keeping the objects.
    // Written ATOMICALLY and BEFORE scan.json (the completeness marker —
    // its presence must mean every other file of this save is in place):
    // a load running DURING this save then sees either the previous
    // sidecar or the new one, never a truncated file (which would decode
    // as "no objects") and never a present scan.json with the sidecar
    // still missing — the CI flake at test/vectorize_phase1_test.dart:832
    // was exactly that torn read of a save in flight.
    final primitives = scan.primitives;
    if (primitives != null && primitives.isNotEmpty) {
      final vertexCount = scan.mesh.vertexCount;
      await writeAtomically(
        File(p.join(dir.path, primitivesFileName)),
        encodePrimitivesJson(
          objects: primitives,
          fittedMesh: fittedMeshForScan(scan),
          voxelSizeMeters: voxelSizeFromDiagnosticsJson(scan.diagnosticsJson),
          pointCount: vertexCount,
          unclaimedPointCount: unclaimedPointCountFor(primitives, vertexCount),
        ),
      );
    } else {
      // No objects this save → no sidecar may survive either: a stale
      // primitives.json from an earlier save would resurrect deleted
      // objects on the next load (the sidecar is the object model's single
      // source of truth). Best-effort delete, like every other cleanup —
      // and still before scan.json, so a torn read of this save cannot
      // pair new metadata with a resurrected stale sidecar either.
      final stale = File(p.join(dir.path, primitivesFileName));
      if (await stale.exists()) {
        try {
          await stale.delete();
        } catch (e) {
          if (kDebugMode) {
            debugPrint('StructuraStore: stale sidecar delete failed: $e');
          }
        }
      }
    }

    // metadata (last, so its presence means the scan is complete — every
    // geometry, thumbnail and sidecar file above is already in place)
    final m = scan.mesh;
    final bbox = m.isEmpty
        ? (scan.pointCloud == null || scan.pointCloud!.isEmpty
            ? null
            : _extents(scan.pointCloud!.dimensions()))
        : _extents(m.dimensions());
    final meta = {
      'version': 1,
      'id': scan.id,
      'name': scan.name,
      'createdAt': scan.createdAt.toIso8601String(),
      'quality': scan.quality.name,
      'gravityAligned': scan.gravityAligned,
      'triangleCount': m.indices.length ~/ 3,
      'pointCount': scan.pointCloud?.count ?? 0,
      if (bbox != null)
        'bboxMeters': {
          'x': bbox[0],
          'y': bbox[1],
          'z': bbox[2],
        },
      if (scan.geo != null) 'geo': scan.geo!.toJson(),
      if (scan.preset != null) 'preset': scan.preset!.name,
      'planes': scan.planes.map((p) => p.toJson()).toList(),
      if (scan.loop != null) 'loop': scan.loop!.toJson(),
      if (scan.calibration != null) 'calibration': scan.calibration!.toJson(),
      // The saved cloud's origin (see PointCloudOrigin) — written only when
      // known, so old scans' scan.json stays byte-identical on re-save.
      if (scan.pointCloudOrigin != null)
        'pointCloudOrigin': scan.pointCloudOrigin!.wireName,
      // Accuracy-check spans (control/check) and stored loop poses —
      // written only when present, so old scans stay byte-identical.
      if (scan.spans.isNotEmpty)
        'spans': [for (final s in scan.spans) s.toJson()],
      if (scan.loopPoses != null && scan.loopPoses!.isNotEmpty)
        'poses': [for (final p in scan.loopPoses!) p.toJson()],
      ..._parsedJsonField('diagnostics', scan.diagnosticsJson),
      if (scan.recordingPath != null) 'recordingPath': scan.recordingPath,
      ..._parsedJsonField('processMetrics', scan.processMetricsJson),
    };
    await writeAtomically(
      File(p.join(dir.path, 'scan.json')),
      json.encode(meta),
    );

    // GeoJSON sidecar for geotagged scans (lon, lat, alt — RFC 7946 order)
    if (scan.geo != null) {
      final g = scan.geo!;
      final geojson = {
        'type': 'Feature',
        'geometry': {
          'type': 'Point',
          'coordinates': [g.longitude, g.latitude, g.altitude],
        },
        'properties': {
          'name': scan.name,
          'capturedAt': g.capturedAt.toIso8601String(),
          'horizontalAccuracyMeters': g.horizontalAccuracy,
          'headingDegrees': g.headingDegrees,
        },
      };
      await File(p.join(dir.path, 'scan.geojson'))
          .writeAsString(json.encode(geojson), flush: true);
    }

    return dir.path;
  }

  /// A scan's JSON *texts* (diagnostics, process metrics) go into `scan.json`
  /// as parsed values. A text that cannot be parsed is left out, with a note
  /// in debug builds: a finished scan must never fail to save because a
  /// platform wrote malformed diagnostics. The report, the plane sidecar and
  /// the loader already degrade the same way on unreadable diagnostics.
  static Map<String, Object?> _parsedJsonField(String key, String? raw) {
    if (raw == null) return const {};
    try {
      return {key: json.decode(raw)};
    } on FormatException catch (e) {
      if (kDebugMode) {
        debugPrint(
          'StructuraStore: $key is not valid JSON; it is not saved: $e',
        );
      }
      return const {};
    }
  }

  // ── straighten backup (reversibility for "Straighten walls") ─────────────

  /// The pre-straightening mesh, archived in the scan directory. Deliberately
  /// named apart from `raw_mesh.stm1` (the native capture archive written at
  /// finish): this is the mesh the user was LOOKING at just before the
  /// viewer's "Straighten walls" replaced it, so the action stays reversible
  /// even after the app restarts. Unsaved (simulated) scans have no directory
  /// to back up into — the caller keeps an in-memory backup instead.
  static const String _straightenMeshFile = 'mesh.raw.stm1';
  static const String _straightenMetaFile = 'straighten.json';

  /// The archived pre-straightening cloud of a `fused-voxels` scan — the
  /// same STC1 codec the scan's own `cloud.stc1` uses, written only for
  /// that origin (every other scan re-derives its cloud from the restored
  /// mesh, so there is nothing to archive). Absent in backups written
  /// before this field existed; such a backup loads exactly as before.
  static const String _straightenCloudFile = 'cloud.raw.stc1';

  /// Archive [scan]'s CURRENT mesh / planes / processing metrics — and,
  /// for a `fused-voxels` scan with a non-empty cloud, the cloud — as the
  /// state to restore on "Undo straighten". Must be called BEFORE the
  /// straightened scan replaces the saved one. Best effort for unsaved
  /// scans: without a scan directory this is a no-op (the in-memory backup
  /// covers the same session).
  static Future<void> saveStraightenBackup(
    Scan scan, {
    required List<ScanPlaneInfo> planes,
    String? processMetricsJson,
  }) async {
    final base = await root();
    final dir = _scanDir(base, scan.id);
    if (!await dir.exists()) return;
    await File(p.join(dir.path, _straightenMeshFile))
        .writeAsBytes(MeshCodec.encodeMesh(scan.mesh), flush: true);
    // A fused-voxels scan's points ARE the scan, and the straighten snaps
    // them — archive the cloud exactly as it was, beside the mesh. Written
    // BEFORE the meta file so a present meta always implies a complete
    // backup (the same completeness order the save uses for scan.json).
    final cloud = scan.pointCloud;
    if (scan.pointCloudOrigin == PointCloudOrigin.fusedVoxels &&
        cloud != null &&
        !cloud.isEmpty) {
      await File(p.join(dir.path, _straightenCloudFile))
          .writeAsBytes(MeshCodec.encodeCloud(cloud), flush: true);
    }
    await File(p.join(dir.path, _straightenMetaFile)).writeAsString(
      json.encode({
        'planes': [for (final pl in planes) pl.toJson()],
        if (processMetricsJson != null)
          'processMetrics': json.decode(processMetricsJson),
      }),
      flush: true,
    );
  }

  /// The archived pre-straightening state for scan [id], or null when there
  /// is none (never straightened, already undone, or a corrupt backup —
  /// which is skipped rather than restored half-way).
  static Future<StraightenBackup?> loadStraightenBackup(String id) async {
    final base = await root();
    final meshFile = File(p.join(_scanDir(base, id).path, _straightenMeshFile));
    if (!await meshFile.exists()) return null;
    try {
      final mesh = MeshCodec.decodeMesh(await meshFile.readAsBytes());
      var planes = const <ScanPlaneInfo>[];
      String? processMetricsJson;
      final metaFile =
          File(p.join(_scanDir(base, id).path, _straightenMetaFile));
      if (await metaFile.exists()) {
        final j =
            json.decode(await metaFile.readAsString()) as Map<String, dynamic>;
        planes = [
          for (final e in (j['planes'] as List? ?? const []))
            ScanPlaneInfo.fromJson((e as Map).cast<String, dynamic>()),
        ];
        final pm = j['processMetrics'];
        if (pm != null) processMetricsJson = json.encode(pm);
      }
      // The archived cloud of a fused-voxels scan, when this backup holds
      // one. Its own guard: a corrupt cloud file degrades to NO cloud (the
      // undo then leaves the scan's current points untouched — the
      // pre-change behaviour) rather than losing the whole backup, like
      // every other corrupt-field load path.
      PointCloud? cloud;
      final cloudFile =
          File(p.join(_scanDir(base, id).path, _straightenCloudFile));
      if (await cloudFile.exists()) {
        try {
          cloud = MeshCodec.decodeCloud(await cloudFile.readAsBytes());
        } catch (_) {
          cloud = null;
        }
      }
      return StraightenBackup(
        mesh: mesh,
        planes: planes,
        processMetricsJson: processMetricsJson,
        cloud: cloud,
      );
    } catch (_) {
      return null;
    }
  }

  /// Whether a straighten backup exists for scan [id] (the Undo affordance
  /// is only offered when it does, or when the session holds one in memory).
  static Future<bool> hasStraightenBackup(String id) async {
    final base = await root();
    return File(p.join(_scanDir(base, id).path, _straightenMeshFile)).exists();
  }

  /// Remove the straighten backup after a successful undo (or when it is
  /// superseded) — a missing backup is fine.
  static Future<void> deleteStraightenBackup(String id) async {
    final base = await root();
    final dir = _scanDir(base, id);
    for (final name in [
      _straightenMeshFile,
      _straightenMetaFile,
      _straightenCloudFile,
    ]) {
      final f = File(p.join(dir.path, name));
      if (await f.exists()) {
        try {
          await f.delete();
        } catch (_) {
          // Best-effort cleanup; a stale backup is harmless.
        }
      }
    }
  }

  // ── list / load / delete / rename ────────────────────────────────────────

  static Future<List<ScanSummary>> list() async {
    final base = await root();
    if (!await base.exists()) return [];
    final summaries = <ScanSummary>[];
    await for (final dir in base.list()) {
      if (dir is! Directory) continue;
      final metaFile = File(p.join(dir.path, 'scan.json'));
      if (!await metaFile.exists()) continue;
      try {
        final j =
            json.decode(await metaFile.readAsString()) as Map<String, dynamic>;
        final thumb = File(p.join(dir.path, 'thumb.png'));
        summaries.add(
          ScanSummary(
            id: j['id'] as String,
            name: j['name'] as String,
            createdAt: DateTime.parse(j['createdAt'] as String),
            quality: j['quality'] as String,
            pointCount: (j['pointCount'] as num?)?.toInt() ?? 0,
            triangleCount: (j['triangleCount'] as num?)?.toInt() ?? 0,
            thumbPath: await thumb.exists() ? thumb.path : null,
            hasGeo: j['geo'] != null,
          ),
        );
      } catch (_) {
        // Corrupt metadata: skip rather than break the whole grid.
      }
    }
    summaries.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return summaries;
  }

  /// Load a saved scan by id. A scan that is LISTED must always OPEN, so
  /// [load] honours a never-throw contract: every field decodes behind its
  /// own guard ([_field]/[_loadMesh]/[_loadCloud]/[_loadPlanes]) and a corrupt
  /// field degrades to null/empty with a debug-mode log instead of crashing
  /// the open —
  ///   • unreadable or non-object `scan.json` → an identity stub (id from the
  ///     directory name, epoch timestamp, empty geometry). Such a scan is
  ///     never listed anyway ([list] skips corrupt metadata), so this only
  ///     covers files half-written by a crash;
  ///   • truncated / wrong-magic `mesh.stm1` → empty mesh; `cloud.stc1` →
  ///     null — the scan still opens with whatever geometry is intact;
  ///   • corrupt geo / loop / calibration → dropped (null);
  ///   • corrupt plane entries → dropped one-by-one, good entries kept.
  /// Deliberately NOT nullable: callers (home grid, viewer) and existing
  /// tests treat [load] as total — degradation, not a null/error path, is
  /// the contract.
  static Future<Scan> load(String id) async {
    final base = await root();
    final dir = _scanDir(base, id);
    Map<String, dynamic> j;
    try {
      final raw = await File(p.join(dir.path, 'scan.json')).readAsString();
      final decoded = json.decode(raw);
      if (decoded is! Map) {
        throw const FormatException('scan.json is not a JSON object');
      }
      j = Map<String, dynamic>.from(decoded);
    } catch (e) {
      if (kDebugMode) {
        debugPrint('StructuraStore: unreadable scan.json for $id: $e');
      }
      j = const {};
    }
    final scanId = j['id'] is String ? j['id'] as String : id;

    final mesh = await _loadMesh(dir, scanId);
    final cloud = await _loadCloud(dir, scanId);

    // Vectorize sidecar: null when absent/corrupt/newer — old scans and
    // unknown schema versions load as "no objects", never throw.
    List<PrimitiveObject>? primitives;
    final primitivesFile = File(p.join(dir.path, primitivesFileName));
    if (await primitivesFile.exists()) {
      try {
        primitives =
            decodePrimitivesJson(await primitivesFile.readAsString())?.objects;
      } catch (e) {
        if (kDebugMode) {
          debugPrint('StructuraStore: corrupt $primitivesFileName for '
              '$scanId dropped: $e');
        }
        primitives = null;
      }
    }

    return Scan(
      id: scanId,
      name: _field('name', scanId, () => j['name'] as String, scanId),
      createdAt: _field(
        'createdAt',
        scanId,
        () => DateTime.tryParse(j['createdAt'] as String? ?? '') ??
            DateTime.fromMillisecondsSinceEpoch(0),
        DateTime.fromMillisecondsSinceEpoch(0),
      ),
      quality: _field(
        'quality',
        scanId,
        () => CaptureQuality.values.firstWhere(
          (q) => q.name == j['quality'],
          orElse: () => CaptureQuality.unknown,
        ),
        CaptureQuality.unknown,
      ),
      gravityAligned: _field(
        'gravityAligned',
        scanId,
        () => j['gravityAligned'] as bool? ?? false,
        false,
      ),
      preset: _field('preset', scanId, () => _presetFromMeta(j), null),
      geo: j['geo'] == null
          ? null
          : _field(
              'geo',
              scanId,
              () => ScanGeo.fromJson(Map<String, dynamic>.from(j['geo'] as Map)),
              null,
            ),
      loop: j['loop'] == null
          ? null
          : _field(
              'loop',
              scanId,
              () =>
                  ScanLoopInfo.fromJson(Map<String, dynamic>.from(j['loop'] as Map)),
              null,
            ),
      calibration: j['calibration'] == null
          ? null
          : _field(
              'calibration',
              scanId,
              () => ScanCalibration.fromJson(
                Map<String, dynamic>.from(j['calibration'] as Map),
              ),
              null,
            ),
      planes:
          _field('planes', scanId, () => _loadPlanes(j, scanId), const []),
      // Origin of the saved cloud — absent (null) on scans saved before the
      // field existed; an unknown future value degrades to null, never throws.
      pointCloudOrigin: _field(
        'pointCloudOrigin',
        scanId,
        () => PointCloudOrigin.tryFromName(j['pointCloudOrigin'] as String?),
        null,
      ),
      // Accuracy-check spans (control/check) — absent on scans saved before
      // the field existed; a missing/unknown role reads as control.
      spans: _field(
        'spans',
        scanId,
        () => [
          for (final e in (j['spans'] as List? ?? const []))
            if (e is Map)
              MeasuredSpan.fromJson(Map<String, dynamic>.from(e)),
        ],
        const <MeasuredSpan>[],
      ),
      // Stored loop poses (iPhone data seam — nothing writes these yet);
      // absent → null, corrupt → null, never throws.
      loopPoses: j['poses'] == null
          ? null
          : _field(
              'poses',
              scanId,
              () => [
                for (final e in (j['poses'] as List))
                  if (e is Map)
                    LoopSeamPose.fromJson(Map<String, dynamic>.from(e)),
              ],
              null,
            ),
      // diagnostics evidence survives the round-trip
      diagnosticsJson: j['diagnostics'] == null
          ? null
          : _field(
              'diagnostics',
              scanId,
              () => json.encode(j['diagnostics']),
              null,
            ),
      recordingPath: _field(
        'recordingPath',
        scanId,
        () => j['recordingPath'] as String?,
        null,
      ),
      processMetricsJson: j['processMetrics'] == null
          ? null
          : _field(
              'processMetrics',
              scanId,
              () => json.encode(j['processMetrics']),
              null,
            ),
      mesh: mesh,
      pointCloud: cloud,
      primitives: primitives,
    );
  }

  /// Decodes one scan.json field, degrading a corrupt value to [fallback]: a
  /// single bad field must never block opening the scan. Logged in debug
  /// builds so corruption stays visible during development.
  static T _field<T>(
    String name,
    String scanId,
    T Function() decode,
    T fallback,
  ) {
    try {
      return decode();
    } catch (e) {
      if (kDebugMode) {
        debugPrint('StructuraStore: corrupt $name in scan $scanId dropped: $e');
      }
      return fallback;
    }
  }

  /// `mesh.stm1` decoded — or an empty mesh when the blob is missing,
  /// truncated or not an STM1 stream at all.
  static Future<MeshData> _loadMesh(Directory dir, String scanId) async {
    try {
      return MeshCodec.decodeMesh(
        await File(p.join(dir.path, 'mesh.stm1')).readAsBytes(),
      );
    } catch (e) {
      if (kDebugMode) {
        debugPrint('StructuraStore: unreadable mesh.stm1 for $scanId: $e');
      }
      return MeshData(positions: Float32List(0), indices: Uint32List(0));
    }
  }

  /// `cloud.stc1` decoded — or null when the blob is missing, truncated or
  /// not an STC1 stream at all.
  static Future<PointCloud?> _loadCloud(Directory dir, String scanId) async {
    final f = File(p.join(dir.path, 'cloud.stc1'));
    if (!await f.exists()) return null;
    try {
      return MeshCodec.decodeCloud(await f.readAsBytes());
    } catch (e) {
      if (kDebugMode) {
        debugPrint('StructuraStore: unreadable cloud.stc1 for $scanId: $e');
      }
      return null;
    }
  }

  /// The saved structural planes, corrupt entries dropped one-by-one so a
  /// single malformed record cannot take the (intact) siblings down.
  static List<ScanPlaneInfo> _loadPlanes(Map<String, dynamic> j, String scanId) {
    final raw = j['planes'];
    if (raw is! List) return const <ScanPlaneInfo>[];
    final out = <ScanPlaneInfo>[];
    for (var i = 0; i < raw.length; i++) {
      final entry = raw[i];
      if (entry is! Map) {
        if (kDebugMode) {
          debugPrint('StructuraStore: plane $i in scan $scanId is not an '
              'object — dropped');
        }
        continue;
      }
      try {
        out.add(ScanPlaneInfo.fromJson(Map<String, dynamic>.from(entry)));
      } catch (e) {
        if (kDebugMode) {
          debugPrint('StructuraStore: plane $i in scan $scanId dropped: $e');
        }
      }
    }
    return out;
  }

  /// Delete a scan AND, per the visible retention policy, its linked STR1
  /// recording: a recording stores full-colour camera frames, depth and poses
  /// — silently orphaning it when the scan goes away is neither private nor
  /// manageable. The recording directory (the parent of the recorded
  /// `frames.str1`) is removed; a missing recording is fine.
  static Future<void> delete(String id) async {
    final base = await root();
    final dir = _scanDir(base, id);
    if (await dir.exists()) {
      // Read the linkage BEFORE the scan directory is gone.
      final recordingPath = await linkedRecordingPath(dir);
      if (await dir.exists()) await dir.delete(recursive: true);
      // Same guarded cleanup a discarded session's recording gets: the
      // recording goes only because the scan that linked it just went too.
      await deleteOrphanRecording(recordingPath);
    }
  }

  /// Whether a scan with [id] exists on disk (its directory holds a
  /// `scan.json`). Used to tell "nothing to delete" (an unsaved / simulated
  /// scan) apart from a real delete failure. A broken store root reads as
  /// `false` — same tolerance as [delete] for a missing directory.
  static Future<bool> scanExists(String id) async {
    final base = await root();
    if (!await base.exists()) return false;
    final metaFile = File(p.join(_scanDir(base, id).path, 'scan.json'));
    return metaFile.exists();
  }

  /// The linked recording path recorded in a scan directory's `recording.json`
  /// (written at save time), or null.
  static Future<String?> linkedRecordingPath(Directory scanDir) async {
    final note = File(p.join(scanDir.path, 'recording.json'));
    if (!await note.exists()) return null;
    try {
      final j = json.decode(await note.readAsString()) as Map<String, dynamic>;
      return j['recordingPath'] as String?;
    } catch (_) {
      return null;
    }
  }

  /// Link an ALREADY saved scan to a capture session's STR1 recording after
  /// the fact: writes the same `recording.json` note [save] writes and puts
  /// `recordingPath` into the scan's `scan.json` exactly the same way, so
  /// [load], [list] and [delete] treat the scan as if it had been saved with
  /// the recording all along. Needed when the path only becomes known after
  /// the save: a checkpoint's scan is persisted while the session is still
  /// open, and only the closing `finish` returns the closed recording's path
  /// (a checkpoint result deliberately carries none). Calm no-ops — nothing
  /// is written, nothing is thrown — for an unknown [scanId] (unsaved or
  /// simulated scan, no `scan.json`), for a [recordingPath] whose file does
  /// not exist, and for a `scan.json` that cannot be read: the linkage is
  /// evidence, never worth damaging a saved scan over. `scan.json` goes
  /// through [writeAtomically], so a crash mid-write can never leave the
  /// half-written metadata [list] would silently skip.
  static Future<void> attachRecording(
    String scanId,
    String recordingPath, {
    String? diagnosticsJson,
  }) async {
    if (recordingPath.isEmpty) return;
    if (!await File(recordingPath).exists()) return;
    final base = await root();
    final dir = _scanDir(base, scanId);
    final metaFile = File(p.join(dir.path, 'scan.json'));
    if (!await metaFile.exists()) return; // unsaved (simulated) scan — no-op
    Map<String, dynamic> j;
    try {
      final decoded = json.decode(await metaFile.readAsString());
      if (decoded is! Map) {
        throw const FormatException('scan.json is not a JSON object');
      }
      j = Map<String, dynamic>.from(decoded);
    } catch (e) {
      if (kDebugMode) {
        debugPrint(
          'StructuraStore: unreadable scan.json for $scanId not linked: $e',
        );
      }
      return;
    }
    // The same note [save] writes — [linkedRecordingPath] reads it back.
    final note = {'recordingPath': recordingPath};
    await File(p.join(dir.path, 'recording.json'))
        .writeAsString(json.encode(note), flush: true);
    j['recordingPath'] = recordingPath;
    // The closing finish, not the earlier open-recorder checkpoint, is the
    // diagnostics authority. Replace the whole native report atomically with
    // the link so framesWritten/bytesWritten include the final frames+footer.
    j.addAll(_parsedJsonField('diagnostics', diagnosticsJson));
    await writeAtomically(metaFile, json.encode(j));
  }

  /// Remove a capture session's recording directory — but ONLY when no scan
  /// still saved under [root()] links it via its `recording.json`. Used when
  /// a capture WITH recording is cancelled or discarded and no scan was ever
  /// saved from the session: otherwise the `<documents>/recordings/<ts>/`
  /// directory (full-colour frames, depth, poses) would be orphaned forever.
  /// [recordingPath] is the recorded `.str1` file path (the `Scan`
  /// `recordingPath` form); the directory around it is removed. Best-effort:
  /// failures are logged in debug builds and never propagated — cleanup must
  /// not break the exit path that asked for it.
  static Future<void> deleteOrphanRecording(String? recordingPath) async {
    if (recordingPath == null || recordingPath.isEmpty) return;
    try {
      final recDir = Directory(File(recordingPath).parent.path);
      if (!await recDir.exists()) return;
      // Guard: any saved scan still linking this recording keeps it alive.
      final base = await root();
      if (await base.exists()) {
        await for (final dir in base.list()) {
          if (dir is! Directory) continue;
          final linked = await linkedRecordingPath(dir);
          if (linked != null &&
              p.equals(File(linked).parent.path, recDir.path)) {
            return; // a saved scan still links this recording — keep it
          }
        }
      }
      await recDir.delete(recursive: true);
    } catch (e) {
      if (kDebugMode) {
        debugPrint('StructuraStore: recording cleanup failed: $e');
      }
    }
  }

  /// Renames a saved scan: the name in `scan.json` and the GeoJSON sidecar's
  /// title. Never throws — the same contract as [load]: an unreadable
  /// `scan.json` (corrupt or not a JSON object) is skipped with a debug-mode
  /// log instead of surfacing a decode error, and a corrupt sidecar is left
  /// as it is while the metadata still takes the new name. A missing
  /// `scan.json` (unsaved / simulated scan) is a no-op.
  static Future<void> rename(String id, String name) async {
    final base = await root();
    final metaFile = File(p.join(_scanDir(base, id).path, 'scan.json'));
    if (!await metaFile.exists()) return; // unsaved (simulated) scan — no-op
    Map<String, dynamic> j;
    try {
      final decoded = json.decode(await metaFile.readAsString());
      if (decoded is! Map) {
        throw const FormatException('scan.json is not a JSON object');
      }
      j = Map<String, dynamic>.from(decoded);
    } catch (e) {
      if (kDebugMode) {
        debugPrint(
          'StructuraStore: unreadable scan.json for $id not renamed: $e',
        );
      }
      return;
    }
    j['name'] = name;
    await writeAtomically(metaFile, json.encode(j));
    // Keep the GeoJSON sidecar's title in step too, when present.
    final geoFile = File(p.join(_scanDir(base, id).path, 'scan.geojson'));
    if (await geoFile.exists()) {
      try {
        final g =
            json.decode(await geoFile.readAsString()) as Map<String, dynamic>;
        (g['properties'] as Map<String, dynamic>)['name'] = name;
        await writeAtomically(geoFile, json.encode(g));
      } catch (e) {
        // A corrupt sidecar must not undo the (already written) rename.
        if (kDebugMode) {
          debugPrint('StructuraStore: scan.geojson for $id not renamed: $e');
        }
      }
    }
  }

  // ── settings (geotag toggle lives here — no extra plugin) ────────────────

  static Future<File> _settingsFile() async {
    final base = await root();
    await base.create(recursive: true);
    return File(p.join(base.path, 'settings.json'));
  }

  static Future<bool> geotagEnabled() async {
    try {
      final f = await _settingsFile();
      if (!await f.exists()) return false;
      final j = json.decode(await f.readAsString()) as Map<String, dynamic>;
      return j['geotag'] == true;
    } catch (_) {
      return false;
    }
  }

  static Future<void> setGeotagEnabled(bool enabled) async {
    final f = await _settingsFile();
    Map<String, dynamic> j = {};
    if (await f.exists()) {
      try {
        j = json.decode(await f.readAsString()) as Map<String, dynamic>;
      } catch (_) {}
    }
    j['geotag'] = enabled;
    await f.writeAsString(json.encode(j), flush: true);
  }

  /// Whether the camera-view surface preview (the scanned snapshot drawn as
  /// room-anchored points over the camera image) is on. Default TRUE — the
  /// feature is on unless the user switched it off, so a missing/corrupt
  /// settings file must never turn it off.
  static Future<bool> liveSurfacePreviewEnabled() async {
    try {
      final f = await _settingsFile();
      if (!await f.exists()) return true;
      final j = json.decode(await f.readAsString()) as Map<String, dynamic>;
      return j['liveSurfacePreview'] != false;
    } catch (_) {
      return true;
    }
  }

  static Future<void> setLiveSurfacePreviewEnabled(bool enabled) async {
    final f = await _settingsFile();
    Map<String, dynamic> j = {};
    if (await f.exists()) {
      try {
        j = json.decode(await f.readAsString()) as Map<String, dynamic>;
      } catch (_) {}
    }
    j['liveSurfacePreview'] = enabled;
    await f.writeAsString(json.encode(j), flush: true);
  }

  /// Whether scanned points are hidden behind nearer objects in the camera
  /// view (faded where the phone's live depth shows a nearer surface).
  /// Default FALSE — experimental, Android only, never validated on a phone,
  /// so a missing/corrupt settings file must never turn it on.
  static Future<bool> pointOcclusionEnabled() async {
    try {
      final f = await _settingsFile();
      if (!await f.exists()) return false;
      final j = json.decode(await f.readAsString()) as Map<String, dynamic>;
      return j['pointOcclusion'] == true;
    } catch (_) {
      return false;
    }
  }

  static Future<void> setPointOcclusionEnabled(bool enabled) async {
    final f = await _settingsFile();
    Map<String, dynamic> j = {};
    if (await f.exists()) {
      try {
        j = json.decode(await f.readAsString()) as Map<String, dynamic>;
      } catch (_) {}
    }
    j['pointOcclusion'] = enabled;
    await f.writeAsString(json.encode(j), flush: true);
  }

  /// Whether the live camera image is drawn in the capture view. Default
  /// FALSE — capture works from depth + tracking alone, so a missing or
  /// corrupt settings file must never turn the image on by itself; the
  /// capture view then shows one neutral dark grey instead.
  static Future<bool> cameraImageEnabled() async {
    try {
      final f = await _settingsFile();
      if (!await f.exists()) return false;
      final j = json.decode(await f.readAsString()) as Map<String, dynamic>;
      return j['cameraImage'] == true;
    } catch (_) {
      return false;
    }
  }

  static Future<void> setCameraImageEnabled(bool enabled) async {
    final f = await _settingsFile();
    Map<String, dynamic> j = {};
    if (await f.exists()) {
      try {
        j = json.decode(await f.readAsString()) as Map<String, dynamic>;
      } catch (_) {}
    }
    j['cameraImage'] = enabled;
    await f.writeAsString(json.encode(j), flush: true);
  }

  /// Whether captures record the SECOND depth map (CONTRACT v2 items D-1e /
  /// D-2: iOS its smoothed `sceneDepth`, Android the full depth image — one
  /// Details-panel switch for both, sent to `start` as
  /// `recordSmoothedDepth` / `recordFullDepth`). Default FALSE — the native
  /// default either way, so a missing or corrupt settings file must never
  /// turn the extra recording on.
  static Future<bool> recordSecondDepthEnabled() async {
    try {
      final f = await _settingsFile();
      if (!await f.exists()) return false;
      final j = json.decode(await f.readAsString()) as Map<String, dynamic>;
      return j['recordSecondDepth'] == true;
    } catch (_) {
      return false;
    }
  }

  static Future<void> setRecordSecondDepthEnabled(bool enabled) async {
    final f = await _settingsFile();
    Map<String, dynamic> j = {};
    if (await f.exists()) {
      try {
        j = json.decode(await f.readAsString()) as Map<String, dynamic>;
      } catch (_) {}
    }
    j['recordSecondDepth'] = enabled;
    await f.writeAsString(json.encode(j), flush: true);
  }

  /// Whether NEW scans get their saved vertex colours neutralised (the
  /// measured warm cast cancelled — an ESTIMATE, see
  /// lib/mesh/colour_neutralise.dart). Default FALSE — the owner decision is
  /// "as seen": colours stay as the camera saw them, so a missing or corrupt
  /// settings file must never turn the estimate on. Stored PER APP (this
  /// settings file, not per scan): the scans that WERE captured with it on
  /// record the fact — and the applied offset — in their own
  /// `processMetrics` (see [save]), which is also what old scans read back
  /// as "off" when the key is absent.
  static Future<bool> colourNeutraliseEnabled() async {
    try {
      final f = await _settingsFile();
      if (!await f.exists()) return false;
      final j = json.decode(await f.readAsString()) as Map<String, dynamic>;
      return j['colourNeutralise'] == true;
    } catch (_) {
      return false;
    }
  }

  static Future<void> setColourNeutraliseEnabled(bool enabled) async {
    final f = await _settingsFile();
    Map<String, dynamic> j = {};
    if (await f.exists()) {
      try {
        j = json.decode(await f.readAsString()) as Map<String, dynamic>;
      } catch (_) {}
    }
    j['colourNeutralise'] = enabled;
    await f.writeAsString(json.encode(j), flush: true);
  }

  // ── helpers ──────────────────────────────────────────────────────────────

  /// The temp-file suffix [writeAtomically] writes beside its target.
  static const String _tmpSuffix = '.tmp';

  /// Monotonic serial mixed into [writeAtomically]'s temporary names: two
  /// saves of one scan CAN overlap (the calibrate save and the check-span
  /// save run without a busy flag between them), and with the old single
  /// `<target>.tmp` the second write opened the SAME temp file the first
  /// was still filling — one could rename the other's half-written file
  /// over the target. `<target>.<pid>.<serial>.tmp` is unique to the call
  /// within one isolate, so each rename moves a complete file.
  static int _tmpSerial = 0;

  /// Crash-safe text write: [contents] goes to a temp file unique to THIS
  /// call (`<target>.<pid>.<serial>.tmp`) in the SAME directory (so the
  /// rename never crosses a file system) and is then renamed over
  /// [target]. A crash mid-write therefore leaves the previous file intact
  /// and at worst a stale temp file beside it — never a half-written
  /// `scan.json`, which [list] would silently skip. Overlapping writes of
  /// one scan each get their own temp name and cannot rename each other's
  /// half-written file. If the temporary file or the rename fails (a file
  /// system that refuses it), the method falls back to the plain direct
  /// write, so a successful write stays successful. Temp files are
  /// best-effort cleaned up; I/O errors of the fallback write itself
  /// propagate as before. Every reader of a scan directory opens exact
  /// file names only — [list] reads `scan.json` and skips everything else,
  /// [load] reads its files by name — so a leftover temp file is ignored.
  static Future<void> writeAtomically(File target, String contents) async {
    final tmp = File('${target.path}.$pid.${_tmpSerial++}$_tmpSuffix');
    try {
      await tmp.writeAsString(contents, flush: true);
      await tmp.rename(target.path);
    } catch (_) {
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {
        // A leftover temp file is harmless (nothing reads it).
      }
      await target.writeAsString(contents, flush: true);
    }
  }

  /// The persisted capture preset: the explicit `preset` key when it names a
  /// known value; otherwise derived from the stored diagnostics'
  /// `settings.mode` so scans saved BEFORE presets existed benefit too.
  /// Unknown/missing names yield null — loading never throws on them.
  static ScanPreset? _presetFromMeta(Map<String, dynamic> j) {
    final direct = ScanPreset.tryFromName(j['preset'] as String?);
    return direct ?? ScanPreset.fromDiagnostics(j['diagnostics']);
  }

  /// Vector3 extents → [x, y, z] list for the metadata JSON.
  static List<double> _extents(vm.Vector3 d) => [d.x, d.y, d.z];
}
