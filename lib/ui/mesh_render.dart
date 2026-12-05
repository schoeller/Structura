/// GPU-batched rasterization for the mesh viewer's painter.
///
/// The painter's algorithm ordering is unchanged — the CPU still projects every
/// vertex, computes per-triangle depth and sorts far → near — but the drawing
/// is no longer one `drawPath` per triangle. Each mode now issues (a handful
/// of) batched draws that the graphics processor rasterizes in one go:
///
/// - solid / heatmap → ONE `Canvas.drawVertices` (`VertexMode.triangles`,
///   per-vertex packed-ARGB colours = the flat lambert-shaded face colour);
/// - wireframe → ONE `Canvas.drawRawPoints` (`PointMode.lines`) with every
///   edge segment (a single-`Path` variant is measured against it in
///   test/mesh_render_bench_test.dart);
/// - points → `Canvas.drawRawPoints` (`PointMode.points`) batches, one per
///   quantised dot size / colour (1 call for uncoloured geometry).
///
/// Scratch buffers ([_scratch], [_pointBins]) are reused across frames and
/// grow geometrically, so orbiting a large mesh allocates ~nothing per frame.
///
/// The pre-GPU per-triangle painter is kept verbatim as
/// [paintTrianglesPerPathLegacy] — production code never calls it; it exists
/// so the benchmark (test/mesh_render_bench_test.dart) can compare honestly
/// and the correctness test (test/mesh_view_test.dart) can diff the two.
library;

import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:vector_math/vector_math_64.dart' as vm;

import '../model/scan.dart';
import 'camera_math.dart';

/// How the mesh is drawn in [MeshView].
enum ShadeMode { solid, wireframe, points, heatmap }

extension ShadeModeLabel on ShadeMode {
  String get label => switch (this) {
        ShadeMode.solid => 'Solid',
        ShadeMode.wireframe => 'Wire',
        ShadeMode.points => 'Points',
        ShadeMode.heatmap => 'Confidence',
      };
  IconData get icon => switch (this) {
        ShadeMode.solid => Icons.view_in_ar,
        ShadeMode.wireframe => Icons.grid_3x3,
        ShadeMode.points => Icons.grain,
        ShadeMode.heatmap => Icons.thermostat,
      };
}

const double _fovY = 45 * math.pi / 180;

/// Camera + headlight for one paint: everything the rasterizers need besides
/// the geometry itself. Built once per paint with the same FOV-fit orbit
/// camera the painter has always used, so framing and gestures are
/// pixel-identical to the pre-batch renderer.
class MeshFrame {
  const MeshFrame._(
    this.mvp,
    this.lightDir,
    this.width,
    this.height,
    this.panDx,
    this.panDy,
  );

  /// Model-view-projection matrix (column-major; see [vm.Matrix4.storage]).
  final vm.Matrix4 mvp;

  /// Direction from the model centre toward the camera (a headlight).
  final vm.Vector3 lightDir;

  /// Viewport size in pixels.
  final double width, height;

  /// Pan offset in pixels, baked into every projected position.
  final double panDx, panDy;

  /// Pixels per world metre at unit camera depth — dot sizing for points mode.
  double get pxPerWorldAtUnitDepth => (height * 0.5) / math.tan(_fovY / 2);

  /// Project a world point → screen (null when behind the camera). Same clip
  /// test and pixel formula the painter has always used; the batched loops
  /// inline the identical maths to stay allocation-free in their hot paths.
  Offset? project(vm.Vector3 p) {
    final st = mvp.storage;
    final cx = st[0] * p.x + st[4] * p.y + st[8] * p.z + st[12];
    final cy = st[1] * p.x + st[5] * p.y + st[9] * p.z + st[13];
    final cw = st[3] * p.x + st[7] * p.y + st[11] * p.z + st[15];
    if (cw <= 1e-6) return null;
    return Offset(
      (cx / cw * 0.5 + 0.5) * width + panDx,
      (1 - (cy / cw * 0.5 + 0.5)) * height + panDy,
    );
  }

