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

/// An interactive, dependency-light 3D view of a scan.
///
/// This is a **software renderer** (CustomPainter): it projects the mesh through
/// an orbit camera, depth-sorts the triangles (painter's algorithm), and shades
/// them with a simple headlight lambert. No GL plugin, no platform texture — so
/// it runs identically on iOS + Android + the simulator, and a
/// `RepaintBoundary → toImage` gives us the Photos render for free.
///
/// It's tuned for the scan sizes people actually export (after Optimize, tens of
/// thousands of triangles). Above [maxTrianglesForSolid] it auto-drops to points
/// so the UI stays responsive; the real export is unaffected.
class MeshView extends StatefulWidget {
  const MeshView({
    super.key,
    required this.scan,
    this.mode = ShadeMode.solid,
    this.background = const Color(0xFF0A0C10),
    this.measureMode = false,
    this.onMeasured,
  });

  final Scan scan;
  final ShadeMode mode;
  final Color background;

  /// When true, taps select the nearest geometry point and the distance
  /// between the last two selected points is drawn and reported.
  final bool measureMode;

  /// Called when a measurement completes (second point picked), with the
  /// world-space distance in metres. The viewer uses it for reference-distance
  /// scale calibration (§6.3).
  final void Function(double distanceMeters)? onMeasured;

  /// Above this, solid/wire fall back to point rendering for responsiveness.
  static const int maxTrianglesForSolid = 60000;

  @override
  State<MeshView> createState() => _MeshViewState();
}

class _MeshViewState extends State<MeshView> {
  // orbit camera state (held; no snap-back)
  double _yaw = 0.6;
  double _pitch = 0.5;
  // Zoom factor around a FOV-fit framing: 1.0 = the whole model just fits;
  // <1 zooms out, >1 zooms in. (Not a raw distance — the painter converts it to
  // a camera distance that always frames the bounding sphere.)
  double _distance = 1.0;
  vm.Vector2 _pan = vm.Vector2.zero();

  // measurement state: up to two picked 3D points (world space)
  final List<vm.Vector3> _measurePoints = [];

  /// Outlier-resistant framing bounds for cloud-only scans: raw min/max lets a
  /// few far noise points inflate the bounding sphere, which pushes the camera
  /// far away (tiny, distorted, gesture-dead view). Percentile bounds fix that.
  (vm.Vector3, vm.Vector3)? _robustBounds;

  /// Pick the geometry point nearest to a tap (screen radius 28px), preferring
  /// the closest to the camera among candidates. Uses the same camera maths as
  /// the painter via [_ViewCamera].
  void _pickMeasurePoint(Offset tap) {
    if (_canvasSize == null) return;
    final cam = _ViewCamera.build(
      scan: widget.scan,
      frameBounds: _robustBounds,
      yaw: _yaw,
      pitch: _pitch,
      distance: _distance,
      size: _canvasSize!,
      pan: _pan,
    );
    final candidates = <vm.Vector3>[];
    final cloud = widget.scan.pointCloud;
    if (cloud != null && !cloud.isEmpty) {
      for (var i = 0; i < cloud.count; i++) {
        candidates.add(vm.Vector3(cloud.positions[i * 3],
            cloud.positions[i * 3 + 1], cloud.positions[i * 3 + 2]));
      }
    } else {
      final m = widget.scan.mesh;
      for (var v = 0; v < m.vertexCount; v++) {
        candidates.add(vm.Vector3(m.positions[v * 3],
            m.positions[v * 3 + 1], m.positions[v * 3 + 2]));
      }
    }
    vm.Vector3? best;
    var bestScreenDist = 28.0;
    var bestDepth = double.infinity;
    for (final p in candidates) {
      final s = cam.project(p);
      if (s == null) continue;
      final d = (s - tap).distance;
      if (d < bestScreenDist ||
          (d < bestScreenDist + 6 && cam.depth(p) < bestDepth)) {
        bestScreenDist = math.min(d, bestScreenDist);
        bestDepth = cam.depth(p);
        best = p;
      }
    }
    if (best == null) return;
    final picked = best; // promote out of the nullable var for the closure
    late final List<vm.Vector3> points;
    setState(() {
      if (_measurePoints.length >= 2) _measurePoints.clear();
      _measurePoints.add(picked);
      points = List.of(_measurePoints);
    });
    // Measurement complete: hand the distance to the host (the viewer uses it
    // for reference-distance scale calibration).
    if (points.length == 2) {
      widget.onMeasured?.call((points[1] - points[0]).length);
    }
  }

