import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/ar/ar_service.dart';
import 'package:structura/model/scan.dart';
import 'package:structura/storage/scan_store.dart';
import 'package:structura/ui/camera_math.dart';
import 'package:structura/ui/mesh_view.dart';
import 'package:structura/ui/viewer_screen.dart';
import 'package:vector_math/vector_math_64.dart' as vm;

/// A stub AR service: the viewer only asks for availability.
class _StubAr extends ArService {
  @override
  Future<ArAvailability> checkAvailability(Scan scan) async =>
      ArAvailability.supported;

  @override
  Future<bool> isSupported() async => true;

  @override
  Future<void> viewInAR(Scan scan) async {}
}

/// The projection of the private `_ViewCamera.build`, from the public
/// `CameraMath` and mesh_view.dart's initial view state (`_yaw = 0.6`,
/// `_pitch = 0.5`, `_distance = 1.0`, zero pan) for the 10 m-two-vertex
/// scan this file drives.
class _CameraReplica {
  _CameraReplica(Size size) {
    final bounds = (vm.Vector3.zero(), vm.Vector3(10, 0, 0));
    final (bmin, bmax) = bounds;
    final center = (bmin + bmax) * 0.5;
    final radius = math.max(1e-3, (bmax - bmin).length * 0.5);
    const fovY = 45 * math.pi / 180;
    final aspect = size.width / math.max(1, size.height);
    final camDist = CameraMath.fitDistance(radius, fovY, aspect) / 1.0;
    const yaw = 0.6, pitch = 0.5;
    final eye = center +
        vm.Vector3(
          math.cos(pitch) * math.sin(yaw),
          math.sin(pitch),
          math.cos(pitch) * math.cos(yaw),
        ) *
            camDist;
    final view = CameraMath.lookAt(eye, center, vm.Vector3(0, 1, 0));
    final proj = CameraMath.perspective(
        fovY, aspect, camDist * 0.01, camDist * 4 + radius * 4,);
    mvp = proj.multiplied(view);
    w = size.width;
    h = size.height;
  }

  late vm.Matrix4 mvp;
  late double w, h;

  /// World → canvas-local screen (null if behind the camera) — the same
  /// maths as `_ViewCamera.project`.
  Offset? project(vm.Vector3 p) {
    final clip = mvp.transform(vm.Vector4(p.x, p.y, p.z, 1));
    if (clip.w <= 1e-6) return null;
    return Offset(
      (clip.x / clip.w * 0.5 + 0.5) * w,
      (1 - (clip.y / clip.w * 0.5 + 0.5)) * h,
    );
  }
}