  /// Resolve the camera from the scene's bounding box — identical orbit,
  /// FOV-fit framing and headlight as the painter this replaced.
  factory MeshFrame.build({
    required vm.Vector3 boundsMin,
    required vm.Vector3 boundsMax,
    required Size size,
    required double yaw,
    required double pitch,
    required double distance,
    required vm.Vector2 pan,
  }) {
    final center = (boundsMin + boundsMax) * 0.5;
    final radius = math.max(1e-3, (boundsMax - boundsMin).length * 0.5);
    final aspect = size.width / math.max(1, size.height);
    final fitDist = CameraMath.fitDistance(radius, _fovY, aspect);
    final camDist = fitDist / distance.clamp(0.3, 6.0);
    final eye = center +
        vm.Vector3(
          math.cos(pitch) * math.sin(yaw),
          math.sin(pitch),
          math.cos(pitch) * math.cos(yaw),
        ) *
            camDist;
    final view = CameraMath.lookAt(eye, center, vm.Vector3(0, 1, 0));
    final proj =
        CameraMath.perspective(_fovY, aspect, camDist * 0.01, camDist * 4 + radius * 4);
    // vector_math 2.2.0 declares operator*/transform as returning dynamic —
    // cast at the boundary so types flow through the rest of the renderer.
    final mvp = (proj * view) as vm.Matrix4;
    final lightDir = (center - eye).normalized();
    return MeshFrame._(
      mvp,
      lightDir,
      size.width,
      size.height,
      pan.x * size.width * 0.25,
      pan.y * size.height * 0.25,
    );
  }
}

/// Scratch buffers reused across paints (grown geometrically, never shrunk).
/// Painting is synchronous on the UI thread, so one process-wide set is safe.
final class _Scratch {
  Float64List px = Float64List(0); // screen x per mesh vertex
  Float64List py = Float64List(0); // screen y per mesh vertex
  Float64List pw = Float64List(0); // clip w per mesh vertex (valid: > 1e-6)
  Float64List pz = Float64List(0); // z/w depth per mesh vertex (0 when |w| ~ 0)
  Float32List depth = Float32List(0); // per-triangle sort key
  Int32List order = Int32List(0); // triangle indices, far → near
  Float32List triPos = Float32List(0); // shaded triangles: 2 floats/vertex
  Int32List triCol = Int32List(0); // shaded triangles: 1 packed ARGB/vertex
  Float32List wirePos = Float32List(0); // wireframe: 12 floats/triangle
}

final _Scratch _scratch = _Scratch();

Float32List _growF32(Float32List old, int needed) {
  if (old.length >= needed) return old;
  return Float32List(math.max(needed, old.length * 2));
}

Int32List _growI32(Int32List old, int needed) {
  if (old.length >= needed) return old;
  return Int32List(math.max(needed, old.length * 2));
}

/// The vertex batch one paint hands to the GPU. [positions] and [colors] are
/// views into the frame-reused scratch buffers — valid until the next
/// `prepareTriangles` call on the same thread.
class BatchedMesh {
  const BatchedMesh(this.positions, this.colors, this.triangleCount);

  /// 2 floats per vertex (screen x, y), 3 vertices per triangle. For
  /// wireframe this holds the segment endpoint pairs instead (12 floats per
  /// triangle: a→b, b→c, c→a).
  final Float32List positions;

  /// 1 packed ARGB int per vertex — flat shaded, so all 3 corners of a
  /// triangle share the face colour — or null for wireframe.
  final Int32List? colors;

  /// Triangles actually emitted (after behind-camera and back-face culls).
  final int triangleCount;

  int get vertexCount => triangleCount * 3;
}

/// The batched rasterizers: one GPU call per mode.
abstract final class MeshRender {
  static final Paint _fillPaint = Paint()..style = PaintingStyle.fill;
  static final Paint _wireStroke = Paint()
    ..style = PaintingStyle.stroke
    ..strokeWidth = 0.6
    ..color = const Color(0xFF4CC2FF).withOpacity(0.55);
  static final _PointBins _pointBins = _PointBins();
  static final Float64List _pointOut = Float64List(3); // sx, sy, clipW

