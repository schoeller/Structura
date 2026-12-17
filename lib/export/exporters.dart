import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import '../model/scan.dart';
import '../vectorize/persistence.dart';
import '../vectorize/plane_objects.dart';
import 'package:vector_math/vector_math_64.dart' as vm;

/// The formats Structura can write. USDZ is produced natively (Apple's tooling)
/// and lives in the platform plugin; the rest are pure-Dart encoders here so both
/// platforms export identically.
enum ExportFormat { obj, gltf, glb, ply, stl, usdz, dxf, las, pts, ifc, e57 }

extension ExportFormatMeta on ExportFormat {
  String get ext => switch (this) {
        ExportFormat.obj => 'obj',
        ExportFormat.gltf => 'gltf',
        ExportFormat.glb => 'glb',
        ExportFormat.ply => 'ply',
        ExportFormat.stl => 'stl',
        ExportFormat.usdz => 'usdz',
        ExportFormat.dxf => 'dxf',
        ExportFormat.las => 'las',
        ExportFormat.pts => 'pts',
        ExportFormat.ifc => 'ifc',
        ExportFormat.e57 => 'e57',
      };

  /// IANA-registered or de-facto MIME type, handed to the share sheet so other
  /// apps open the file with the right importer.
  String get mimeType => switch (this) {
        ExportFormat.obj => 'model/obj',
        ExportFormat.gltf => 'model/gltf+json',
        ExportFormat.glb => 'model/gltf-binary',
        ExportFormat.ply => 'application/octet-stream',
        ExportFormat.stl => 'model/stl',
        ExportFormat.usdz => 'model/vnd.usdz+zip',
        ExportFormat.dxf => 'image/vnd.dxf',
        ExportFormat.las => 'application/octet-stream',
        ExportFormat.pts => 'application/octet-stream',
        ExportFormat.ifc => 'application/x-step',
        ExportFormat.e57 => 'application/octet-stream',
      };

  String get label => switch (this) {
        ExportFormat.obj => 'OBJ (Blender / CAD)',
        ExportFormat.gltf => 'glTF (web / three.js)',
        ExportFormat.glb => 'GLB (web, single file)',
        ExportFormat.ply => 'PLY (point cloud / MeshLab)',
        ExportFormat.stl => 'STL (3D printing)',
        ExportFormat.usdz => 'USDZ (Apple / AR)',
        ExportFormat.dxf => 'DXF (CAD planes)',
        ExportFormat.las => 'LAS point cloud (.las)',
        ExportFormat.pts => 'PTS point cloud (.pts)',
        ExportFormat.ifc => 'IFC 4x3 planes (.ifc)',
        ExportFormat.e57 => 'E57 point cloud (.e57)',
      };

  /// Whether this exporter runs in Dart (vs. requiring the native plugin, USDZ).
  bool get isDart => this != ExportFormat.usdz;
}

/// The one DXF layer the doubtful fitted planes are written on when the
/// export includes them (R20): a name no firm deliverable uses, so the
/// doubtful outlines cannot be confused with the firm ones.
const String dxfDoubtfulLayer = 'STRUCTURA_DOUBTFUL';