  Size? _canvasSize;

  // gesture bookkeeping
  double _startYaw = 0, _startPitch = 0, _startDist = 0;
  vm.Vector2 _startPan = vm.Vector2.zero();
  Offset _lastFocal = Offset.zero;

  @override
  void initState() {
    super.initState();
    _computeFrameBounds();
  }

  @override
  void didUpdateWidget(covariant MeshView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.scan != widget.scan) {
      _computeFrameBounds();
      _measurePoints.clear();
    }
    if (oldWidget.measureMode && !widget.measureMode) {
      _measurePoints.clear();
    }
  }

  /// 2nd–98th percentile bounds per axis (falls back to min/max on small
  /// clouds). Computed once per scan, not per paint — sorting in a painter
  /// would jank every gesture frame.
  void _computeFrameBounds() {
    final cloud = widget.scan.pointCloud;
    if (!widget.scan.mesh.isEmpty || cloud == null || cloud.count < 50) {
      _robustBounds = null;
      return;
    }
    double pct(int offset, bool max) {
      final values = List<double>.generate(
          cloud.count, (i) => cloud.positions[i * 3 + offset]);
      values.sort();
      return max
          ? values[(values.length * 0.98).ceil().clamp(1, values.length) - 1]
          : values[(values.length * 0.02).floor().clamp(0, values.length - 1)];
    }

    _robustBounds = (
      vm.Vector3(pct(0, false), pct(1, false), pct(2, false)),
      vm.Vector3(pct(0, true), pct(1, true), pct(2, true)),
    );
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        _canvasSize = constraints.biggest;
        return GestureDetector(
          onTapUp: widget.measureMode
              ? (d) => _pickMeasurePoint(d.localPosition)
              : null,
          onScaleStart: (d) {
            _startYaw = _yaw;
            _startPitch = _pitch;
            _startDist = _distance;
            _startPan = _pan.clone();
            _lastFocal = d.localFocalPoint;
          },
          onScaleUpdate: (d) {
            setState(() {
              if (d.pointerCount >= 2) {
                // pinch → zoom (factor around the fit framing); two-finger drag → pan
                _distance = (_startDist * d.scale).clamp(0.3, 6.0);
                final dp = d.localFocalPoint - _lastFocal;
                _pan = _startPan + vm.Vector2(dp.dx, dp.dy) * 0.002 / _distance;
              } else {
                // one finger → orbit
                final dp = d.localFocalPoint - _lastFocal;
                _yaw = _startYaw + dp.dx * 0.01;
                _pitch = (_startPitch + dp.dy * 0.01)
                    .clamp(-math.pi / 2 + 0.05, math.pi / 2 - 0.05);
              }
            });
          },
          child: LayoutBuilder(
            builder: (context, constraints) {
              _canvasSize = constraints.biggest;
              return ClipRRect(
                borderRadius: BorderRadius.circular(16),
                child: CustomPaint(
                  painter: _MeshPainter(
                    scan: widget.scan,
                    mode: widget.mode,
                    yaw: _yaw,
                    pitch: _pitch,
                    distance: _distance,
                    pan: _pan,
                    background: widget.background,
                    frameBounds: _robustBounds,
                    measurePoints: widget.measureMode
                        ? List<vm.Vector3>.of(_measurePoints)
                        : const <vm.Vector3>[],
                  ),
                  child: const SizedBox.expand(),
                ),
              );
            },
          ),
        );
      },
    );
  }
}

/// The orbit camera used by both the painter and tap-to-measure hit-testing —
/// one implementation so picking matches what is drawn.
class _ViewCamera {
  final vm.Vector3 center;
  final double fovY, aspect;
  final vm.Matrix4 mvp;
  final double panX, panY; // pixel pan applied inside project()
  final int w, h;

  _ViewCamera._(this.center, this.fovY, this.aspect, this.mvp, this.panX,
      this.panY, this.w, this.h);