  /// Heatmap base colour for a scan (mesh vertices don't map 1:1 to cloud
  /// confidence; approximated with a mid value — tracked in ROADMAP).
  static int heatBaseArgb(Scan scan) {
    final cloud = scan.pointCloud;
    if (cloud == null || cloud.confidence.isEmpty) return 0xFF888888;
    return 0xFF33CC88;
  }

  /// Draw the mesh's triangles with ONE batched call — `drawVertices` for
  /// solid/heatmap, `drawRawPoints(PointMode.lines)` for wireframe. Depth
  /// sorting still happens on the CPU (painter's algorithm, same order as
  /// before); only the rasterization moved to the GPU. Returns the batch.
  static BatchedMesh paintTriangles(
    Canvas canvas,
    MeshData mesh,
    MeshFrame frame, {
    required ShadeMode mode,
    Scan? scan,
  }) {
    final batch = prepareTriangles(mesh, frame, mode: mode, scan: scan);
    if (mode == ShadeMode.wireframe) {
      canvas.drawRawPoints(ui.PointMode.lines, batch.positions, _wireStroke);
    } else {
      canvas.drawVertices(
        ui.Vertices.raw(
          ui.VertexMode.triangles,
          batch.positions,
          colors: batch.colors,
        ),
        ui.BlendMode.srcOver,
        _fillPaint,
      );
    }
    return batch;
  }

  /// Project + depth-sort + cull + shade the mesh into one vertex batch
  /// without drawing. Exposed so tests can assert exactly what reaches the
  /// GPU call (test/mesh_render_bench_test.dart counts it against the mesh).
  static BatchedMesh prepareTriangles(
    MeshData mesh,
    MeshFrame frame, {
    required ShadeMode mode,
    Scan? scan,
  }) {
    if (mode == ShadeMode.wireframe) return _prepareWire(mesh, frame);
    return _prepareShaded(
      mesh,
      frame,
      heat: mode == ShadeMode.heatmap,
      heatBaseArgb: scan == null ? 0xFF33CC88 : heatBaseArgb(scan),
    );
  }

  /// Points mode / the large-mesh fallback. A non-empty mesh wins over the
  /// cloud: the mesh's own vertices are the cleaned surface the user will
  /// export, the cloud renders only for cloud-only scans (same rule as
  /// before the batch). Dots keep their world-size depth behaviour via
  /// quantised sizes (≤ 13 bins → ≤ 13 draw calls; ≤ 0.15 px off the old
  /// continuous radius) and quantised colours (5 bits/channel).
  static void paintPoints(
    Canvas canvas, {
    required MeshData mesh,
    PointCloud? cloud,
    required MeshFrame frame,
  }) {
    _pointBins.begin();
    if (cloud != null && !cloud.isEmpty && mesh.isEmpty) {
      final hasColor = cloud.colors.isNotEmpty;
      final pos = cloud.positions;
      final col = cloud.colors;
      for (var i = 0; i < cloud.count; i++) {
        if (!_projectPointTo(pos[i * 3], pos[i * 3 + 1], pos[i * 3 + 2], frame)) {
          continue;
        }
        // Constant world-size dots: closer points render larger, so the cloud
        // keeps its shape instead of turning into a uniform pixel smear.
        final radius =
            (0.014 * frame.pxPerWorldAtUnitDepth / _pointOut[2]).clamp(0.9, 4.5);
        final sizeBin = (radius / 0.3).round().clamp(3, 15);
        final colourKey = hasColor
            ? _colourKey(col[i * 4], col[i * 4 + 1], col[i * 4 + 2])
            : -1; // → 0xFF4CC2FF
        _pointBins.add(((colourKey + 2) << 4) | sizeBin, _pointOut[0], _pointOut[1]);
      }
      _pointBins.flush(canvas, _drawCloudDots);
      return;
    }
    final hasColor = mesh.hasColors;
    final pos = mesh.positions;
    final col = mesh.colors;
    for (var v = 0; v < mesh.vertexCount; v++) {
      if (!_projectPointTo(pos[v * 3], pos[v * 3 + 1], pos[v * 3 + 2], frame)) {
        continue;
      }
      final colourKey = hasColor
          ? _colourKey(col[v * 4], col[v * 4 + 1], col[v * 4 + 2])
          : -2; // → 0xFF8FB7CC
      _pointBins.add(
        ((colourKey + 2) << 4) | _meshDotSizeBin,
        _pointOut[0],
        _pointOut[1],
      );
    }
    _pointBins.flush(canvas, _drawMeshDots);
  }