/// Reference-distance scale calibration through the viewer's REAL code path
/// (`_calibrateScale`: measure mode → two measure taps → the calibration bar
/// → the reference dialog).
///
/// The regression at the centre: a scan of today's origins keeps its point
/// cloud's positions AS the mesh's own buffer (`cloudFromMesh`,
/// lib/mesh/scan_processor.dart), so a calibration must scale that shared
/// buffer ONCE. Before the fix the viewer scaled the mesh positions and then
/// the cloud positions — the same `Float32List` — so the whole geometry
/// came out ×4 instead of ×2.
///
/// The measure taps need the vertices' projected screen positions, which
/// `_ViewCamera` (private, lib/ui/mesh_view.dart) computes. `_CameraReplica`
/// below replicates that projection from the public `CameraMath` and the
/// view state's initial constants (mesh_view.dart `_yaw = 0.6`, `_pitch =
/// 0.5`, `_distance = 1.0`, zero pan); a miss-snackbar fallback widens each
/// tap so a small framing change cannot break the drive.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('structura-scale-calib-test');
    ScanStore.setOverrideRoot(tmp);
  });
  tearDown(() async {
    ScanStore.setOverrideRoot(null);
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  // Two vertices 10 m apart on x — the measure-mode picker projects mesh
  // vertices and takes a tap within ~28 px, so tapping both projected
  // vertices completes a 10.000 m measurement.
  const meshPositions = <double>[0, 0, 0, 10, 0, 0];

  /// The scan of today's origins: the cloud SHARES the mesh's positions
  /// buffer (and its colours), built exactly the way `cloudFromMesh` builds
  /// the processed scan's cloud.
  Scan sharedBufferScan() {
    final positions = Float32List.fromList(meshPositions);
    final colors = Uint8List.fromList([255, 0, 0, 255, 0, 255, 0, 255]);
    final mesh = MeshData(
      positions: positions,
      indices: Uint32List.fromList([0, 0, 0]),
      colors: colors,
    );
    // cloudFromMesh(mesh) — the SAME buffers, no copies.
    final cloud = PointCloud(positions: positions, colors: colors);
    assert(identical(cloud.positions, mesh.positions),
        'the test scan must share the buffer the way cloudFromMesh does, or '
        'the regression is not exercised');
    return Scan(
      id: 'scale-calib-shared',
      createdAt: DateTime(2026, 1, 1),
      quality: CaptureQuality.depthFromMotion,
      mesh: mesh,
      pointCloud: cloud,
      // A mutable list: today's `_calibrateScale` writes the scaled planes
      // back into this list in place, so a const list would crash before the
      // regression under test is even reached.
      planes: [
        const ScanPlaneInfo(
          type: 'VERTICAL',
          cx: 1,
          cy: 1,
          cz: 1,
          nx: 0,
          ny: 0,
          nz: 1,
          extentX: 2,
          extentZ: 2,
          polygonVertices: 4,
          polygon: [0, 0, 0, 2, 0, 0, 2, 2, 0, 0, 2, 0],
        ),
      ],
    );
  }

  /// A `fused-voxels` scan: the cloud carries its OWN positions buffer plus
  /// every per-point array (CONTRACT v2 sections 1–2).
  Scan fusedVoxelsScan() {
    final mesh = MeshData(
      positions: Float32List.fromList(meshPositions),
      indices: Uint32List.fromList([0, 0, 0]),
    );
    final cloud = PointCloud(
      positions: Float32List.fromList([1, 1, 1, 2, 1, 1]),
      colors: Uint8List.fromList([10, 20, 30, 255, 40, 50, 60, 255]),
      confidence: Float32List.fromList([0.25, 0.75]),
      sampleCount: Uint32List.fromList([7, 9]),
      pointClass: Uint8List.fromList([0, 32]),
    );
    return Scan(
      id: 'scale-calib-fused',
      createdAt: DateTime(2026, 1, 1),
      quality: CaptureQuality.depthFromMotion,
      mesh: mesh,
      pointCloud: cloud,
      pointCloudOrigin: PointCloudOrigin.fusedVoxels,
    );
  }

  /// A scan without a cloud (mesh only).
  Scan cloudlessScan() => Scan(
        id: 'scale-calib-cloudless',
        createdAt: DateTime(2026, 1, 1),
        quality: CaptureQuality.depthFromMotion,
        mesh: MeshData(
          positions: Float32List.fromList(meshPositions),
          indices: Uint32List.fromList([0, 0, 0]),
        ),
      );

  /// Tap the canvas near a projected vertex until the picker takes it (the
  /// picker's reach is ~28 px; a miss states itself in the snackbar, which
  /// the pump below expires again).
  Future<void> tapVertex(
    WidgetTester tester,
    Rect canvas,
    Offset local, {
    required String name,
  }) async {
    const probes = [
      Offset(0, 0),
      Offset(10, 0),
      Offset(-10, 0),
      Offset(0, 10),
      Offset(0, -10),
      Offset(20, 0),
    ];
    for (final d in probes) {
      await tester.pump(const Duration(seconds: 4)); // expire a prior snackbar
      await tester.pump(const Duration(seconds: 4));
      await tester.tapAt(canvas.topLeft + local + d);
      await tester.pumpAndSettle();
      final missed =
          find.textContaining('Nothing within reach').evaluate().isNotEmpty;
      if (!missed) return;
    }
    fail('the measure-mode picker never took vertex $name at $local');
  }

  /// Drive the viewer to a completed calibration of [scan] by reference 20 m
  /// over the measured 10 m span (factor exactly 2.0) and return the scan.
  Future<Scan> calibrateByUi(WidgetTester tester, Scan scan) async {
    await tester.pumpWidget(MaterialApp(
      home: ViewerScreen(scan: scan, ar: _StubAr()),
    ),);
    await tester.pumpAndSettle();

    // Enter measure mode (an app-bar icon button, found by its tooltip).
    await tester.tap(find.byTooltip('Measure (tap two points)'));
    await tester.pumpAndSettle();

    // Tap the two projected vertices — the replica of the private camera
    // tells the test where they project on the default framing.
    final canvas = tester.getRect(find.byType(MeshView));
    final cam = _CameraReplica(Size(canvas.width, canvas.height));
    final a = cam.project(vm.Vector3.zero());
    final b = cam.project(vm.Vector3(10, 0, 0));
    expect(a, isNotNull, reason: 'vertex A must project into the canvas');
    expect(b, isNotNull, reason: 'vertex B must project into the canvas');
    await tapVertex(tester, canvas, a!, name: 'A');
    await tapVertex(tester, canvas, b!, name: 'B');
    expect(
      find.textContaining('Measured 10.000 m'),
      findsOneWidget,
      reason: 'both 10 m-apart vertices picked → the calibration bar states '
          'the measured span',
    );

    // Calibrate: the bar's 'Set reference…' opens the dialog; reference 20 m
    // over the measured 10 m → factor exactly 2.
    await tester.tap(find.text('Set reference…'));
    await tester.pumpAndSettle();
    expect(find.text('Set reference distance'), findsOneWidget);
    await tester.enterText(find.byType(TextField), '20');
    await tester.tap(find.widgetWithText(FilledButton, 'Calibrate'));
    await tester.pumpAndSettle();
    expect(scan.calibration, isNotNull,
        reason: 'the calibration must have been applied',);
    expect(scan.calibration!.factor, 2.0);
    return scan;
  }

  group('scale calibration scales a shared mesh/cloud buffer ONCE', () {
    testWidgets('shared-buffer scan: mesh AND cloud exactly ×2',
        (tester) async {
      final scan = await calibrateByUi(tester, sharedBufferScan());
      final before = Float32List.fromList(meshPositions);
      final mesh = scan.mesh.positions;
      final cloud = scan.pointCloud!.positions;
      expect(mesh.length, before.length);
      expect(cloud.length, before.length);
      for (var i = 0; i < before.length; i++) {
        expect(mesh[i], before[i] * 2,
            reason: 'mesh position $i must be exactly twice the original '
                '(got ${mesh[i]}, wanted ${before[i] * 2})',);
        expect(cloud[i], before[i] * 2,
            reason: 'cloud position $i must be exactly twice the original — '
                'the shared buffer must NOT be scaled a second time '
                '(got ${cloud[i]}, wanted ${before[i] * 2})',);
      }
      // The planes move with the geometry …
      expect(scan.planes.single.cx, 2);
      expect(scan.planes.single.polygon[0], 0);
      expect(scan.planes.single.polygon[3], 4); // the 2 m x-edge → 4 m
      // … and the calibration is recorded.
      expect(scan.calibration!.referenceMeters, 20);
      expect(scan.calibration!.measuredMeters, 10);
    });

    testWidgets('fused-voxels scan: both buffers ×2, arrays and origin '
        'untouched', (tester) async {
      final scan = await calibrateByUi(tester, fusedVoxelsScan());
      final cloud = scan.pointCloud!;
      // Both position arrays scaled exactly once.
      expect(scan.mesh.positions.sublist(3), [20, 0, 0]);
      expect(cloud.positions, [2, 2, 2, 4, 2, 2]);
      // The per-point arrays ride through unchanged.
      expect(cloud.colors, [10, 20, 30, 255, 40, 50, 60, 255]);
      expect(cloud.confidence, [0.25, 0.75]);
      expect(cloud.sampleCount, [7, 9]);
      expect(cloud.pointClass, [0, 32]);
      expect(scan.pointCloudOrigin, PointCloudOrigin.fusedVoxels);
    });

    testWidgets('a scan without a cloud calibrates the mesh and keeps the '
        'cloud null', (tester) async {
      final scan = await calibrateByUi(tester, cloudlessScan());
      expect(scan.mesh.positions.sublist(3), [20, 0, 0]);
      expect(scan.pointCloud, isNull);
    });
  });
}