/// Pure-Dart mesh/cloud encoders. Each returns bytes ready to write to a file.
class MeshExporters {
  /// Minimal DXF (R12 ASCII) for the structural planes. Per plane:
  ///   • the real boundary outline as a closed 3D POLYLINE (world coords),
  ///     when the capture recorded polygon vertices (§6.4) — layer
  ///     STRUCTURAOutline;
  ///   • the extent rectangle as a 3DFACE — layer STRUCTURA (always present,
  ///     so older scans without outlines still import as solid faces).
  /// The file opens with a HEADER (units = metres, metric) and a TABLES
  /// section defining every referenced layer; outlines are 3D polylines so
  /// CAD programs keep each vertex's height instead of flattening them.
  /// Imports into AutoCAD/FreeCAD/QCAD and most CAD tools.
  static String encodeDxfPlanes(List<ScanPlaneInfo> planes) {
    final b = StringBuffer();
    _writeDxfPreamble(b, const ['STRUCTURA', 'STRUCTURAOutline']);
    b.writeln('0\nSECTION\n2\nENTITIES');
    for (final p in planes) {
      // The measured outline (§6.4): closed polyline through the world-space
      // boundary vertices. R12-safe POLYLINE/VERTEX/SEQEND.
      if (p.polygon.length >= 9) {
        _writeDxfClosed3dPolyline(b, 'STRUCTURAOutline', p.polygon);
      }
      // Extent rectangle in the plane's own basis (a wall stands upright, a
      // floor spans world X/Z); the outline's bounding rectangle when the
      // capture recorded one.
      final (c1, c2, c3, c4) = _dxfFaceCorners(p);
      String v(int code, double val) => '$code\n${val.toStringAsFixed(4)}\n';
      b.writeln('0\n3DFACE\n8\nSTRUCTURA');
      b.write(v(10, c1.x) + v(20, c1.y) + v(30, c1.z));
      b.write(v(11, c2.x) + v(21, c2.y) + v(31, c2.z));
      b.write(v(12, c3.x) + v(22, c3.y) + v(32, c3.z));
      b.write(v(13, c4.x) + v(23, c4.y) + v(33, c4.z));
    }
    b.writeln('0\nENDSEC\n0\nEOF');
    return b.toString();
  }

  /// Shared R12 prologue for both DXF encoders: a minimal HEADER (units =
  /// metres, metric measurement) and a TABLES section whose LTYPE table
  /// defines CONTINUOUS and whose LAYER table defines every layer the
  /// entities reference — entities on undefined layers are dropped or
  /// misplaced by some CAD importers, and layers referencing a linetype the
  /// file never defines are rejected by strict R12 readers (ezdxf audit,
  /// some AutoCAD import paths).
  static void _writeDxfPreamble(StringBuffer b, Iterable<String> layers) {
    b.writeln('0\nSECTION\n2\nHEADER');
    b.writeln('9\n\$INSUNITS\n70\n6'); // 6 = metres
    b.writeln('9\n\$MEASUREMENT\n70\n1'); // 1 = metric
    b.writeln('0\nENDSEC');
    b.writeln('0\nSECTION\n2\nTABLES');
    // LTYPE table first — every LAYER entry below references CONTINUOUS, so
    // the linetype must be defined before the layers that use it.
    b.writeln('0\nTABLE\n2\nLTYPE');
    b.writeln('70\n1'); // number of table entries
    b.writeln('0\nLTYPE');
    b.writeln('2\nCONTINUOUS');
    b.writeln('70\n0'); // no flags
    b.writeln('3\nSolid line'); // descriptive text
    b.writeln('72\n65'); // alignment: 'A'
    b.writeln('73\n0'); // zero dash-length items: one solid line
    b.writeln('40\n0.0'); // total pattern length
    b.writeln('0\nENDTAB');
    b.writeln('0\nTABLE\n2\nLAYER');
    b.writeln('70\n${layers.length}'); // number of table entries
    for (final name in layers) {
      b.writeln('0\nLAYER');
      b.writeln('2\n$name');
      b.writeln('70\n0'); // no flags: visible, thawed, unlocked
      b.writeln('62\n${_dxfLayerColour(name)}');
      b.writeln('6\nCONTINUOUS');
    }
    b.writeln('0\nENDTAB');
    b.writeln('0\nENDSEC');
  }

  /// One closed 3D POLYLINE (R12) through [flatXyz] world-space xyz triplets.
  /// POLYLINE group 70 = 9: bit 1 closes the loop (no repeated first vertex
  /// needed) and bit 8 makes it a 3D polyline; every VERTEX carries 70 = 32
  /// (3D polyline vertex). A 2D polyline would drop the vertex heights on
  /// import — CAD flattens them to the polyline elevation.
  static void _writeDxfClosed3dPolyline(
    StringBuffer b,
    String layer,
    List<double> flatXyz,
  ) {
    b.writeln('0\nPOLYLINE\n8\n$layer\n66\n1\n70\n9');
    for (var i = 0; i + 2 < flatXyz.length; i += 3) {
      b.writeln('0\nVERTEX\n8\n$layer');
      b.write('10\n${flatXyz[i].toStringAsFixed(4)}\n'
          '20\n${flatXyz[i + 1].toStringAsFixed(4)}\n'
          '30\n${flatXyz[i + 2].toStringAsFixed(4)}\n');
      b.writeln('70\n32');
    }
    // SEQEND carries the polyline's layer (group 8) — strict R12 readers
    // expect the same layer reference the POLYLINE and VERTEX records use.
    b.writeln('0\nSEQEND\n8\n$layer');
  }

