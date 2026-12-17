import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:gal/gal.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../mesh/splat.dart';
import '../model/scan.dart';
import '../vectorize/persistence.dart';
import '../vectorize/point_claim.dart';
import 'exporters.dart';
import 'gltf_exporter.dart';
import 'ifc_exporter.dart';
import 'e57_exporter.dart';
import 'las_exporter.dart';
import 'pts_exporter.dart';

/// Turns a [Scan] into a file in the chosen format, then hands it to the system
/// share sheet or saves it to the photo library. This is where "shareable to
/// other tools" + "save to Photos" actually happen.
class ExportService {
  /// USDZ is produced by the native plugin (Apple's Model I/O on iOS; a bundled
  /// converter on Android). This channel requests it.
  static const MethodChannel _usdz = MethodChannel('structura/export');

  /// Write [scan] in [format] to a temp file and return its path.
  ///
  /// [includeLocation] is the per-export choice for the formats that can
  /// carry the scan's geotag (E57 `coordinateMetadata`, the IFC `IfcSite`).
  /// It defaults to FALSE — the same opt-in as the PDF report and the review
  /// bundle — and is ignored by every format that never writes a position.
  ///
  /// [includeDoubtful] is the per-export choice for the CAD/BIM plane
  /// deliverables (DXF, IFC): by default only planes that stand firm (R13/R20)
  /// are written; doubtful fitted planes are written only on request, on
  /// their own separate layer/property. Ignored by every other format.
  Future<String> writeToFile(
    Scan scan,
    ExportFormat format, {
    bool includeLocation = false,
    bool includeDoubtful = false,
  }) async {
    final dir = await getTemporaryDirectory();
    final safe = scan.name.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
    final path = p.join(dir.path, '$safe.${format.ext}');

    if (format == ExportFormat.usdz) {
      // native round-trip: hand the mesh over, get back a USDZ file path
      final blob = _packMeshForNative(scan.mesh);
      final String? result;
      try {
        result = await _usdz.invokeMethod<String>('exportUsdz', {
          'mesh': blob,
          'name': safe,
        });
      } on MissingPluginException {
        // No native USDZ converter on this platform/build (e.g. a test host or
        // an Android build without the bundled converter). A typed, honest
        // failure the UI can toast — never silently-wrong bytes.
        throw const ExportException(
          'USDZ export needs the native converter, which this build '
          'doesn’t include.',
        );
      } on PlatformException catch (e) {
        throw ExportException(e.message ?? 'USDZ export failed.');
      }
      return result ?? path;
    }

    final bytes =
        _encode(scan, format, includeLocation: includeLocation, includeDoubtful: includeDoubtful);
    final file = File(path);
    if (bytes is String) {
      await file.writeAsString(bytes);
    } else {
      await file.writeAsBytes(bytes as Uint8List);
    }
    return path;
  }

  /// Triangle formats produce nothing usable from a points-only scan (Android
  /// before meshing lands) — the export sheet disables them; same gate here.
  static bool formatNeedsMesh(ExportFormat format) =>
      format == ExportFormat.stl ||
      format == ExportFormat.glb ||
      format == ExportFormat.gltf ||
      format == ExportFormat.usdz;

  /// The honest reason this format is disabled for [scan] (shown as the option's
  /// subtitle + why the row is grey), or null when the option is tappable.
  static String? disabledReason(Scan scan, ExportFormat format) {
    switch (format) {
      case ExportFormat.stl:
      case ExportFormat.glb:
      case ExportFormat.gltf:
      case ExportFormat.usdz:
        return scan.mesh.isEmpty ? 'needs mesh' : null;
      case ExportFormat.ply:
        // Meshed scans export the mesh; cloud-only scans the cloud. Neither
        // → there is literally no geometry to write.
        final noCloud = scan.pointCloud == null || scan.pointCloud!.isEmpty;
        return (scan.mesh.isEmpty && noCloud) ? 'no geometry in this scan' : null;
      case ExportFormat.obj:
        return null; // falls back to cloud vertices, or an (honest) empty file
      case ExportFormat.dxf:
      case ExportFormat.ifc:
        // Both are plane deliverables; IFC also wants a meshed scan for
        // context but planes alone are a valid IFC deliverable. A scan with
        // fitted vector objects (vectorizePlanes ON) qualifies even when the
        // phone recorded no planes (histogram-seeded fit).
        return (scan.planes.isEmpty && (scan.primitives ?? const []).isEmpty)
            ? 'No planes in this scan'
            : null;
      case ExportFormat.e57:
      case ExportFormat.las:
      case ExportFormat.pts:
        // LAS and PTS are points-only by definition. A meshed scan without a
        // stored cloud still has vertex geometry, but both want the dense
        // cloud — only offer them when the cloud exists.
        final hasCloud = scan.pointCloud != null && !scan.pointCloud!.isEmpty;
        return hasCloud ? null : 'No points in this scan';
    }
  }

