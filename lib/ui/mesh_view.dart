import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart' show kPanSlop;
import 'package:flutter/material.dart';
import 'package:vector_math/vector_math_64.dart' as vm;

import '../model/scan.dart';
import '../vectorize/plane_objects.dart';
import 'camera_math.dart';
import 'mesh_render.dart';
import 'planar_completion.dart';

export 'mesh_render.dart' show ShadeMode, ShadeModeLabel;

/// An interactive, dependency-light 3D view of a scan.
///
/// The CPU projects the mesh through an orbit camera and depth-sorts the
/// triangles (painter's algorithm); the rasterization itself runs on the
/// graphics processor — every mode draws through one batched call
/// (`drawVertices` for solid/heatmap, `drawRawPoints` for wireframe and
/// points, see mesh_render.dart) instead of one `drawPath` per triangle, and
/// shades with a simple headlight lambert. No GL plugin, no platform texture —
/// so it runs identically on iOS + Android + the simulator, and a
/// `RepaintBoundary → toImage` gives us the Photos render for free.
///
/// It's tuned for the scan sizes people actually export (after Optimize, tens
/// of thousands of triangles — and comfortably past them now). Above
/// [maxTrianglesForSolid] it auto-drops to points so the UI stays responsive;
/// the real export is unaffected.
class MeshView extends StatefulWidget {
  const MeshView({
    super.key,
    required this.scan,
    this.mode = ShadeMode.solid,
    this.background = const Color(0xFF0A0C10),
    this.measureMode = false,
    this.onMeasured,
    this.planarCompletion = false,
    this.completionObjects = const <PrimitiveObject>[],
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

  /// Planar completion (viewer only): when true, a flat, translucent surface
  /// is drawn over each of [completionObjects]' outlines at the object's own
  /// plane — an INFERRED cover that shows where the scan has gaps. It is
  /// paint-only: it never becomes part of [Scan.mesh] and never reaches an
  /// export. Default OFF.
  final bool planarCompletion;

  /// The fitted plane objects the completion fills (the scan's vector
  /// objects). Ignored unless [planarCompletion] is true.
  final List<PrimitiveObject> completionObjects;

  /// Above this, solid/wire fall back to point rendering for responsiveness.
  /// Batched GPU rasterization moved this ceiling from 60k triangles (where
  /// per-triangle `drawPath` bookkeeping was the bottleneck) to 400k — full
  /// meshes now render shaded far past the sizes Optimize produces.
  static const int maxTrianglesForSolid = 400000;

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

  // gesture bookkeeping for tap-vs-drag: focal travel so far and whether
  // two fingers ever took part in the gesture in progress.
  double _gestureTravel = 0;
  bool _gestureTwoFinger = false;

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
    final m = widget.scan.mesh;
    if (!m.isEmpty) {
      // The mesh is the full reconstruction; the saved cloud may be just one
      // frame's depth (iPhone) — sparse enough that most taps miss. Prefer
      // mesh vertices whenever a mesh exists, and fall back to the cloud
      // only for points-only scans.
      for (var v = 0; v < m.vertexCount; v++) {
        candidates.add(vm.Vector3(m.positions[v * 3],
            m.positions[v * 3 + 1], m.positions[v * 3 + 2]));
      }
    } else {
      final cloud = widget.scan.pointCloud;
      if (cloud != null && !cloud.isEmpty) {
        for (var i = 0; i < cloud.count; i++) {
          candidates.add(vm.Vector3(cloud.positions[i * 3],
              cloud.positions[i * 3 + 1], cloud.positions[i * 3 + 2]));
        }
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
    if (best == null) {
      // Say so — a silent return reads as a dead screen ("measures cannot
      // be taken"). Same feedback channel the viewer reports with.
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          const SnackBar(
            content: Text('Nothing within reach of that tap — tap on the '
                'model to measure'),
            duration: Duration(seconds: 2),
          ),
        );
      return;
    }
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
          // Measure taps ride on the scale gesture itself (see onScaleEnd):
          // a separate onTapUp competes in the gesture arena, and a finger
          // that moves between the tap slop and the pan slop is a dead zone
          // — the tap recognizer gives up and the scale recognizer never
          // accepts, so the tap was silently dropped.
          onScaleStart: (d) {
            _startYaw = _yaw;
            _startPitch = _pitch;
            _startDist = _distance;
            _startPan = _pan.clone();
            _lastFocal = d.localFocalPoint;
            _gestureTravel = 0;
            _gestureTwoFinger = false;
          },
          onScaleUpdate: (d) {
            _gestureTravel += d.focalPointDelta.distance;
            if (d.pointerCount >= 2) _gestureTwoFinger = true;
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
          onScaleEnd: (d) {
            // A finger that barely moved is a tap, even when the scale
            // gesture claimed it (or it slipped into the tap/pan dead
            // zone): pick at the last focal position. For a stationary tap
            // the recognizer only starts (at the sweep) and ends, so
            // _lastFocal is the tap position itself.
            if (widget.measureMode &&
                !_gestureTwoFinger &&
                _gestureTravel < kPanSlop) {
              _pickMeasurePoint(_lastFocal);
            }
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
                    completionObjects: widget.planarCompletion
                        ? widget.completionObjects
                        : const <PrimitiveObject>[],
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

/// The mesh painter: builds the camera frame once, then delegates the
/// rasterization to the batched GPU paths in mesh_render.dart (CPU still
/// projects + depth-sorts; the GPU draws each mode in one call). Kept as a
/// plain painter so it can be reused for the off-screen render (Photos
/// snapshot) with a fixed camera.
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
    this.completionObjects = const <PrimitiveObject>[],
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

  /// Fitted plane objects whose outlines get a translucent completion
  /// surface (inferred, paint-only — see [planar_completion.dart]).
  final List<PrimitiveObject> completionObjects;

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
    final frame = MeshFrame.build(
      boundsMin: bmin,
      boundsMax: bmax,
      size: size,
      yaw: yaw,
      pitch: pitch,
      distance: distance,
      pan: pan,
    );

    final tris = m.triangleCount;
    final forcePoints = tris > MeshView.maxTrianglesForSolid;

    if (mode == ShadeMode.points || m.isEmpty || forcePoints) {
      MeshRender.paintPoints(
        canvas,
        mesh: m,
        cloud: scan.pointCloud,
        frame: frame,
      );
      if (forcePoints && mode != ShadeMode.points) {
        _hint(canvas, size, 'Large mesh — showing points. Optimize to view solid.');
      }
      paintPlanarCompletion(canvas, completionObjects, frame);
      _drawMeasureOverlay(canvas, measurePoints, frame.project);
      return;
    }

    MeshRender.paintTriangles(canvas, m, frame, mode: mode, scan: scan);
    paintPlanarCompletion(canvas, completionObjects, frame);
    _drawMeasureOverlay(canvas, measurePoints, frame.project);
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
      old.completionObjects != completionObjects ||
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