  /// ACI colour per layer — deterministic, purely to separate the
  /// deliverables visually on CAD import.
  static int _dxfLayerColour(String layer) => switch (layer) {
        'STRUCTURA' => 7, // white
        'STRUCTURAOutline' => 3, // green
        'STRUCTURAVECTOR_GROUND' => 4, // cyan
        'STRUCTURAVECTOR_ROAD' => 8, // grey
        'STRUCTURAVECTOR_WALL' => 1, // red
        'STRUCTURAVECTOR_SHEETPILE' => 5, // blue
        'STRUCTURAVECTOR_CEILING' => 2, // yellow
        dxfDoubtfulLayer => 6, // magenta: doubtful planes (opt-in only)
        _ => 6, // magenta: UNCLASSIFIED + anything future
      };

  /// Two orthonormal in-plane axes for a unit plane normal [n], chosen
  /// deterministically from the normal itself: near-horizontal planes get
  /// u ≈ world X and v ≈ world Z (both projected into the plane), so a floor
  /// rectangle matches its world-aligned outline; near-vertical planes get
  /// u = the in-plane horizontal direction and v ≈ world up, so a wall
  /// rectangle stands upright.
  static (vm.Vector3, vm.Vector3) _dxfPlaneBasis(vm.Vector3 n) {
    final up = vm.Vector3(0, 1, 0);
    if (n.dot(up).abs() >= 0.5) {
      final x = vm.Vector3(1, 0, 0);
      var u = x.clone()..addScaled(n, -x.dot(n)); // world X → in-plane
      if (u.length < 1e-9) {
        final z = vm.Vector3(0, 0, 1);
        u = z.clone()..addScaled(n, -z.dot(n)); // normal ≈ world X: use world Z
      }
      u.normalize();
      final v = u.clone().cross(n)..normalize(); // ≈ world Z, exactly in-plane
      return (u, v);
    }
    // Near-vertical: up × n is horizontal (⊥ up) and in-plane (⊥ n), and
    // never degenerate because n is at least 60° away from ±up here.
    final u = up.clone().cross(n)..normalize();
    final v = up.clone()..addScaled(n, -up.dot(n))..normalize(); // ≈ world up
    return (u, v);
  }

  /// The 3DFACE rectangle's four world-space corners, CCW. In the plane's own
  /// basis (see [_dxfPlaneBasis]): centre ± extentX/2 · u ± extentZ/2 · v — or
  /// the recorded polygon's bounding rectangle in that basis when one exists,
  /// so the face hugs the real outline.
  static (vm.Vector3, vm.Vector3, vm.Vector3, vm.Vector3) _dxfFaceCorners(
    ScanPlaneInfo p,
  ) {
    final n = vm.Vector3(p.nx, p.ny, p.nz).normalized();
    final (u, v) = _dxfPlaneBasis(n);
    final c = vm.Vector3(p.cx, p.cy, p.cz);
    // corner(a, b) = centre + (a − centre·u)·u + (b − centre·v)·v: the axes
    // only span the plane, the centre carries the plane's position (a wall's
    // face must keep its z, not sit on the world origin).
    final cu = c.dot(u), cv = c.dot(v);
    vm.Vector3 corner(double a, double b) {
      final r = c.clone();
      r.addScaled(u, a - cu);
      r.addScaled(v, b - cv);
      return r;
    }
    double loU = 0, hiU = 0, loV = 0, hiV = 0;
    if (p.polygon.length >= 9) {
      double axisDot(vm.Vector3 a, int i) =>
          a.x * p.polygon[i] + a.y * p.polygon[i + 1] + a.z * p.polygon[i + 2];
      loU = hiU = axisDot(u, 0);
      loV = hiV = axisDot(v, 0);
      for (var i = 3; i + 2 < p.polygon.length; i += 3) {
        final a = axisDot(u, i);
        if (a < loU) loU = a;
        if (a > hiU) hiU = a;
        final w = axisDot(v, i);
        if (w < loV) loV = w;
        if (w > hiV) hiV = w;
      }
    } else {
      loU = -p.extentX / 2;
      hiU = p.extentX / 2;
      loV = -p.extentZ / 2;
      hiV = p.extentZ / 2;
    }
    return (corner(loU, loV), corner(hiU, loV), corner(hiU, hiV),
        corner(loU, hiV));
  }