  /// Mesh-vertex dots are a constant 1.0 px radius, encoded as a size bin the
  /// flush ignores (strokeWidth is fixed at 2.0).
  static const int _meshDotSizeBin = 3;

  static void _drawCloudDots(Canvas canvas, int key, Float32List points) {
    final paint = Paint()
      ..strokeWidth = (key & 15) * 0.6 // size bin × 0.3 px radius × 2
      ..strokeCap = StrokeCap.round
      ..color = _colourFromKey(key, const Color(0xFF4CC2FF));
    canvas.drawRawPoints(ui.PointMode.points, points, paint);
  }

  static void _drawMeshDots(Canvas canvas, int key, Float32List points) {
    final paint = Paint()
      ..strokeWidth = 2.0
      ..strokeCap = StrokeCap.round
      ..color = _colourFromKey(key, const Color(0xFF8FB7CC));
    canvas.drawRawPoints(ui.PointMode.points, points, paint);
  }

  /// Quantise an 8-bit colour to 5 bits/channel and pack it (round to
  /// nearest) so coloured points batch into a bounded number of draws.
  static int _colourKey(int r, int g, int b) =>
      (math.min(31, (r + 4) >> 3) << 10) |
      (math.min(31, (g + 4) >> 3) << 5) |
      math.min(31, (b + 4) >> 3);

  static Color _colourFromKey(int key, Color fallback) {
    final q = (key >> 4) - 2;
    if (q < 0) return fallback;
    return Color.fromARGB(
      255,
      math.min(255, (((q >> 10) & 31) << 3) + 4),
      math.min(255, (((q >> 5) & 31) << 3) + 4),
      math.min(255, ((q & 31) << 3) + 4),
    );
  }

  /// Allocation-free world → screen projection into [_pointOut]; false when
  /// behind the camera (same clip test as [MeshFrame.project]).
  static bool _projectPointTo(double x, double y, double z, MeshFrame frame) {
    final st = frame.mvp.storage;
    final cx = st[0] * x + st[4] * y + st[8] * z + st[12];
    final cy = st[1] * x + st[5] * y + st[9] * z + st[13];
    final cw = st[3] * x + st[7] * y + st[11] * z + st[15];
    if (cw <= 1e-6) return false;
    _pointOut[0] = (cx / cw * 0.5 + 0.5) * frame.width + frame.panDx;
    _pointOut[1] = (1 - (cy / cw * 0.5 + 0.5)) * frame.height + frame.panDy;
    _pointOut[2] = cw;
    return true;
  }

  // ── preparation: project → depth sort → cull → shade, into scratch ────────

