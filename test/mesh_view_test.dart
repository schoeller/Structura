/// Guards the mesh viewer's rendering pipeline. The batched (drawVertices /
/// drawRawPoints) rasterizer must produce the same triangles, in the same
/// painter's-algorithm order, with the same lambert-shaded colours, as the
/// per-triangle drawPath implementation it replaced — plus end-to-end checks
/// for MeshView's public surface (modes, measure mode, fallback threshold).
library;

import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/model/scan.dart';
import 'package:structura/ui/mesh_render.dart';
import 'package:structura/ui/mesh_view.dart';
import 'package:vector_math/vector_math_64.dart' as vm;

/// A cube of side 1 centred on the origin, rotated out of axis alignment, with
/// distinct per-vertex colours — small enough that the reference pipeline in
/// this file can re-derive every projected triangle independently.
MeshData _tiltedCube() {
  const s = 0.5;
  // corner i = (xi, yi, zi) with bit 2 = x, bit 1 = y, bit 0 = z (0 → -s)
  final positions = Float32List(8 * 3);
  for (var i = 0; i < 8; i++) {
    final x = ((i & 4) == 0 ? -s : s);
    final y = ((i & 2) == 0 ? -s : s);
    final z = ((i & 1) == 0 ? -s : s);
    // tilt: rotate about X by 0.3 rad, then about Y by 0.7 rad
    final ay = y * math.cos(0.3) - z * math.sin(0.3);
    final az = y * math.sin(0.3) + z * math.cos(0.3);
    positions[i * 3] = x * math.cos(0.7) + az * math.sin(0.7);
    positions[i * 3 + 1] = ay;
    positions[i * 3 + 2] = -x * math.sin(0.7) + az * math.cos(0.7);
  }
  // quads as corner-id loops, CCW seen from outside (outward normals verified
  // by the cross products in the reference pipeline below)
  const quads = [
    [0, 2, 6, 4], // -Z
    [1, 5, 7, 3], // +Z
    [0, 1, 3, 2], // -X
    [4, 6, 7, 5], // +X
    [2, 3, 7, 6], // +Y
    [0, 1, 5, 4], // -Y
  ];
  final indices = <int>[];
  for (final q in quads) {
    indices.addAll([q[0], q[1], q[2], q[0], q[2], q[3]]);
  }
  final colors = Uint8List(8 * 4);
  for (var i = 0; i < 8; i++) {
    colors[i * 4] = 40 + i * 25;
    colors[i * 4 + 1] = 255 - i * 20;
    colors[i * 4 + 2] = 80 + (i * 37) % 160;
    colors[i * 4 + 3] = 255;
  }
  return MeshData(
    positions: positions,
    indices: Uint32List.fromList(indices),
    colors: colors,
  );
}

MeshData _heightfield(int cellsPerSide) {
  final n = cellsPerSide;
  final positions = Float32List((n + 1) * (n + 1) * 3);
  var p = 0;
  for (var gz = 0; gz <= n; gz++) {
    for (var gx = 0; gx <= n; gx++) {
      final x = gx / n * 10 - 5;
      final z = gz / n * 10 - 5;
      positions[p++] = x;
      positions[p++] = 0.15 * math.sin(x * 1.3) * math.cos(z * 0.9);
      positions[p++] = z;
    }
  }
  final indices = Uint32List(n * n * 6);
  var t = 0;
  for (var gz = 0; gz < n; gz++) {
    for (var gx = 0; gx < n; gx++) {
      final v00 = gz * (n + 1) + gx;
      final v10 = v00 + 1;
      final v01 = v00 + n + 1;
      final v11 = v01 + 1;
      // CCW seen from above (+Y): front-facing to the orbit camera
      indices[t++] = v00;
      indices[t++] = v10;
      indices[t++] = v11;
      indices[t++] = v00;
      indices[t++] = v11;
      indices[t++] = v01;
    }
  }
  return MeshData(positions: positions, indices: indices);
}

Scan _scanOf(MeshData mesh, {PointCloud? cloud}) => Scan(
      id: 'mesh-view-test',
      createdAt: DateTime(2026),
      quality: CaptureQuality.unknown,
      mesh: mesh,
      pointCloud: cloud,
    );

