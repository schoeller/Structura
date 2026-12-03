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
/// replaced it, the planes it was measured against, and the processing
/// metrics as they were.
class StraightenBackup {
  const StraightenBackup({
    required this.mesh,
    required this.planes,
    this.processMetricsJson,
  });

  final MeshData mesh;
  final List<ScanPlaneInfo> planes;
  final String? processMetricsJson;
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

    // metadata (last, so its presence means the scan is complete)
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
      if (scan.diagnosticsJson != null)
        'diagnostics': json.decode(scan.diagnosticsJson!),
      if (scan.recordingPath != null) 'recordingPath': scan.recordingPath,
      if (scan.processMetricsJson != null)
        'processMetrics': json.decode(scan.processMetricsJson!),
    };
    await File(p.join(dir.path, 'scan.json'))
        .writeAsString(json.encode(meta), flush: true);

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
    final primitives = scan.primitives;
    if (primitives != null && primitives.isNotEmpty) {
      final vertexCount = scan.mesh.vertexCount;
      await File(p.join(dir.path, primitivesFileName)).writeAsString(
        encodePrimitivesJson(
          objects: primitives,
          fittedMesh: fittedMeshForScan(scan),
          voxelSizeMeters: voxelSizeFromDiagnosticsJson(scan.diagnosticsJson),
          pointCount: vertexCount,
          unclaimedPointCount: unclaimedPointCountFor(primitives, vertexCount),
        ),
        flush: true,
      );
    }
    return dir.path;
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

  /// Archive [scan]'s CURRENT mesh / planes / processing metrics as the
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
      return StraightenBackup(
        mesh: mesh,
        planes: planes,
        processMetricsJson: processMetricsJson,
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
    for (final name in [_straightenMeshFile, _straightenMetaFile]) {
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

  static Future<Scan> load(String id) async {
    final base = await root();
    final dir = _scanDir(base, id);
    final j =
        json.decode(await File(p.join(dir.path, 'scan.json')).readAsString())
            as Map<String, dynamic>;
    final meshBlob = await File(p.join(dir.path, 'mesh.stm1')).readAsBytes();
    final cloudFile = File(p.join(dir.path, 'cloud.stc1'));
    final cloudBlob =
        await cloudFile.exists() ? await cloudFile.readAsBytes() : null;

    // Vectorize sidecar: null when absent/corrupt/newer — old scans and
    // unknown schema versions load as "no objects", never throw.
    List<PrimitiveObject>? primitives;
    final primitivesFile = File(p.join(dir.path, primitivesFileName));
    if (await primitivesFile.exists()) {
      try {
        primitives =
            decodePrimitivesJson(await primitivesFile.readAsString())?.objects;
      } catch (_) {
        primitives = null;
      }
    }

    return Scan(
      id: j['id'] as String,
      name: j['name'] as String,
      createdAt: DateTime.parse(j['createdAt'] as String),
      quality: CaptureQuality.values.firstWhere(
        (q) => q.name == j['quality'],
        orElse: () => CaptureQuality.unknown,
      ),
      gravityAligned: j['gravityAligned'] as bool? ?? false,
      preset: _presetFromMeta(j),
      geo: j['geo'] == null
          ? null
          : ScanGeo.fromJson(j['geo'] as Map<String, dynamic>),
      loop: j['loop'] == null
          ? null
          : ScanLoopInfo.fromJson(j['loop'] as Map<String, dynamic>),
      calibration: j['calibration'] == null
          ? null
          : ScanCalibration.fromJson(j['calibration'] as Map<String, dynamic>),
      planes: j['planes'] == null
          ? const <ScanPlaneInfo>[]
          : (j['planes'] as List)
              .map(
                (e) => ScanPlaneInfo.fromJson((e as Map).cast<String, dynamic>()),
              )
              .toList(),
      // diagnostics evidence survives the round-trip
      diagnosticsJson:
          j['diagnostics'] == null ? null : json.encode(j['diagnostics']),
      recordingPath: j['recordingPath'] as String?,
      processMetricsJson:
          j['processMetrics'] == null ? null : json.encode(j['processMetrics']),
      mesh: MeshCodec.decodeMesh(meshBlob),
      pointCloud: cloudBlob != null ? MeshCodec.decodeCloud(cloudBlob) : null,
      primitives: primitives,
    );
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

  static Future<void> rename(String id, String name) async {
    final base = await root();
    final metaFile = File(p.join(_scanDir(base, id).path, 'scan.json'));
    if (!await metaFile.exists()) return; // unsaved (simulated) scan — no-op
    final j =
        json.decode(await metaFile.readAsString()) as Map<String, dynamic>;
    j['name'] = name;
    await metaFile.writeAsString(json.encode(j), flush: true);
    // Keep the GeoJSON sidecar's title in step too, when present.
    final geoFile = File(p.join(_scanDir(base, id).path, 'scan.geojson'));
    if (await geoFile.exists()) {
      final g =
          json.decode(await geoFile.readAsString()) as Map<String, dynamic>;
      (g['properties'] as Map<String, dynamic>)['name'] = name;
      await geoFile.writeAsString(json.encode(g), flush: true);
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

  // ── helpers ──────────────────────────────────────────────────────────────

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