  /// True when [scan] carries fitted plane objects that stand doubtful
  /// (R13/R20) — the planes the CAD/BIM exports (DXF, IFC) leave out by
  /// default. Drives the per-export doubtful ask: without doubtful planes
  /// there is nothing to ask about, exactly like the location ask without
  /// a geotag.
  static bool hasDoubtfulPlanes(Scan scan) {
    final objects = scan.primitives;
    if (objects == null) return false;
    for (final o in objects) {
      // Degenerate outlines are never written, on request or not.
      if (o.outline.length < 3) continue;
      if (planeStanding(o) == PlaneStanding.doubtful) return true;
    }
    return false;
  }

  /// The export sheet's summary line for the plane deliverables (DXF, IFC):
  /// how many planes are written and how many were left out as doubtful
  /// (R20) — e.g. "DXF: 6 firm planes; 9 doubtful planes not exported".
  /// Null for every other format and for scans with neither fitted objects
  /// nor detected planes (the row shows its disabled reason instead).
  ///
  /// Objects WITHOUT a standing (provisional live fits, legacy paths) are
  /// written as before, so they are counted in the written planes and named
  /// "provisional"; scans without fitted objects have no standing at all and
  /// keep the plain "N planes" line.
  static String? planeExportSummary(Scan scan, ExportFormat format) {
    if (format != ExportFormat.dxf && format != ExportFormat.ifc) return null;
    final tag = format == ExportFormat.dxf ? 'DXF' : 'IFC';
    final objects = scan.primitives;
    if (objects != null && objects.isNotEmpty) {
      var firm = 0, provisional = 0, doubtful = 0;
      for (final o in objects) {
        // Degenerate outlines are never written, on request or not.
        if (o.outline.length < 3) continue;
        switch (planeStanding(o)) {
          case PlaneStanding.firm:
            firm++;
          case PlaneStanding.doubtful:
            doubtful++;
          case null:
            provisional++;
        }
      }
      final written = [
        _count(firm, 'firm plane'),
        if (provisional > 0) _count(provisional, 'provisional plane'),
      ].join(', ');
      return doubtful > 0
          ? '$tag: $written; ${_count(doubtful, 'doubtful plane')} not exported'
          : '$tag: $written';
    }
    // Legacy path: detected planes carry no standing — all are written.
    if (scan.planes.isEmpty) return null;
    return '$tag: ${_count(scan.planes.length, 'plane')}';
  }

  static String _count(int n, String noun) => '$n $noun${n == 1 ? '' : 's'}';

  /// The export sheet's summary line for the PTS point cloud: how many points
  /// are written and where the saved cloud comes from — e.g. "PTS: 84,412
  /// points, cloud origin: fused-depth". Null for every other format and for
  /// scans without points (the row shows its disabled reason instead). A scan
  /// with no recorded origin gets only the count: unknown stays unknown,
  /// nothing is guessed (the same rule as the PLY origin comment).
  static String? ptsExportSummary(Scan scan, ExportFormat format) {
    if (format != ExportFormat.pts) return null;
    final cloud = scan.pointCloud;
    final count =
        (cloud != null && cloud.count > 0) ? cloud.count : scan.mesh.vertexCount;
    if (count == 0) return null;
    final origin = scan.pointCloudOrigin;
    return origin == null
        ? 'PTS: $count points'
        : 'PTS: $count points, cloud origin: ${origin.wireName}';
  }

  /// Export + open the system share sheet (send to any app / AirDrop / Files).
  /// [includeLocation] and [includeDoubtful] are passed through to
  /// [writeToFile] (see there).
  Future<void> shareToTools(
    Scan scan,
    ExportFormat format, {
    bool includeLocation = false,
    bool includeDoubtful = false,
  }) async {
    final path = await writeToFile(
      scan,
      format,
      includeLocation: includeLocation,
      includeDoubtful: includeDoubtful,
    );
    await Share.shareXFiles(
      [XFile(path, mimeType: format.mimeType)],
      subject: '${scan.name} — Structura export (${format.label})',
    );
  }

  /// Save an image render (or a USDZ preview) to the photo library.
  ///
  /// Photos only accepts images/videos, so we save the caller-provided render
  /// [pngBytes] (a snapshot of the 3D viewer). The mesh itself goes through
  /// [shareToTools] / Files, not Photos.
  Future<void> saveRenderToPhotos(Uint8List pngBytes, {String album = 'Structura'}) async {
    final hasAccess = await Gal.hasAccess(toAlbum: true);
    if (!hasAccess) {
      final granted = await Gal.requestAccess(toAlbum: true);
      if (!granted) {
        throw const ExportException('Photos permission denied.');
      }
    }
    await Gal.putImageBytes(pngBytes, album: album);
  }