  /// Project every mesh vertex ONCE per paint (the old painter re-projected
  /// each triangle's corners — same numbers, up to 3× the transforms).
  static void _projectVertices(MeshData mesh, MeshFrame frame) {
    final s = _scratch;
    final n = mesh.vertexCount;
    if (s.px.length < n) {
      s.px = Float64List(math.max(n, s.px.length * 2));
      s.py = Float64List(math.max(n, s.py.length * 2));
      s.pw = Float64List(math.max(n, s.pw.length * 2));
      s.pz = Float64List(math.max(n, s.pz.length * 2));
    }
    final st = frame.mvp.storage;
    final m0 = st[0], m4 = st[4], m8 = st[8], m12 = st[12];
    final m1 = st[1], m5 = st[5], m9 = st[9], m13 = st[13];
    final m2 = st[2], m6 = st[6], m10 = st[10], m14 = st[14];
    final m3 = st[3], m7 = st[7], m11 = st[11], m15 = st[15];
    final pos = mesh.positions;
    final px = s.px, py = s.py, pw = s.pw, pz = s.pz;
    final w = frame.width, h = frame.height, pdx = frame.panDx, pdy = frame.panDy;
    for (var v = 0, j = 0; v < n; v++, j += 3) {
      final x = pos[j], y = pos[j + 1], z = pos[j + 2];
      final cx = m0 * x + m4 * y + m8 * z + m12; // row 0 · (x, y, z, 1)
      final cy = m1 * x + m5 * y + m9 * z + m13;
      final cz = m2 * x + m6 * y + m10 * z + m14;
      final cw = m3 * x + m7 * y + m11 * z + m15;
      if (cw > 1e-6) {
        px[v] = (cx / cw * 0.5 + 0.5) * w + pdx;
        py[v] = (1 - (cy / cw * 0.5 + 0.5)) * h + pdy;
      }
      pw[v] = cw;
      pz[v] = cw.abs() < 1e-6 ? 0 : cz / cw;
    }
  }

  /// Per-triangle mean vertex depth, sorted far → near (painter's algorithm —
  /// the exact comparator and Float32 keys the old painter used, so the
  /// permutation is identical).
  static Int32List _sortedOrder(MeshData mesh) {
    final s = _scratch;
    final count = mesh.triangleCount;
    if (s.depth.length < count) {
      s.depth = _growF32(s.depth, count);
    }
    if (s.order.length < count) {
      s.order = _growI32(s.order, count);
    }
    final idx = mesh.indices;
    final pz = s.pz;
    final depth = s.depth;
    final order = s.order;
    for (var t = 0, j = 0; t < count; t++, j += 3) {
      depth[t] = (pz[idx[j]] + pz[idx[j + 1]] + pz[idx[j + 2]]) / 3;
    }
    for (var t = 0; t < count; t++) {
      order[t] = t;
    }
    // Sort ONLY the live prefix: the scratch buffer keeps its capacity from
    // the largest mesh painted so far, and entries past `count` still hold
    // triangle indices of that earlier mesh. Sorting the whole buffer would
    // pull those stale indices into the first `count` slots and read past
    // the current index buffer (RangeError when a smaller scan is painted
    // after a larger one in the same process).
    final live = Int32List.sublistView(order, 0, count);
    live.sort((a, b) => depth[b].compareTo(depth[a])); // far → near
    return order;
  }