  /// DXF for a SCAN: with fitted vector objects (vectorizePlanes ON) each
  /// object exports as ONE closed 3D POLYLINE outline on layer
  /// `STRUCTURAVECTOR_<CLASS>`; without them the historical plane export
  /// runs unchanged. Either way the file carries the same HEADER + TABLES
  /// prologue.
  ///
  /// Standing (R20): by default only objects that stand firm — plus objects
  /// with no standing (provisional live fits, legacy paths) — are written;
  /// doubtful objects are left out. With [includeDoubtful] the doubtful
  /// objects are written too, every one of them on the single separate layer
  /// `STRUCTURA_DOUBTFUL` so they cannot be confused with the firm deliverable.
  static String encodeDxfForScan(
    Scan scan, {
    bool includeDoubtful = false,
  }) {
    final objects = scan.primitives;
    if (objects != null && objects.isNotEmpty) {
      return encodeDxfVectorObjects(objects, includeDoubtful: includeDoubtful);
    }
    return encodeDxfPlanes(scan.planes);
  }

  /// The fitted vector objects as closed POLYLINE outlines (R12 ASCII):
  /// one closed 3D POLYLINE per object (flag 70 = 9, vertex flag 32), vertices
  /// in world coordinates on layer `STRUCTURAVECTOR_<CLASS>`
  /// (GROUND/ROAD/WALL/SHEETPILE/CEILING/UNCLASSIFIED). The HEADER + TABLES
  /// prologue defines every layer used. Deterministic, object order.
  ///
  /// Standing (R20): doubtful objects ([planeStanding]) are written only when
  /// [includeDoubtful] is set, and then on the separate `STRUCTURA_DOUBTFUL`
  /// layer — never on a class layer. Objects without a standing (provisional)
  /// are written as before, on their class layer.
  static String encodeDxfVectorObjects(
    List<PrimitiveObject> objects, {
    bool includeDoubtful = false,
  }) {
    final b = StringBuffer();
    final layers = <String>[];
    for (final o in objects) {
      // Same skip rules as the entity pass below: the LAYER table defines
      // exactly the layers this export writes entities on.
      if (o.outline.length < 3) continue;
      if (planeStanding(o) == PlaneStanding.doubtful && !includeDoubtful) {
        continue;
      }
      final layer = _dxfObjectLayer(o);
      if (!layers.contains(layer)) layers.add(layer);
    }
    _writeDxfPreamble(b, layers);
    b.writeln('0\nSECTION\n2\nENTITIES');
    for (final o in objects) {
      // The outline is ≥ 3 CCW points by construction; a degenerate (shorter)
      // outline cannot close, so it is skipped rather than written broken.
      if (o.outline.length < 3) continue;
      if (planeStanding(o) == PlaneStanding.doubtful && !includeDoubtful) {
        continue;
      }
      final layer = _dxfObjectLayer(o);
      final flat = <double>[];
      for (final p in o.outline) {
        flat..add(p.x)..add(p.y)..add(p.z);
      }
      _writeDxfClosed3dPolyline(b, layer, flat);
    }
    b.writeln('0\nENDSEC\n0\nEOF');
    return b.toString();
  }

  /// The DXF layer an object's outline is written on: the doubtful planes'
  /// single separate layer, the class layer otherwise. (Doubtful objects only
  /// reach the writers at all when the export includes them.)
  static String _dxfObjectLayer(PrimitiveObject o) =>
      planeStanding(o) == PlaneStanding.doubtful
          ? dxfDoubtfulLayer
          : 'STRUCTURAVECTOR_${vectorClassLayerSuffix(o.cls)}';