MeshFrame _frameFor(MeshData mesh, Size size) {
  final (bmin, bmax) = mesh.bounds();
  return MeshFrame.build(
    boundsMin: bmin,
    boundsMax: bmax,
    size: size,
    yaw: 0.6,
    pitch: 0.5,
    distance: 1.0,
    pan: vm.Vector2.zero(),
  );
}

/// One triangle as the OLD per-triangle painter drew it: the three projected
/// screen corners (in depth-sorted painter's order, after culls) and the flat
/// lambert-shaded ARGB fill colour.
typedef _LegacyTriangle = ({List<Offset> corners, int colour});

/// Reference implementation: the pre-batch pipeline re-derived here with
/// vector_math (Matrix4.transform / Vector3 ops) rather than the renderer's
/// inlined maths — so it is an independent check, not a mirror.
List<_LegacyTriangle> _legacySolidTriangles(
  MeshData mesh,
  MeshFrame frame, {
  bool heat = false,
  int heatBaseArgb = 0xFF33CC88,
}) {
  final mvp = frame.mvp;

  vm.Vector4 xf(int vi) => mvp.transform(
        vm.Vector4(
          mesh.positions[vi * 3],
          mesh.positions[vi * 3 + 1],
          mesh.positions[vi * 3 + 2],
          1,
        ),
      );

  Offset? proj(int vi) {
    final c = xf(vi);
    if (c.w <= 1e-6) return null;
    return Offset(
      (c.x / c.w * 0.5 + 0.5) * frame.width + frame.panDx,
      (1 - (c.y / c.w * 0.5 + 0.5)) * frame.height + frame.panDy,
    );
  }

  double zw(int vi) {
    final c = xf(vi);
    return c.w.abs() < 1e-6 ? 0 : c.z / c.w;
  }

  vm.Vector3 vert(int vi) => vm.Vector3(
      mesh.positions[vi * 3],
      mesh.positions[vi * 3 + 1],
      mesh.positions[vi * 3 + 2],
  );

  final count = mesh.triangleCount;
  final order = List<int>.generate(count, (i) => i);
  final depth = Float32List(count);
  for (var t = 0; t < count; t++) {
    final ia = mesh.indices[t * 3],
        ib = mesh.indices[t * 3 + 1],
        ic = mesh.indices[t * 3 + 2];
    depth[t] = (zw(ia) + zw(ib) + zw(ic)) / 3;
  }
  order.sort((a, b) => depth[b].compareTo(depth[a])); // far → near

  final result = <_LegacyTriangle>[];
  for (final t in order) {
    final ia = mesh.indices[t * 3],
        ib = mesh.indices[t * 3 + 1],
        ic = mesh.indices[t * 3 + 2];
    final sa = proj(ia);
    final sb = proj(ib);
    final sc = proj(ic);
    if (sa == null || sb == null || sc == null) continue;
    final area = (sb.dx - sa.dx) * (sc.dy - sa.dy) -
        (sc.dx - sa.dx) * (sb.dy - sa.dy);
    if (area <= 0) continue; // back-face cull

    final pa = vert(ia);
    final pb = vert(ib);
    final pc = vert(ic);
    final n = (pb - pa).cross(pc - pa);
    final nl = n.length;
    final lambert =
        nl < 1e-9 ? 0.5 : (0.35 + 0.65 * (n.dot(frame.lightDir) / nl).abs());

    final int baseR;
    final int baseG;
    final int baseB;
    if (heat) {
      baseR = (heatBaseArgb >> 16) & 0xFF;
      baseG = (heatBaseArgb >> 8) & 0xFF;
      baseB = heatBaseArgb & 0xFF;
    } else {
      baseR = (mesh.colors[ia * 4] + mesh.colors[ib * 4] + mesh.colors[ic * 4]) ~/ 3;
      baseG = (mesh.colors[ia * 4 + 1] + mesh.colors[ib * 4 + 1] + mesh.colors[ic * 4 + 1]) ~/ 3;
      baseB = (mesh.colors[ia * 4 + 2] + mesh.colors[ib * 4 + 2] + mesh.colors[ic * 4 + 2]) ~/ 3;
    }
    final colour = 0xFF000000 |
        ((baseR * lambert).clamp(0, 255).toInt() << 16) |
        ((baseG * lambert).clamp(0, 255).toInt() << 8) |
        (baseB * lambert).clamp(0, 255).toInt();
    result.add((corners: [sa, sb, sc], colour: colour));
  }
  return result;
}