  static BatchedMesh _prepareShaded(
    MeshData mesh,
    MeshFrame frame, {
    required bool heat,
    required int heatBaseArgb,
  }) {
    _projectVertices(mesh, frame);
    final order = _sortedOrder(mesh);
    final s = _scratch;
    final count = mesh.triangleCount;
    if (s.triPos.length < count * 6) {
      s.triPos = _growF32(s.triPos, count * 6);
    }
    if (s.triCol.length < count * 3) {
      s.triCol = _growI32(s.triCol, count * 3);
    }
    final idx = mesh.indices;
    final pos = mesh.positions;
    final px = s.px, py = s.py, pw = s.pw;
    final triPos = s.triPos, triCol = s.triCol;
    final light = frame.lightDir;
    final ldx = light.x, ldy = light.y, ldz = light.z;
    final hasCol = mesh.hasColors;
    final col = mesh.colors;
    final heatR = (heatBaseArgb >> 16) & 0xFF;
    final heatG = (heatBaseArgb >> 8) & 0xFF;
    final heatB = heatBaseArgb & 0xFF;
    var vi = 0, ci = 0, emitted = 0;
    for (var oi = 0; oi < count; oi++) {
      final t = order[oi];
      final j = t * 3;
      final ia = idx[j], ib = idx[j + 1], ic = idx[j + 2];
      if (pw[ia] <= 1e-6 || pw[ib] <= 1e-6 || pw[ic] <= 1e-6) continue;
      final ax = px[ia], ay = py[ia];
      final bx = px[ib], by = py[ib];
      final cx = px[ic], cy = py[ic];
      // back-face cull in screen space (signed area)
      final area = (bx - ax) * (cy - ay) - (cx - ax) * (by - ay);
      if (area <= 0) continue;

      // face normal (world) → lambert with the headlight
      final k = ia * 3, l = ib * 3, m = ic * 3;
      final wax = pos[k], way = pos[k + 1], waz = pos[k + 2];
      final d1x = pos[l] - wax, d1y = pos[l + 1] - way, d1z = pos[l + 2] - waz;
      final d2x = pos[m] - wax, d2y = pos[m + 1] - way, d2z = pos[m + 2] - waz;
      final nx = d1y * d2z - d1z * d2y;
      final ny = d1z * d2x - d1x * d2z;
      final nz = d1x * d2y - d1y * d2x;
      final nl = math.sqrt(nx * nx + ny * ny + nz * nz);
      final lambert = nl < 1e-9
          ? 0.5
          : (0.35 + 0.65 * ((nx * ldx + ny * ldy + nz * ldz) / nl).abs());

      final int baseR;
      final int baseG;
      final int baseB;
      if (heat) {
        baseR = heatR;
        baseG = heatG;
        baseB = heatB;
      } else if (hasCol) {
        baseR = (col[ia * 4] + col[ib * 4] + col[ic * 4]) ~/ 3;
        baseG = (col[ia * 4 + 1] + col[ib * 4 + 1] + col[ic * 4 + 1]) ~/ 3;
        baseB = (col[ia * 4 + 2] + col[ib * 4 + 2] + col[ic * 4 + 2]) ~/ 3;
      } else {
        baseR = 0xBF; // Color(0xFFBFC7D2)
        baseG = 0xC7;
        baseB = 0xD2;
      }
      final shaded = 0xFF000000 |
          ((baseR * lambert).clamp(0, 255).toInt() << 16) |
          ((baseG * lambert).clamp(0, 255).toInt() << 8) |
          (baseB * lambert).clamp(0, 255).toInt();

      triPos[vi++] = ax;
      triPos[vi++] = ay;
      triPos[vi++] = bx;
      triPos[vi++] = by;
      triPos[vi++] = cx;
      triPos[vi++] = cy;
      triCol[ci++] = shaded;
      triCol[ci++] = shaded;
      triCol[ci++] = shaded;
      emitted++;
    }
    return BatchedMesh(
      Float32List.sublistView(s.triPos, 0, emitted * 6),
      Int32List.sublistView(s.triCol, 0, emitted * 3),
      emitted,
    );
  }

  static BatchedMesh _prepareWire(MeshData mesh, MeshFrame frame) {
    _projectVertices(mesh, frame);
    final order = _sortedOrder(mesh);
    final s = _scratch;
    final count = mesh.triangleCount;
    if (s.wirePos.length < count * 12) {
      s.wirePos = _growF32(s.wirePos, count * 12);
    }
    final idx = mesh.indices;
    final px = s.px, py = s.py, pw = s.pw;
    final wirePos = s.wirePos;
    var vi = 0, emitted = 0;
    for (var oi = 0; oi < count; oi++) {
      final t = order[oi];
      final j = t * 3;
      final ia = idx[j], ib = idx[j + 1], ic = idx[j + 2];
      if (pw[ia] <= 1e-6 || pw[ib] <= 1e-6 || pw[ic] <= 1e-6) continue;
      final ax = px[ia], ay = py[ia];
      final bx = px[ib], by = py[ib];
      final cx = px[ic], cy = py[ic];
      final area = (bx - ax) * (cy - ay) - (cx - ax) * (by - ay);
      if (area <= 0) continue;
      // segments a→b, b→c, c→a as endpoint pairs for PointMode.lines
      wirePos[vi++] = ax;
      wirePos[vi++] = ay;
      wirePos[vi++] = bx;
      wirePos[vi++] = by;
      wirePos[vi++] = bx;
      wirePos[vi++] = by;
      wirePos[vi++] = cx;
      wirePos[vi++] = cy;
      wirePos[vi++] = cx;
      wirePos[vi++] = cy;
      wirePos[vi++] = ax;
      wirePos[vi++] = ay;
      emitted++;
    }
    return BatchedMesh(
      Float32List.sublistView(s.wirePos, 0, emitted * 12),
      null,
      emitted,
    );
  }
}