  /// Wavefront OBJ of a point cloud: vertices only, no faces (a points-only
  /// scan has none to write). Colours use the common "v x y z r g b" extension.
  /// Blender/MeshLab import this as a point cloud; some CAD tools show it only
  /// after toggling point display — PLY is the safer point-cloud interchange.
  static String encodeObjCloud(PointCloud c, {String name = 'structura'}) {
    final b = StringBuffer();
    b.writeln('# Structura export — $name');
    b.writeln('# point cloud: ${c.count} points, no faces (mesh export queued)');
    final hasColors = c.colors.isNotEmpty;
    for (var i = 0; i < c.count; i++) {
      final x = c.positions[i * 3];
      final y = c.positions[i * 3 + 1];
      final z = c.positions[i * 3 + 2];
      if (hasColors) {
        final r = c.colors[i * 4] / 255;
        final g = c.colors[i * 4 + 1] / 255;
        final bl = c.colors[i * 4 + 2] / 255;
        b.writeln('v ${_f(x)} ${_f(y)} ${_f(z)} ${_f(r)} ${_f(g)} ${_f(bl)}');
      } else {
        b.writeln('v ${_f(x)} ${_f(y)} ${_f(z)}');
      }
    }
    return b.toString();
  }

  /// Wavefront OBJ (+ optional MTL). Widely read by Blender, CAD, MeshLab.
  /// Colors aren't standard in OBJ; we emit vertex colors as the common
  /// "v x y z r g b" extension that Blender/MeshLab both accept.
  static String encodeObj(MeshData m, {String name = 'structura'}) {
    final b = StringBuffer();
    b.writeln('# Structura export — $name');
    b.writeln('# ${m.vertexCount} verts, ${m.triangleCount} tris');
    final hasColors = m.hasColors;
    for (var v = 0; v < m.vertexCount; v++) {
      final x = m.positions[v * 3];
      final y = m.positions[v * 3 + 1];
      final z = m.positions[v * 3 + 2];
      if (hasColors) {
        final r = m.colors[v * 4] / 255;
        final g = m.colors[v * 4 + 1] / 255;
        final bl = m.colors[v * 4 + 2] / 255;
        b.writeln('v ${_f(x)} ${_f(y)} ${_f(z)} ${_f(r)} ${_f(g)} ${_f(bl)}');
      } else {
        b.writeln('v ${_f(x)} ${_f(y)} ${_f(z)}');
      }
    }
    if (m.hasNormals) {
      for (var v = 0; v < m.vertexCount; v++) {
        b.writeln('vn ${_f(m.normals[v * 3])} ${_f(m.normals[v * 3 + 1])} ${_f(m.normals[v * 3 + 2])}');
      }
    }
    // OBJ is 1-indexed
    for (var t = 0; t < m.indices.length; t += 3) {
      final a = m.indices[t] + 1;
      final c = m.indices[t + 1] + 1;
      final d = m.indices[t + 2] + 1;
      if (m.hasNormals) {
        b.writeln('f $a//$a $c//$c $d//$d');
      } else {
        b.writeln('f $a $c $d');
      }
    }
    return b.toString();
  }