  factory _ViewCamera.build({
    required Scan scan,
    required (vm.Vector3, vm.Vector3)? frameBounds,
    required double yaw,
    required double pitch,
    required double distance,
    required Size size,
    required vm.Vector2 pan,
  }) {
    final m = scan.mesh;
    final cloud = scan.pointCloud;
    if (m.isEmpty && (cloud == null || cloud.isEmpty)) {
      // Nothing to frame — a benign origin camera; the picker won't find
      // candidates anyway.
      return _ViewCamera._(vm.Vector3.zero(), 45 * math.pi / 180, 1.0,
          vm.Matrix4.identity(), 0, 0, size.width.toInt(), size.height.toInt());
    }
    final (bmin, bmax) = m.isEmpty
        ? (frameBounds ?? _rawCloudBounds(cloud!))
        : m.bounds();
    final center = (bmin + bmax) * 0.5;
    final radius = math.max(1e-3, (bmax - bmin).length * 0.5);
    const fovY = 45 * math.pi / 180;
    final aspect = size.width / math.max(1, size.height);
    final fitDist = CameraMath.fitDistance(radius, fovY, aspect);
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
        CameraMath.perspective(fovY, aspect, camDist * 0.01, camDist * 4 + radius * 4);
    final mvp = (proj * view) as vm.Matrix4;
    return _ViewCamera._(
        center, fovY, aspect, mvp, pan.x * size.width * 0.25, pan.y * size.height * 0.25,
        size.width.toInt(), size.height.toInt());
  }

  final cam = <double>[]; // unused placeholder guard

  /// Project world → screen (null if behind camera).
  Offset? project(vm.Vector3 p) {
    final clip = mvp.transform(vm.Vector4(p.x, p.y, p.z, 1)) as vm.Vector4;
    if (clip.w <= 1e-6) return null;
    final sx = (clip.x / clip.w * 0.5 + 0.5) * w + panX;
    final sy = (1 - (clip.y / clip.w * 0.5 + 0.5)) * h + panY;
    return Offset(sx, sy);
  }

  double depth(vm.Vector3 p) {
    final clip = mvp.transform(vm.Vector4(p.x, p.y, p.z, 1)) as vm.Vector4;
    return clip.w.abs() < 1e-6 ? 0 : clip.z / clip.w;
  }

  /// pixels per world metre at a given camera-space depth
  double pxPerWorldAt(double depthW) =>
      (h * 0.5) / math.tan(fovY / 2) / depthW.clamp(1e-3, double.infinity);
}

(vm.Vector3, vm.Vector3) _rawCloudBounds(PointCloud c) {
  final min = vm.Vector3.all(double.infinity);
  final max = vm.Vector3.all(double.negativeInfinity);
  for (var i = 0; i < c.count; i++) {
    final x = c.positions[i * 3], y = c.positions[i * 3 + 1], z = c.positions[i * 3 + 2];
    if (x < min.x) min.x = x;
    if (y < min.y) min.y = y;
    if (z < min.z) min.z = z;
    if (x > max.x) max.x = x;
    if (y > max.y) max.y = y;
    if (z > max.z) max.z = z;
  }
  return (min, max);
}

/// The software rasterizer. Kept as a plain painter so it can be reused for the
/// off-screen render (Photos snapshot) with a fixed camera.
class _MeshPainter extends CustomPainter {
  _MeshPainter({
    required this.scan,
    required this.mode,
    required this.yaw,
    required this.pitch,
    required this.distance,
    required this.pan,
    required this.background,
    this.frameBounds,
    this.measurePoints = const <vm.Vector3>[],
  });

  final Scan scan;
  final ShadeMode mode;
  final double yaw, pitch, distance;
  final vm.Vector2 pan;
  final Color background;

  /// Outlier-resistant framing for cloud-only scans (null → raw bounds).
  final (vm.Vector3, vm.Vector3)? frameBounds;