  // ── the untrained Gaussian splat seed ──────────────────────────────────────

  /// The export-sheet label for the splat seed row. "(untrained)" is the
  /// point: the file is the captured point set in the 3DGS file format, not
  /// a trained radiance field — it must never read as a finished or
  /// photorealistic capture.
  static const String seedLabel = 'Gaussian splat seed (untrained)';

  /// The seed row's always-on sub-text, in plain words: what the file is,
  /// what it is not, and what it still needs.
  static const String seedSubtitle = 'The captured point set in the splat '
      'file format — not a trained splat. It needs training on a computer.';

  /// The honest reason the seed row is disabled for [scan], or null when the
  /// captured cloud can be seeded from. Same gate as LAS: the seed IS the
  /// captured points, so without a cloud there is nothing to write — the
  /// sheet greys the row out with this reason.
  static String? seedDisabledReason(Scan scan) =>
      (scan.pointCloud == null || scan.pointCloud!.isEmpty)
          ? 'No points in this scan'
          : null;

  /// Write the untrained Gaussian splat seed ([SplatExporter.encodeSeedPly])
  /// to a temp file named `<scan>-splat-seed.ply` and return its path.
  ///
  /// Throws a typed [ExportException] on a scan with no points, so a caller
  /// that bypassed the sheet's greyed-out row gets an honest, toastable
  /// failure — never an empty "seed" file.
  Future<String> writeSeedToFile(Scan scan) async {
    if (seedDisabledReason(scan) != null) {
      throw const ExportException(
        'No points in this scan — nothing to seed a splat from.',
      );
    }
    final dir = await getTemporaryDirectory();
    final safe = scan.name.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
    final path = p.join(dir.path, '$safe-splat-seed.ply');
    await File(path).writeAsBytes(SplatExporter.encodeSeedPly(scan));
    return path;
  }

  /// Share the untrained seed through the same system share sheet as the
  /// other formats. A local file only: no network, no upload, no photo
  /// library. The seed carries no GPS position, so there is no location ask.
  Future<void> shareSeedPly(Scan scan) async {
    final path = await writeSeedToFile(scan);
    await Share.shareXFiles(
      [XFile(path, mimeType: ExportFormat.ply.mimeType)],
      subject: '${scan.name} — Structura export '
          '(Gaussian splat seed, untrained)',
    );
  }

  /// A convenience list of formats to offer in the UI, in a sensible order.
  /// The formats the export sheet offers. `.gltf` is intentionally absent —
  /// the encoder emits a self-contained GLB and a `.gltf` extension would be
  /// rejected by strict parsers; GLB covers the same tooling. USDZ needs the
  /// native iOS channel (Android ships without it), so it stays an AR-only
  /// product ([ArService]), not a sheet option. Per-option availability gates
  /// live in [disabledReason] — the sheet greys those rows out honestly.
  static List<ExportFormat> get offered => const [
        ExportFormat.glb,
        ExportFormat.obj,
        ExportFormat.ply,
        ExportFormat.stl,
        ExportFormat.dxf,
        ExportFormat.las,
        ExportFormat.pts,
        ExportFormat.e57,
        ExportFormat.ifc,
      ];

  // ── encoding dispatch ──────────────────────────────────────────────────────