  /// Binary STL — the 3D-printing lingua franca. No color, no normals reused
  /// (STL stores a face normal per triangle, which we compute).
  static Uint8List encodeStl(MeshData m, {String header = 'Structura'}) {
    final triCount = m.triangleCount;
    // 80-byte header + u32 count + 50 bytes/triangle
    final bytes = Uint8List(84 + triCount * 50);
    final bd = ByteData.sublistView(bytes);
    // ASCII-only header: renamed scans like "Café" must not crash the encoder
    final safe = String.fromCharCodes(
      header.codeUnits.map((c) => (c & 0x7F) < 32 ? 63 : (c & 0x7F)),
    );
    final head = ascii.encode(safe.padRight(80).substring(0, 80));
    bytes.setRange(0, 80, head);
    bd.setUint32(80, triCount, Endian.little);
    var o = 84;
    for (var t = 0; t < m.indices.length; t += 3) {
      final ia = m.indices[t], ib = m.indices[t + 1], ic = m.indices[t + 2];
      final ax = m.positions[ia * 3], ay = m.positions[ia * 3 + 1], az = m.positions[ia * 3 + 2];
      final bx = m.positions[ib * 3], by = m.positions[ib * 3 + 1], bz = m.positions[ib * 3 + 2];
      final cx = m.positions[ic * 3], cy = m.positions[ic * 3 + 1], cz = m.positions[ic * 3 + 2];
      // face normal = (b-a) × (c-a), normalized
      final ux = bx - ax, uy = by - ay, uz = bz - az;
      final vx = cx - ax, vy = cy - ay, vz = cz - az;
      var nx = uy * vz - uz * vy;
      var ny = uz * vx - ux * vz;
      var nz = ux * vy - uy * vx;
      final len = (nx * nx + ny * ny + nz * nz);
      if (len > 1e-20) {
        final l = 1.0 / math.sqrt(len);
        nx *= l;
        ny *= l;
        nz *= l;
      }
      bd.setFloat32(o, nx, Endian.little);
      bd.setFloat32(o + 4, ny, Endian.little);
      bd.setFloat32(o + 8, nz, Endian.little);
      o += 12;
      for (final (px, py, pz) in [(ax, ay, az), (bx, by, bz), (cx, cy, cz)]) {
        bd.setFloat32(o, px, Endian.little);
        bd.setFloat32(o + 4, py, Endian.little);
        bd.setFloat32(o + 8, pz, Endian.little);
        o += 12;
      }
      bd.setUint16(o, 0, Endian.little); // attribute byte count
      o += 2;
    }
    return bytes;
  }

  /// Binary PLY — the point-cloud/mesh format MeshLab & CloudCompare love. When
  /// [asPointCloud] uses the scan's cloud; otherwise writes the mesh with faces.
  static Uint8List encodePlyMesh(MeshData m) {
    final hasColors = m.hasColors;
    final header = StringBuffer()
      ..writeln('ply')
      ..writeln('format binary_little_endian 1.0')
      ..writeln('comment Structura export')
      ..writeln('element vertex ${m.vertexCount}')
      ..writeln('property float x')
      ..writeln('property float y')
      ..writeln('property float z');
    if (hasColors) {
      header
        ..writeln('property uchar red')
        ..writeln('property uchar green')
        ..writeln('property uchar blue');
    }
    header
      ..writeln('element face ${m.triangleCount}')
      ..writeln('property list uchar uint vertex_indices')
      ..writeln('end_header');
    final headBytes = ascii.encode(header.toString());

    final vStride = hasColors ? 15 : 12; // 3 f32 (+3 u8)
    const fStride = 1 + 12; // count byte + 3 u32
    final body = Uint8List(m.vertexCount * vStride + m.triangleCount * fStride);
    final bd = ByteData.sublistView(body);
    var o = 0;
    for (var v = 0; v < m.vertexCount; v++) {
      bd.setFloat32(o, m.positions[v * 3], Endian.little);
      bd.setFloat32(o + 4, m.positions[v * 3 + 1], Endian.little);
      bd.setFloat32(o + 8, m.positions[v * 3 + 2], Endian.little);
      o += 12;
      if (hasColors) {
        bd.setUint8(o, m.colors[v * 4]);
        bd.setUint8(o + 1, m.colors[v * 4 + 1]);
        bd.setUint8(o + 2, m.colors[v * 4 + 2]);
        o += 3;
      }
    }
    for (var t = 0; t < m.indices.length; t += 3) {
      bd.setUint8(o, 3);
      bd.setUint32(o + 1, m.indices[t], Endian.little);
      bd.setUint32(o + 5, m.indices[t + 1], Endian.little);
      bd.setUint32(o + 9, m.indices[t + 2], Endian.little);
      o += 13;
    }
    return Uint8List.fromList([...headBytes, ...body]);
  }