/// Wireframe alternative: ONE [Path] holding every edge segment, drawn with a
/// single `drawPath`. Measured against the shipped
/// `drawRawPoints(PointMode.lines)` variant in
/// test/mesh_render_bench_test.dart (best of 3, 1200² host rasterizer):
/// lines won at both sizes — 12.3 ms vs 19.5 ms @60k tris, 44.3 ms vs 64.0 ms
/// @200k tris — so the points batch is what production uses; this variant is
/// kept for the benchmark comparison only.
@visibleForTesting
void paintWireframeSinglePath(Canvas canvas, MeshData mesh, MeshFrame frame) {
  final batch = MeshRender.prepareTriangles(
    mesh,
    frame,
    mode: ShadeMode.wireframe,
  );
  final pts = batch.positions;
  final path = Path();
  for (var i = 0; i < pts.length; i += 12) {
    path.moveTo(pts[i], pts[i + 1]);
    path.lineTo(pts[i + 2], pts[i + 3]);
    path.lineTo(pts[i + 6], pts[i + 7]);
    path.close();
  }
  canvas.drawPath(path, MeshRender._wireStroke);
}

/// The pre-GPU rasterizer, verbatim from `_MeshPainter._paintTriangles`
/// (mesh_view.dart before the drawVertices batch): per-corner projection with
/// per-call Vector4/Offset/Path allocation and one `drawPath` per triangle.
/// Production code never calls this — the benchmark and the correctness test
/// do, so the old-vs-new comparison stays honest.
@visibleForTesting
void paintTrianglesPerPathLegacy(
  Canvas canvas,
  MeshData mesh,
  MeshFrame frame, {
  required bool wire,
  required bool heat,
  required int heatBaseArgb,
}) {
  // Build per-triangle records with a depth key, then sort back-to-front.
  final count = mesh.triangleCount;
  final order = List<int>.generate(count, (i) => i);
  final depth = Float32List(count);

  vm.Vector3 vert(int i) => vm.Vector3(
      mesh.positions[i * 3],
      mesh.positions[i * 3 + 1],
      mesh.positions[i * 3 + 2],
  );

  double vertZ(int i) {
    final v = frame.mvp
        .transform(
          vm.Vector4(
            mesh.positions[i * 3],
            mesh.positions[i * 3 + 1],
            mesh.positions[i * 3 + 2],
            1,
          ),
        )
        as vm.Vector4;
    return v.w.abs() < 1e-6 ? 0 : v.z / v.w;
  }

  for (var t = 0; t < count; t++) {
    final ia = mesh.indices[t * 3],
        ib = mesh.indices[t * 3 + 1],
        ic = mesh.indices[t * 3 + 2];
    final az = vertZ(ia);
    final bz = vertZ(ib);
    final cz = vertZ(ic);
    depth[t] = (az + bz + cz) / 3;
  }
  order.sort((a, b) => depth[b].compareTo(depth[a])); // far → near

  final fill = Paint()..style = PaintingStyle.fill;
  final stroke = MeshRender._wireStroke;

  Offset? project(vm.Vector3 p) {
    final clip = frame.mvp
        .transform(vm.Vector4(p.x, p.y, p.z, 1))
        as vm.Vector4;
    if (clip.w <= 1e-6) return null;
    final sx = (clip.x / clip.w * 0.5 + 0.5) * frame.width + frame.panDx;
    final sy = (1 - (clip.y / clip.w * 0.5 + 0.5)) * frame.height + frame.panDy;
    return Offset(sx, sy);
  }

  for (final t in order) {
    final ia = mesh.indices[t * 3],
        ib = mesh.indices[t * 3 + 1],
        ic = mesh.indices[t * 3 + 2];
    final pa = vert(ia), pb = vert(ib), pc = vert(ic);
    final sa = project(pa);
    final sb = project(pb);
    final sc = project(pc);
    if (sa == null || sb == null || sc == null) continue;

    // back-face cull in screen space (signed area)
    final area = (sb.dx - sa.dx) * (sc.dy - sa.dy) -
        (sc.dx - sa.dx) * (sb.dy - sa.dy);
    if (area <= 0) continue;

    final path = Path()
      ..moveTo(sa.dx, sa.dy)
      ..lineTo(sb.dx, sb.dy)
      ..lineTo(sc.dx, sc.dy)
      ..close();

    if (wire) {
      canvas.drawPath(path, stroke);
      continue;
    }

    // face normal (world) → lambert with the headlight
    final n = (pb - pa).cross(pc - pa);
    final nl = n.length;
    final lambert = nl < 1e-9 ? 0.5 : (0.35 + 0.65 * (n.dot(frame.lightDir) / nl).abs());

    final int baseR;
    final int baseG;
    final int baseB;
    if (heat) {
      baseR = (heatBaseArgb >> 16) & 0xFF;
      baseG = (heatBaseArgb >> 8) & 0xFF;
      baseB = heatBaseArgb & 0xFF;
    } else if (mesh.hasColors) {
      baseR = (mesh.colors[ia * 4] + mesh.colors[ib * 4] + mesh.colors[ic * 4]) ~/ 3;
      baseG = (mesh.colors[ia * 4 + 1] + mesh.colors[ib * 4 + 1] + mesh.colors[ic * 4 + 1]) ~/ 3;
      baseB = (mesh.colors[ia * 4 + 2] + mesh.colors[ib * 4 + 2] + mesh.colors[ic * 4 + 2]) ~/ 3;
    } else {
      baseR = 0xBF; // Color(0xFFBFC7D2)
      baseG = 0xC7;
      baseB = 0xD2;
    }
    fill.color = Color.fromARGB(
      255,
      (baseR * lambert).clamp(0, 255).toInt(),
      (baseG * lambert).clamp(0, 255).toInt(),
      (baseB * lambert).clamp(0, 255).toInt(),
    );
    canvas.drawPath(path, fill);
  }
}