void main() {
  final cube = _tiltedCube();
  final cubeScan = _scanOf(cube);
  final frame = _frameFor(cube, const Size(600, 600));

  group('batched rasterizer vs the legacy per-path painter (tilted cube)', () {
    test('solid: projected positions within 1e-3 px and identical colours', () {
      final expected = _legacySolidTriangles(cube, frame);
      expect(expected, isNotEmpty);

      final batch = MeshRender.prepareTriangles(
        cube,
        frame,
        mode: ShadeMode.solid,
        scan: cubeScan,
      );

      expect(batch.triangleCount, expected.length);
      expect(batch.colors, isNotNull);
      expect(batch.positions.length, expected.length * 6);
      for (var t = 0; t < expected.length; t++) {
        for (var c = 0; c < 3; c++) {
          expect(
            batch.positions[t * 6 + c * 2],
            closeTo(expected[t].corners[c].dx, 1e-3),
            reason: 'triangle $t corner $c screen x',
          );
          expect(
            batch.positions[t * 6 + c * 2 + 1],
            closeTo(expected[t].corners[c].dy, 1e-3),
            reason: 'triangle $t corner $c screen y',
          );
          expect(
            batch.colors![t * 3 + c] & 0xFFFFFFFF,
            expected[t].colour,
            reason: 'triangle $t corner $c colour',
          );
        }
      }
    });

    test('wireframe: same triangles in the same order as one line batch', () {
      final expected = _legacySolidTriangles(cube, frame);
      final batch = MeshRender.prepareTriangles(
        cube,
        frame,
        mode: ShadeMode.wireframe,
      );
      expect(batch.triangleCount, expected.length);
      expect(batch.colors, isNull);
      expect(batch.positions.length, expected.length * 12);
      for (var t = 0; t < expected.length; t++) {
        final o = t * 12;
        final e = expected[t].corners;
        // segments a→b, b→c, c→a
        expect(batch.positions[o + 0], closeTo(e[0].dx, 1e-3));
        expect(batch.positions[o + 1], closeTo(e[0].dy, 1e-3));
        expect(batch.positions[o + 2], closeTo(e[1].dx, 1e-3));
        expect(batch.positions[o + 3], closeTo(e[1].dy, 1e-3));
        expect(batch.positions[o + 6], closeTo(e[2].dx, 1e-3));
        expect(batch.positions[o + 7], closeTo(e[2].dy, 1e-3));
      }
    });

    test('heatmap: confidence-tinted flat shading on the same geometry', () {
      final cloud = PointCloud(
        positions: Float32List(9),
        confidence: Float32List.fromList(const [0.9, 0.9, 0.9]),
      );
      final heatScan = _scanOf(cube, cloud: cloud);
      final expected =
          _legacySolidTriangles(cube, frame, heat: true, heatBaseArgb: 0xFF33CC88);

      final batch = MeshRender.prepareTriangles(
        cube,
        frame,
        mode: ShadeMode.heatmap,
        scan: heatScan,
      );
      expect(batch.triangleCount, expected.length);
      for (var t = 0; t < expected.length; t++) {
        expect(batch.colors![t * 3] & 0xFFFFFFFF, expected[t].colour);
      }
      // without cloud confidence the base degrades to grey, not green
      final greyBatch = MeshRender.prepareTriangles(
        cube,
        frame,
        mode: ShadeMode.heatmap,
        scan: cubeScan,
      );
      final greyExpected =
          _legacySolidTriangles(cube, frame, heat: true, heatBaseArgb: 0xFF888888);
      expect(greyBatch.colors![0] & 0xFFFFFFFF, greyExpected[0].colour);
    });

    test('rasterized pictures of legacy vs batched agree', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final rec = ui.PictureRecorder();
      final canvas = ui.Canvas(rec);
      paintTrianglesPerPathLegacy(
        canvas,
        cube,
        frame,
        wire: false,
        heat: false,
        heatBaseArgb: 0xFF33CC88,
      );
      final legacyImg =
          await rec.endRecording().toImage(256, 256);

      final rec2 = ui.PictureRecorder();
      final canvas2 = ui.Canvas(rec2);
      MeshRender.paintTriangles(
        canvas2,
        cube,
        frame,
        mode: ShadeMode.solid,
        scan: cubeScan,
      );
      final batchedImg = await rec2.endRecording().toImage(256, 256);

      final a = (await legacyImg.toByteData(format: ui.ImageByteFormat.rawRgba))!
          .buffer
          .asUint8List();
      final b =
          (await batchedImg.toByteData(format: ui.ImageByteFormat.rawRgba))!
              .buffer
              .asUint8List();
      expect(a.length, b.length);
      var exactBytes = 0;
      var maxInteriorDiff = 0;
      var maxAlphaDiff = 0;
      var opaquePixels = 0;
      for (var p = 0; p < a.length; p += 4) {
        var pixelIdentical = true;
        for (var c = 0; c < 4; c++) {
          if (a[p + c] != b[p + c]) pixelIdentical = false;
        }
        if (pixelIdentical) exactBytes += 4;
        final dA = (a[p + 3] - b[p + 3]).abs();
        if (dA > maxAlphaDiff) maxAlphaDiff = dA;
        if (a[p + 3] == 255 && b[p + 3] == 255) {
          // fully covered interior: rasterizers must agree (premultiplied RGBA)
          opaquePixels++;
          for (var c = 0; c < 3; c++) {
            final d = (a[p + c] - b[p + c]).abs();
            if (d > maxInteriorDiff) maxInteriorDiff = d;
          }
        }
      }
      // ignore: avoid_print
      print('pixel diff: exact ${(exactBytes / a.length * 100).toStringAsFixed(2)}%, '
          'opaque pixels $opaquePixels, max interior diff $maxInteriorDiff, '
          'max alpha diff $maxAlphaDiff');
      // Partial-coverage (AA edge) pixels may rasterize differently between
      // path and vertex pipelines; fully covered interiors must agree.
      expect(opaquePixels, greaterThan(0), reason: 'geometry drawn');
      expect(maxInteriorDiff, lessThanOrEqualTo(2), reason: 'interior diff legacy vs batched');
      expect(
        exactBytes / a.length,
        greaterThan(0.97),
        reason: 'fraction of byte-identical pixel bytes',
      );
    }, timeout: const Timeout(Duration(minutes: 5)),);
  });

  test('solid fallback threshold is 400k triangles', () {
    expect(MeshView.maxTrianglesForSolid, 400000);
  });

  testWidgets('MeshView renders all four shade modes without errors',
      (tester) async {
    for (final mode in ShadeMode.values) {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MeshView(scan: cubeScan, mode: mode),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull, reason: 'mode ${mode.label}');
    }
  });

  testWidgets('measure mode reports the distance between two picked corners',
      (tester) async {
    final measured = <double>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MeshView(
            scan: cubeScan,
            measureMode: true,
            onMeasured: measured.add,
          ),
        ),
      ),
    );
    await tester.pump();
    // the MeshView paints at the full test surface; logical pixels = physical / DPR
    final view = tester.view;
    final widgetSize = view.physicalSize / view.devicePixelRatio;
    final widgetFrame = _frameFor(cube, widgetSize);
    // corners 1 (-0.5, -0.5, +0.5) and 3 (-0.5, +0.5, +0.5) are 1 m apart
    final cornerA = widgetFrame.project(_cornerWorld(cube, 1))!;
    final cornerB = widgetFrame.project(_cornerWorld(cube, 3))!;
    await tester.tapAt(cornerA);
    await tester.pump();
    await tester.tapAt(cornerB);
    await tester.pump();
    expect(measured, hasLength(1));
    expect(measured.single, closeTo(1.0, 1e-6));
  });

  testWidgets('mesh vertices are the pick candidates when the saved cloud '
      'is sparse (iPhone: the cloud is one frame of depth)', (tester) async {
    // A real mesh plus a three-point cloud far from the model: with the old
    // cloud-first candidates this scan could not be measured at all.
    final sparse = PointCloud(
      positions: Float32List.fromList(const [
        40, 40, 40, //
        -40, 40, 40,
        40, -40, 40,
      ]),
      confidence: Float32List.fromList(const [0.9, 0.9, 0.9]),
    );
    final measured = <double>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MeshView(
            scan: _scanOf(cube, cloud: sparse),
            measureMode: true,
            onMeasured: measured.add,
          ),
        ),
      ),
    );
    await tester.pump();
    final view = tester.view;
    final widgetSize = view.physicalSize / view.devicePixelRatio;
    final widgetFrame = _frameFor(cube, widgetSize);
    final cornerA = widgetFrame.project(_cornerWorld(cube, 1))!;
    final cornerB = widgetFrame.project(_cornerWorld(cube, 3))!;
    await tester.tapAt(cornerA);
    await tester.pump();
    await tester.tapAt(cornerB);
    await tester.pump();
    expect(measured, hasLength(1));
    expect(measured.single, closeTo(1.0, 1e-6));
  });

  testWidgets('a tap far from everything reports itself and picks nothing',
      (tester) async {
    final measured = <double>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MeshView(
            scan: cubeScan,
            measureMode: true,
            onMeasured: measured.add,
          ),
        ),
      ),
    );
    await tester.pump();
    final view = tester.view;
    final widgetSize = view.physicalSize / view.devicePixelRatio;
    final widgetFrame = _frameFor(cube, widgetSize);
    // a point well inside the view and far from every projected vertex
    // (pick radius is 28 px); screen corners sit outside the viewport.
    final projs = [
      for (var i = 0; i < 8; i++) widgetFrame.project(_cornerWorld(cube, i))!,
    ];
    Offset inset(Offset c) =>
        Offset(c.dx == 0 ? 10 : c.dx - 10, c.dy == 0 ? 10 : c.dy - 10);
    Offset far = Offset.zero;
    var bestMin = -1.0;
    for (final c in [
      Offset.zero,
      Offset(widgetSize.width, 0),
      Offset(0, widgetSize.height),
      Offset(widgetSize.width, widgetSize.height),
    ].map(inset)) {
      final minD = projs.map((p) => (p - c).distance).reduce(math.min);
      if (minD > bestMin) {
        bestMin = minD;
        far = c;
      }
    }
    expect(bestMin, greaterThan(36), reason: 'tap must miss every vertex');
    await tester.tapAt(far);
    await tester.pump();
    // feedback instead of silence, consistent with the viewer's toasts
    expect(find.byType(SnackBar), findsOneWidget);
    // the far tap consumed no pick: the next two taps complete the span
    await tester.tapAt(widgetFrame.project(_cornerWorld(cube, 1))!);
    await tester.pump();
    await tester.tapAt(widgetFrame.project(_cornerWorld(cube, 3))!);
    await tester.pump();
    expect(measured, hasLength(1));
    expect(measured.single, closeTo(1.0, 1e-6));
  });

  testWidgets('a tap that slips past the tap slop is not swallowed',
      (tester) async {
    final measured = <double>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MeshView(
            scan: cubeScan,
            measureMode: true,
            onMeasured: measured.add,
          ),
        ),
      ),
    );
    await tester.pump();
    final view = tester.view;
    final widgetSize = view.physicalSize / view.devicePixelRatio;
    final widgetFrame = _frameFor(cube, widgetSize);
    final cornerA = widgetFrame.project(_cornerWorld(cube, 1))!;
    final cornerB = widgetFrame.project(_cornerWorld(cube, 3))!;
    // ~22 px of travel: past the tap recognizer's slop (18), below the
    // scale recognizer's pan slop (36) — the dead zone where the old
    // onTapUp silently dropped the pick.
    await tester.dragFrom(cornerA, const Offset(18, 12));
    await tester.pump();
    await tester.tapAt(cornerB);
    await tester.pump();
    expect(measured, hasLength(1));
    expect(measured.single, closeTo(1.0, 1e-6));
  });

  testWidgets('a 400k+-triangle mesh still paints end to end', (tester) async {
    final huge = _heightfield(448); // 448² × 2 = 401,408 triangles
    expect(huge.triangleCount, greaterThan(MeshView.maxTrianglesForSolid));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MeshView(scan: _scanOf(huge)),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}

vm.Vector3 _cornerWorld(MeshData mesh, int corner) => vm.Vector3(
      mesh.positions[corner * 3],
      mesh.positions[corner * 3 + 1],
      mesh.positions[corner * 3 + 2],
    );