  /// Binary PLY of a point cloud (positions + optional colour + confidence
  /// + the per-point arrays of a `fused-voxels` cloud). When [origin] is
  /// given, a second `comment` line states where the cloud comes from and
  /// whether it carries per-point confidence — PLY's only free-text slot,
  /// and the honest answer to "is this a LiDAR cloud?". Without an origin,
  /// without confidence and without the new arrays (old scans) the header
  /// is byte-identical to the historical one.
  ///
  /// Extra properties (CONTRACT v2 section 2, in the codec's section order
  /// after colour): `confidence` (PLY `float`, the raw 0..1 buffer — LAS
  /// and PTS carry the same values as intensity, so a cloud WITH per-point
  /// confidence gets the values here too, not just the comment line),
  /// `sample_count` (PLY `uint`, 4 bytes little-endian) and `classification`
  /// (PLY `uchar`). Each is appended to the vertex element only when the
  /// cloud carries it — carried meaning the buffer covers every point: a
  /// SHORTER one is treated as absent (the same degrade LAS and PTS
  /// apply) instead of throwing RangeError (colours are 4 bytes per
  /// point, confidence 1 float per point). It cannot come from a file or
  /// the channel
  /// (decodeCloud sizes every array at exactly the point count); only an
  /// in-process `copyWith(positions: …)` can produce the mismatch.
  /// Standard PLY readers ignore unknown properties;
  /// MeshLab/CloudCompare list them as custom vertex scalars (NOT MEASURED
  /// — third-party behaviour, taken from their documentation, not run
  /// here).
  static Uint8List encodePlyCloud(PointCloud c, {PointCloudOrigin? origin}) {
    final hasColors = c.colors.length >= c.count * 4;
    final hasConfidence = c.confidence.length >= c.count;
    final hasSamples = c.sampleCount != null;
    final hasClass = c.pointClass != null;
    final header = StringBuffer()
      ..writeln('ply')
      ..writeln('format binary_little_endian 1.0')
      ..writeln('comment Structura point cloud');
    if (origin != null) {
      header.writeln(
        'comment cloud origin: ${origin.wireName}; '
        'confidence: ${hasConfidence || origin == PointCloudOrigin.lastFrameDepth ? 'present' : 'none'}',
      );
    }
    header
      ..writeln('element vertex ${c.count}')
      ..writeln('property float x')
      ..writeln('property float y')
      ..writeln('property float z');
    if (hasColors) {
      header
        ..writeln('property uchar red')
        ..writeln('property uchar green')
        ..writeln('property uchar blue');
    }
    if (hasConfidence) {
      header.writeln('property float confidence');
    }
    if (hasSamples) {
      header.writeln('property uint sample_count');
    }
    if (hasClass) {
      header.writeln('property uchar classification');
    }
    header.writeln('end_header');
    final headBytes = ascii.encode(header.toString());
    final stride = 12 +
        (hasColors ? 3 : 0) +
        (hasConfidence ? 4 : 0) +
        (hasSamples ? 4 : 0) +
        (hasClass ? 1 : 0);
    final body = Uint8List(c.count * stride);
    final bd = ByteData.sublistView(body);
    var o = 0;
    for (var i = 0; i < c.count; i++) {
      bd.setFloat32(o, c.positions[i * 3], Endian.little);
      bd.setFloat32(o + 4, c.positions[i * 3 + 1], Endian.little);
      bd.setFloat32(o + 8, c.positions[i * 3 + 2], Endian.little);
      o += 12;
      if (hasColors) {
        bd.setUint8(o, c.colors[i * 4]);
        bd.setUint8(o + 1, c.colors[i * 4 + 1]);
        bd.setUint8(o + 2, c.colors[i * 4 + 2]);
        o += 3;
      }
      if (hasConfidence) {
        bd.setFloat32(o, c.confidence[i], Endian.little);
        o += 4;
      }
      if (hasSamples) {
        bd.setUint32(o, c.sampleCount![i], Endian.little);
        o += 4;
      }
      if (hasClass) {
        bd.setUint8(o, c.pointClass![i]);
        o += 1;
      }
    }
    return Uint8List.fromList([...headBytes, ...body]);
  }

  static String _f(num v) => v.toStringAsFixed(6);
}