  /// Picked measurement points (world space), drawn as markers + a distance
  /// line when in measure mode.
  final List<vm.Vector3> measurePoints;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = background);
    final m = scan.mesh;
    if (m.isEmpty && (scan.pointCloud?.isEmpty ?? true)) {
      _drawEmpty(canvas, size);
      return;
    }

    // Fit: centre on the model and frame it by its bounding radius. For
    // cloud-only scans, use the outlier-resistant percentile bounds — raw
    // min/max lets a few far noise points push the camera absurdly far away,
    // which read as "distorted + can't tilt".
    final (bmin, bmax) = m.isEmpty
        ? (frameBounds ?? _cloudBounds(scan.pointCloud!))
        : m.bounds();
    final center = (bmin + bmax) * 0.5;
    final radius = math.max(1e-3, (bmax - bmin).length * 0.5);

    // Camera: orbit around the centre. Distance is derived from the FOV so the
    // bounding sphere just fills the frame at zoom `distance == 1`, then divided
    // by `distance` as a zoom factor.
    const fovY = 45 * math.pi / 180;
    final aspect = size.width / math.max(1, size.height);
    final fitDist = CameraMath.fitDistance(radius, fovY, aspect);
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
        CameraMath.perspective(fovY, aspect, camDist * 0.01, camDist * 4 + radius * 4);
    // vector_math 2.2.0 declares operator*/transform as returning dynamic —
    // cast at the boundary so types flow through the rest of the painter.
    final mvp = (proj * view) as vm.Matrix4;

    // light comes from just above the camera (a headlight)
    final lightDir = (center - eye).normalized();

    final w = size.width, h = size.height;
    final panPx = Offset(pan.x * w * 0.25, pan.y * h * 0.25);

    // Project a world point → screen (with pan). Returns null if behind camera.
    // Depth sorting uses _vertZ directly, so this only needs the 2D result.
    // The clip w is recorded so the point renderer can size dots by depth
    // (constant world-size dots) without a second matrix transform.
    final lastClipW = [0.0];
    Offset? project(vm.Vector3 p) {
      final clip =
          mvp.transform(vm.Vector4(p.x, p.y, p.z, 1)) as vm.Vector4;
      if (clip.w <= 1e-6) return null;
      lastClipW[0] = clip.w;
      final ndcX = clip.x / clip.w;
      final ndcY = clip.y / clip.w;
      final sx = (ndcX * 0.5 + 0.5) * w + panPx.dx;
      final sy = (1 - (ndcY * 0.5 + 0.5)) * h + panPx.dy;
      return Offset(sx, sy);
    }

    final tris = m.triangleCount;
    final forcePoints = tris > MeshView.maxTrianglesForSolid;

    if (mode == ShadeMode.points || m.isEmpty || forcePoints) {
      _paintPoints(canvas, m, scan.pointCloud, project,
          pxPerWorldAtUnitDepth: (h * 0.5) / math.tan(fovY / 2),
          lastClipW: lastClipW);
      if (forcePoints && mode != ShadeMode.points) {
        _hint(canvas, size, 'Large mesh — showing points. Optimize to view solid.');
      }
      _drawMeasureOverlay(canvas, measurePoints, project);
      return;
    }

    _paintTriangles(canvas, m, mvp, lightDir, project, w, h);
    _drawMeasureOverlay(canvas, measurePoints, project);
  }

  void _drawMeasureOverlay(
    Canvas canvas,
    List<vm.Vector3> points,
    Offset? Function(vm.Vector3) project,
  ) {
    if (points.isEmpty) return;
    final marker = Paint()..color = const Color(0xFFFFB454);
    final line = Paint()
      ..color = const Color(0xFFFFB454)
      ..strokeWidth = 2;
    final screens = <Offset>[];
    vm.Vector3? prev3;
    Offset? prevS;
    for (final p in points) {
      final s = project(p);
      if (s == null) continue;
      screens.add(s);
      canvas.drawCircle(s, 5, marker);
      if (prevS != null) canvas.drawLine(prevS, s, line);
      prev3 = p;
      prevS = s;
    }
    if (screens.length == 2 && prev3 != null) {
      final d = points.length == 2 ? (points[1] - points[0]).length : 0.0;
      final tp = TextPainter(
        text: TextSpan(
            text: '${d.toStringAsFixed(3)} m',
            style: const TextStyle(
                color: Color(0xFFFFB454),
                fontSize: 13,
                fontWeight: FontWeight.w600)),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(
          canvas,
          Offset((screens[0].dx + screens[1].dx) / 2 - tp.width / 2,
              (screens[0].dy + screens[1].dy) / 2 - tp.height - 8));
    }
  }

  // ── triangle rasterization via painter's algorithm ──────────────────────────

  void _paintTriangles(
    Canvas canvas,
    MeshData m,
    vm.Matrix4 mvp,
    vm.Vector3 lightDir,
    Offset? Function(vm.Vector3) project,
    double w,
    double h,
  ) {
    final wire = mode == ShadeMode.wireframe;
    final heat = mode == ShadeMode.heatmap;

    // Build per-triangle records with a depth key, then sort back-to-front.
    final count = m.triangleCount;
    final order = List<int>.generate(count, (i) => i);
    final depth = Float32List(count);

    for (var t = 0; t < count; t++) {
      final ia = m.indices[t * 3], ib = m.indices[t * 3 + 1], ic = m.indices[t * 3 + 2];
      final az = _vertZ(m, ia, mvp);
      final bz = _vertZ(m, ib, mvp);
      final cz = _vertZ(m, ic, mvp);
      depth[t] = (az + bz + cz) / 3;
    }
    order.sort((a, b) => depth[b].compareTo(depth[a])); // far → near

    final fill = Paint()..style = PaintingStyle.fill;
    final stroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.6
      ..color = const Color(0xFF4CC2FF).withOpacity(0.55);

    for (final t in order) {
      final ia = m.indices[t * 3], ib = m.indices[t * 3 + 1], ic = m.indices[t * 3 + 2];
      final pa = _vert(m, ia), pb = _vert(m, ib), pc = _vert(m, ic);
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
      final lambert = nl < 1e-9 ? 0.5 : (0.35 + 0.65 * (n.dot(lightDir) / nl).abs());

      Color base;
      if (heat) {
        base = _heatColor(scan, ia, ib, ic);
      } else if (m.hasColors) {
        base = _avgVertexColor(m, ia, ib, ic);
      } else {
        base = const Color(0xFFBFC7D2);
      }
      fill.color = Color.fromARGB(
        255,
        (base.red * lambert).clamp(0, 255).toInt(),
        (base.green * lambert).clamp(0, 255).toInt(),
        (base.blue * lambert).clamp(0, 255).toInt(),
      );
      canvas.drawPath(path, fill);
    }
  }

  // ── point rendering (cloud, or mesh verts as fallback) ─────────────────────

  void _paintPoints(
    Canvas canvas,
    MeshData m,
    PointCloud? cloud,
    Offset? Function(vm.Vector3) project, {
    required double pxPerWorldAtUnitDepth,
    required List<double> lastClipW,
  }) {
    final dot = Paint()..style = PaintingStyle.fill;
    // A non-empty mesh wins over the cloud: the STC1 cloud is the native
    // fusion's SURFACE-only sample set, but the mesh's own vertices are the
    // cleaned/processed surface the user will export — the large-mesh points
    // fallback must preview THAT, not a different artifact. The cloud renders
    // only for cloud-only scans (mesh empty).
    if (cloud != null && !cloud.isEmpty && m.isEmpty) {
      final hasColor = cloud.colors.isNotEmpty;
      for (var i = 0; i < cloud.count; i++) {
        final p = vm.Vector3(
            cloud.positions[i * 3], cloud.positions[i * 3 + 1], cloud.positions[i * 3 + 2]);
        final s = project(p);
        if (s == null) continue;
        dot.color = hasColor
            ? Color.fromARGB(255, cloud.colors[i * 4], cloud.colors[i * 4 + 1], cloud.colors[i * 4 + 2])
            : const Color(0xFF4CC2FF);
        // Constant world-size dots: closer points render larger, so the cloud
        // keeps its shape instead of turning into a uniform pixel smear.
        final radius =
            (0.014 * pxPerWorldAtUnitDepth / lastClipW[0]).clamp(0.9, 4.5);
        canvas.drawCircle(s, radius, dot);
      }
      return;
    }
    // mesh vertices
    for (var v = 0; v < m.vertexCount; v++) {
      final s = project(_vert(m, v));
      if (s == null) continue;
      dot.color = m.hasColors
          ? Color.fromARGB(255, m.colors[v * 4], m.colors[v * 4 + 1], m.colors[v * 4 + 2])
          : const Color(0xFF8FB7CC);
      canvas.drawCircle(s, 1.0, dot);
    }
  }

  // ── helpers ────────────────────────────────────────────────────────────────

  vm.Vector3 _vert(MeshData m, int i) =>
      vm.Vector3(m.positions[i * 3], m.positions[i * 3 + 1], m.positions[i * 3 + 2]);

  double _vertZ(MeshData m, int i, vm.Matrix4 mvp) {
    final v = mvp.transform(vm.Vector4(
        m.positions[i * 3], m.positions[i * 3 + 1], m.positions[i * 3 + 2], 1)) as vm.Vector4;
    return v.w.abs() < 1e-6 ? 0 : v.z / v.w;
  }

  Color _avgVertexColor(MeshData m, int a, int b, int c) {
    int ch(int i, int o) => m.colors[i * 4 + o];
    return Color.fromARGB(
      255,
      (ch(a, 0) + ch(b, 0) + ch(c, 0)) ~/ 3,
      (ch(a, 1) + ch(b, 1) + ch(c, 1)) ~/ 3,
      (ch(a, 2) + ch(b, 2) + ch(c, 2)) ~/ 3,
    );
  }

  Color _heatColor(Scan scan, int a, int b, int c) {
    final cloud = scan.pointCloud;
    if (cloud == null || cloud.confidence.isEmpty) return const Color(0xFF888888);
    // mesh verts don't map 1:1 to cloud confidence; approximate with a mid value.
    // A real heatmap samples the fused confidence field — tracked in ROADMAP.
    return const Color(0xFF33CC88);
  }

  (vm.Vector3, vm.Vector3) _cloudBounds(PointCloud c) {
    final min = vm.Vector3.all(double.infinity);
    final max = vm.Vector3.all(double.negativeInfinity);
    for (var i = 0; i < c.count; i++) {
      final x = c.positions[i * 3], y = c.positions[i * 3 + 1], z = c.positions[i * 3 + 2];
      if (x < min.x) min.x = x;
      if (y < min.y) min.y = y;
      if (z < min.z) min.z = z;
      if (x > max.x) max.x = x;
      if (y > max.y) max.y = y;
      if (z > max.z) max.z = z;
    }
    return (min, max);
  }

  void _drawEmpty(Canvas canvas, Size size) {
    final tp = TextPainter(
      text: const TextSpan(
          text: 'No geometry', style: TextStyle(color: Colors.white24)),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, Offset((size.width - tp.width) / 2, (size.height - tp.height) / 2));
  }

  void _hint(Canvas canvas, Size size, String text) {
    final tp = TextPainter(
      text: TextSpan(
          text: text,
          style: const TextStyle(color: Colors.white38, fontSize: 11)),
      textDirection: TextDirection.ltr,
    )..layout(maxWidth: size.width - 24);
    tp.paint(canvas, Offset(12, size.height - tp.height - 10));
  }

  // camera math
  @override
  bool shouldRepaint(_MeshPainter old) =>
      old.yaw != yaw ||
      old.pitch != pitch ||
      old.distance != distance ||
      old.pan != pan ||
      old.mode != mode ||
      old.scan.mesh != scan.mesh ||
      old.measurePoints != measurePoints ||
      old.frameBounds != frameBounds;
}

/// Render a scan to a PNG off-screen (fixed 3/4 camera) for "Save to Photos".
/// Uses the same painter, so what you save matches what you see.
Future<Uint8List> renderScanToPng(
  Scan scan, {
  Size size = const Size(1200, 1200),
  Color background = const Color(0xFF0A0C10),
}) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  final painter = _MeshPainter(
    scan: scan,
    mode: ShadeMode.solid,
    yaw: 0.6,
    pitch: 0.5,
    distance: 1.0,
    pan: vm.Vector2.zero(),
    background: background,
  );
  painter.paint(canvas, size);
  final picture = recorder.endRecording();
  final image = await picture.toImage(size.width.toInt(), size.height.toInt());
  final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
  return bytes!.buffer.asUint8List();
}