/// Reusable growable float buffers for the batched point dots (one per size /
/// colour bin), pooled across paints.
final class _GrowF32 {
  Float32List _data = Float32List(0);
  int used = 0;

  void add(double x, double y) {
    if (used + 2 > _data.length) {
      var cap = math.max(used + 2, _data.length * 2);
      if (cap < 256) cap = 256;
      final next = Float32List(cap);
      next.setRange(0, used, _data);
      _data = next;
    }
    _data[used++] = x;
    _data[used++] = y;
  }

  Float32List view() => Float32List.sublistView(_data, 0, used);
}

/// Batches batched point-dot positions by quantised size/colour key, so
/// points mode draws one `drawRawPoints` per bin instead of one `drawCircle`
/// per point.
final class _PointBins {
  final Map<int, _GrowF32> _active = {};
  final List<_GrowF32> _pool = [];

  /// Return every bin's buffer to the pool (contents discarded).
  void begin() {
    _active.forEach((_, bin) => _pool.add(bin));
    _active.clear();
  }

  void add(int key, double x, double y) {
    var bin = _active[key];
    if (bin == null) {
      bin = _pool.isNotEmpty ? _pool.removeLast() : _GrowF32();
      bin.used = 0;
      _active[key] = bin;
    }
    bin.add(x, y);
  }

  void flush(
    Canvas canvas,
    void Function(Canvas canvas, int key, Float32List points) draw,
  ) {
    _active.forEach((key, bin) {
      if (bin.used > 0) draw(canvas, key, bin.view());
    });
    begin();
  }
}
