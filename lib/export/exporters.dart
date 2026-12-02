import 'dart:convert';
import 'dart:typed_data';

import '../model/scan.dart';
import 'package:vector_math/vector_math_64.dart' as vm;

/// The formats Structura can write. USDZ is produced natively (Apple's tooling)
/// and lives in the platform plugin; the rest are pure-Dart encoders here so both
/// platforms export identically.
enum ExportFormat { obj, gltf, glb, ply, stl, usdz, dxf, las, ifc, e57 }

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
        ExportFormat.ifc => 'IFC 4x3 planes (.ifc)',
        ExportFormat.e57 => 'E57 point cloud (.e57)',
      };

  /// Whether this exporter runs in Dart (vs. requiring the native plugin, USDZ).
  bool get isDart => this != ExportFormat.usdz;
}

/// Pure-Dart mesh/cloud encoders. Each returns bytes ready to write to a file.
class MeshExporters {
  /// Minimal DXF (R12 ASCII) for the structural planes. Per plane:
  ///   • the real boundary outline as a closed POLYLINE (world coords), when
  ///     the capture recorded polygon vertices (§6.4) — layer STRUCTURAOutline;
  ///   • the extent rectangle as a 3DFACE — layer STRUCTURA (always present,
  ///     so older scans without outlines still import as solid faces).
  /// Imports into AutoCAD/FreeCAD/QCAD and most CAD tools.
  static String encodeDxfPlanes(List<ScanPlaneInfo> planes) {
    final b = StringBuffer();
    b.writeln('0\nSECTION\n2\nENTITIES');
    for (final p in planes) {
      // The measured outline (§6.4): closed polyline through the world-space
      // boundary vertices. R12-safe POLYLINE/VERTEX/SEQEND; flag 70=1 closes it.
      if (p.polygon.length >= 9) {
        b.writeln('0\nPOLYLINE\n8\nSTRUCTURAOutline\n66\n1\n70\n1');
        for (var i = 0; i + 2 < p.polygon.length; i += 3) {
          b.writeln('0\nVERTEX\n8\nSTRUCTURAOutline');
          b.write('10\n${p.polygon[i].toStringAsFixed(4)}\n'
              '20\n${p.polygon[i + 1].toStringAsFixed(4)}\n'
              '30\n${p.polygon[i + 2].toStringAsFixed(4)}\n');
        }
        b.writeln('0\nSEQEND');
      }
      // build the plane's tangent frame from its normal
      final nrm = vm.Vector3(p.nx, p.ny, p.nz).normalized();
      var t = vm.Vector3(0, 1, 0).cross(nrm);
      if (t.length < 1e-6) t = vm.Vector3(1, 0, 0).cross(nrm);
      t = t.normalized();
      final bz = nrm.cross(t).normalized();
      final c = vm.Vector3(p.cx, p.cy, p.cz);
      final hx = p.extentX / 2, hz = p.extentZ / 2;
      final c1 = c - t * hx - bz * hz;
      final c2 = c + t * hx - bz * hz;
      final c3 = c + t * hx + bz * hz;
      final c4 = c - t * hx + bz * hz;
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
        final l = 1.0 / _sqrt(len);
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

  /// Binary PLY of a point cloud (positions + optional color).
  static Uint8List encodePlyCloud(PointCloud c) {
    final hasColors = c.colors.isNotEmpty;
    final header = StringBuffer()
      ..writeln('ply')
      ..writeln('format binary_little_endian 1.0')
      ..writeln('comment Structura point cloud')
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
    header.writeln('end_header');
    final headBytes = ascii.encode(header.toString());
    final stride = hasColors ? 15 : 12;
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
    }
    return Uint8List.fromList([...headBytes, ...body]);
  }

  static double _sqrt(double x) => x <= 0 ? 0 : _newtonSqrt(x);
  static double _newtonSqrt(double x) {
    var g = x;
    for (var i = 0; i < 20; i++) {
      g = 0.5 * (g + x / g);
    }
    return g;
  }

  static String _f(num v) => v.toStringAsFixed(6);
}