  Object _encode(
    Scan scan,
    ExportFormat format, {
    bool includeLocation = false,
    bool includeDoubtful = false,
  }) {
    final m = scan.mesh;
    switch (format) {
      case ExportFormat.obj:
        // Points-only scan (Android before meshing): write the cloud as OBJ
        // vertices — real geometry CAD can import, minus faces that don't exist.
        if (m.isEmpty && scan.pointCloud != null && !scan.pointCloud!.isEmpty) {
          return MeshExporters.encodeObjCloud(scan.pointCloud!, name: scan.name);
        }
        return MeshExporters.encodeObj(m, name: scan.name);
      case ExportFormat.stl:
        return MeshExporters.encodeStl(m, header: scan.name);
      case ExportFormat.ply:
        // A meshed scan exports its current processed mesh, consistently with
        // the viewer, measurement, and OBJ/STL/GLB. Cloud-only scans remain PLY
        // — their header states the saved cloud's origin when the scan
        // records one. The cloud is the CLAIMED copy (D-8): unclassified
        // points on a saved fitted plane export under its class code — a
        // copy, the stored scan is never rewritten; without fitted objects
        // the same instance, today's bytes.
        return m.isEmpty
            ? MeshExporters.encodePlyCloud(
                claimPlaneClasses(scan) ??
                    scan.pointCloud ??
                    PointCloud(positions: Float32List(0)),
                origin: scan.pointCloudOrigin,
              )
            : MeshExporters.encodePlyMesh(m);
      case ExportFormat.glb:
        return GltfExporter.encodeGlb(m, name: scan.name);
      case ExportFormat.gltf:
        // For .gltf we still embed the buffer (data URI would bloat); most tools
        // read GLB fine, but when a user picks .gltf we write the GLB bytes under
        // the .gltf name would be wrong — so emit a self-contained GLB and note
        // it. Split gltf+bin is a later option (docs/EXPORT.md).
        return GltfExporter.encodeGlb(m, name: scan.name);
      case ExportFormat.usdz:
        // Unreachable on Android (writeToFile routes USDZ to the native
        // channel before this switch); kept for exhaustiveness.
        throw StateError('USDZ is exported via the native channel');
      case ExportFormat.dxf:
        // Structural planes as 3DFACE rectangles — the CAD-ready deliverable
        // of the recognition layer. With fitted vector objects
        // (vectorizePlanes ON) the objects' closed outlines export instead
        // (layers STRUCTURAVECTOR_<CLASS>); the flag OFF path is unchanged.
        // Doubtful fitted planes are written only on request, on the separate
        // STRUCTURA_DOUBTFUL layer (R20).
        return MeshExporters.encodeDxfForScan(
          scan,
          includeDoubtful: includeDoubtful,
        );
      case ExportFormat.las:
        // LAS 1.4 point cloud — the surveying/GIS deliverable (CloudCompare,
        // QGIS, LAStools). Points come from the scan's cloud.
        return encodeLasPointCloud(scan);
      case ExportFormat.pts:
        // ASCII PTS point cloud — the interchange text form of the Leica PTS
        // family (opens in CloudCompare, Open3D, Cyclone importers). Points
        // come from the scan's cloud; the trailing comment block carries the
        // provenance (unit, colour, intensity, cloud origin).
        return encodePtsPointCloud(scan);
      case ExportFormat.e57:
        // ASTM E57 point cloud — the exchange format for Cyclone 3DR,
        // CloudCompare and ReCap (the open route into Leica's tools).
        // The GPS origin is written only when the user opted in.
        return encodeE57PointCloud(scan, includeLocation: includeLocation);
      case ExportFormat.ifc:
        // IFC4x3 structural planes — the BIM deliverable (Revit/BlenderBIM/
        // Solibri read IFC via STEP). The IfcSite (the position on Earth)
        // is written only when the user opted in; doubtful fitted planes
        // likewise only on request, then with their standing property (R20).
        return encodeIfcPlanes(
          scan,
          includeLocation: includeLocation,
          includeDoubtful: includeDoubtful,
        );
    }
  }

  /// Re-pack a mesh into the same STM1 blob the capture channel uses, so the
  /// native USDZ exporter can decode it with shared code.
  Uint8List _packMeshForNative(MeshData m) {
    final hasNormals = m.hasNormals;
    final hasColors = m.hasColors;
    var flags = 0;
    if (hasNormals) flags |= 0x1;
    if (hasColors) flags |= 0x2;
    final size = 16 +
        m.positions.lengthInBytes +
        (hasNormals ? m.normals.lengthInBytes : 0) +
        (hasColors ? m.colors.lengthInBytes : 0) +
        m.indices.lengthInBytes;
    final out = Uint8List(size);
    final bd = ByteData.sublistView(out);
    var o = 0;
    bd.setUint32(o, 0x53544D31, Endian.little); // 'STM1'
    bd.setUint32(o + 4, m.vertexCount, Endian.little);
    bd.setUint32(o + 8, m.indices.length, Endian.little);
    bd.setUint32(o + 12, flags, Endian.little);
    o += 16;
    for (final v in m.positions) {
      bd.setFloat32(o, v, Endian.little);
      o += 4;
    }
    if (hasNormals) {
      for (final v in m.normals) {
        bd.setFloat32(o, v, Endian.little);
        o += 4;
      }
    }
    if (hasColors) {
      for (final v in m.colors) {
        bd.setUint8(o, v);
        o += 1;
      }
    }
    for (final v in m.indices) {
      bd.setUint32(o, v, Endian.little);
      o += 4;
    }
    return out;
  }
}

class ExportException implements Exception {
  const ExportException(this.message);
  final String message;
  @override
  String toString() => 'ExportException: $message';
}
