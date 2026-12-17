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
import 'package:structura/vectorize/plane_objects.dart';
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
  /// [span] is the world x of the mesh's far vertex — 10 m before a
  /// calibration, 20 m after one ×2 calibration — because the private
  /// `_ViewCamera.build` derives its bounds from the CURRENT mesh.
  _CameraReplica(Size size, {double span = 10}) {
    final bounds = (vm.Vector3.zero(), vm.Vector3(span, 0, 0));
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

  /// A fitted wall x = [d] m: unit normal +x (n·x = d), centroid and
  /// outline AWAY from the origin, deterministic [id].
  PrimitiveObject wallAt(double d, String id) => PrimitiveObject(
        id: id,
        cls: VectorClass.wall,
        kind: PrimitiveKind.plane,
        normal: vm.Vector3(1, 0, 0),
        d: d,
        frame: PrimitiveFrame(
          centroid: vm.Vector3(d, 0.5, 0.5),
          basis: [
            vm.Vector3(0, 1, 0),
            vm.Vector3(0, 0, 1),
            vm.Vector3(1, 0, 0),
          ],
        ),
        outline: [
          vm.Vector3(d, 0, 0),
          vm.Vector3(d, 1, 0),
          vm.Vector3(d, 1, 1),
          vm.Vector3(d, 0, 1),
        ],
        inlierCount: 4,
        inlierRatio: 1,
        extentCovered: 1,
        rmsMm: 2,
        confidence: 0.9,
        provisional: false,
        sourcePass: FitSource.finalPass,
        fittedMesh: FittedMesh.processed,
        bboxExtent: vm.Vector3(1, 1, 1),
      );

  /// A fused-voxels scan with planes and — unless [fitted] is false — two
  /// fitted walls at x = 8 m and x = 10 m: offset, centroid and outline all
  /// sit away from the origin, so a calibration that forgets the objects
  /// shows immediately (the outlines would lag 2×/4× behind the mesh).
  Scan objectScan({bool fitted = true}) {
    final mesh = MeshData(
      positions: Float32List.fromList(meshPositions),
      indices: Uint32List.fromList([0, 0, 0]),
    );
    final cloud = PointCloud(
      positions: Float32List.fromList([1, 1, 1, 2, 1, 1]),
      colors: Uint8List.fromList([10, 20, 30, 255, 40, 50, 60, 255]),
    );
    return Scan(
      id: 'scale-calib-objects',
      createdAt: DateTime(2026, 1, 1),
      quality: CaptureQuality.depthFromMotion,
      mesh: mesh,
      pointCloud: cloud,
      pointCloudOrigin: PointCloudOrigin.fusedVoxels,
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
      primitives: fitted
          ? [
              wallAt(8, 'scale-calib-objects-p0'),
              wallAt(10, 'scale-calib-objects-p1'),
            ]
          : null,
    );
  }

  /// Field-by-field comparison of two fitted-object lists: EVERY field must
  /// match (metre values scaled, directions and the fit record unchanged),
  /// within a tight 1e-9 tolerance.
  void expectObjectsScaled(List<PrimitiveObject> got,
      List<PrimitiveObject> want,) {
    expect(got.length, want.length);
    for (var i = 0; i < want.length; i++) {
      final g = got[i], w = want[i];
      void near(double a, double b, String field) =>
          expect(a, closeTo(b, 1e-9), reason: 'object $i: $field');
      expect(g.id, w.id, reason: 'object $i: id');
      expect(g.cls, w.cls, reason: 'object $i: class');
      expect(g.kind, w.kind, reason: 'object $i: kind');
      near(g.d, w.d, 'd');
      near(g.normal.x, w.normal.x, 'normal.x');
      near(g.normal.y, w.normal.y, 'normal.y');
      near(g.normal.z, w.normal.z, 'normal.z');
      near(g.frame.centroid.x, w.frame.centroid.x, 'centroid.x');
      near(g.frame.centroid.y, w.frame.centroid.y, 'centroid.y');
      near(g.frame.centroid.z, w.frame.centroid.z, 'centroid.z');
      for (var b = 0; b < 3; b++) {
        near(g.frame.basis[b].x, w.frame.basis[b].x, 'basis[$b].x');
        near(g.frame.basis[b].y, w.frame.basis[b].y, 'basis[$b].y');
        near(g.frame.basis[b].z, w.frame.basis[b].z, 'basis[$b].z');
      }
      expect(g.outline.length, w.outline.length,
          reason: 'object $i: outline length',);
      for (var p = 0; p < w.outline.length; p++) {
        near(g.outline[p].x, w.outline[p].x, 'outline[$p].x');
        near(g.outline[p].y, w.outline[p].y, 'outline[$p].y');
        near(g.outline[p].z, w.outline[p].z, 'outline[$p].z');
      }
      expect(g.inlierCount, w.inlierCount, reason: 'object $i: inlierCount');
      near(g.inlierRatio, w.inlierRatio, 'inlierRatio');
      near(g.extentCovered, w.extentCovered, 'extentCovered');
      near(g.rmsMm, w.rmsMm, 'rmsMm');
      near(g.confidence, w.confidence, 'confidence');
      expect(g.provisional, w.provisional, reason: 'object $i: provisional');
      expect(g.sourcePass, w.sourcePass, reason: 'object $i: sourcePass');
      expect(g.fittedMesh, w.fittedMesh, reason: 'object $i: fittedMesh');
      near(g.bboxExtent.x, w.bboxExtent.x, 'bboxExtent.x');
      near(g.bboxExtent.y, w.bboxExtent.y, 'bboxExtent.y');
      near(g.bboxExtent.z, w.bboxExtent.z, 'bboxExtent.z');
      expect(g.ripplePeriod, w.ripplePeriod,
          reason: 'object $i: ripplePeriod',);
      expect(g.rippleAmplitude, w.rippleAmplitude,
          reason: 'object $i: rippleAmplitude',);
      expect(g.thicknessMeters, w.thicknessMeters,
          reason: 'object $i: thicknessMeters',);
    }
  }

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
  /// The optional parameters drive a SECOND calibration of the same, now
  /// scaled, scan: [span] is vertex B's world x in the CURRENT state,
  /// [measuredMeters]/[referenceMeters] the numbers of that round,
  /// [enterMeasureMode] false when the viewer never left measure mode.
  Future<Scan> calibrateByUi(
    WidgetTester tester,
    Scan scan, {
    double span = 10,
    double measuredMeters = 10,
    double referenceMeters = 20,
    double factor = 2.0,
    bool enterMeasureMode = true,
  }) async {
    await tester.pumpWidget(MaterialApp(
      home: ViewerScreen(scan: scan, ar: _StubAr()),
    ),);
    await tester.pumpAndSettle();

    // Enter measure mode (an app-bar icon button, found by its tooltip).
    if (enterMeasureMode) {
      await tester.tap(find.byTooltip('Measure (tap two points)'));
      await tester.pumpAndSettle();
    }

    // Tap the two projected vertices — the replica of the private camera
    // tells the test where they project on the default framing.
    final canvas = tester.getRect(find.byType(MeshView));
    final cam = _CameraReplica(Size(canvas.width, canvas.height), span: span);
    final a = cam.project(vm.Vector3.zero());
    final b = cam.project(vm.Vector3(span, 0, 0));
    expect(a, isNotNull, reason: 'vertex A must project into the canvas');
    expect(b, isNotNull, reason: 'vertex B must project into the canvas');
    await tapVertex(tester, canvas, a!, name: 'A');
    await tapVertex(tester, canvas, b!, name: 'B');
    // The calibration bar is up. Its headline differs once a calibration is
    // already recorded (it then states the applied correction instead of
    // the measured span — a SECOND calibration's case), so the bar's
    // presence is asserted through its unique action and the measured
    // value through the dialog's own sentence below.
    expect(find.text('Set reference…'), findsOneWidget,
        reason: 'both vertices picked → the calibration bar states the '
            'measured span',);

    // Calibrate: the bar's 'Set reference…' opens the dialog; reference 20 m
    // over the measured 10 m → factor exactly 2.
    await tester.tap(find.text('Set reference…'));
    await tester.pumpAndSettle();
    expect(find.text('Set reference distance'), findsOneWidget);
    expect(
      find.textContaining(
          'You measured ${measuredMeters.toStringAsFixed(3)} m',),
      findsOneWidget,
      reason: 'the dialog must name the span this round measured',);
    await tester.enterText(find.byType(TextField), '$referenceMeters');
    await tester.tap(find.widgetWithText(FilledButton, 'Calibrate'));
    await tester.pumpAndSettle();
    expect(scan.calibration, isNotNull,
        reason: 'the calibration must have been applied',);
    expect(scan.calibration!.factor, factor);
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

  group('a calibration reaches the fitted objects (W-1)', () {
    testWidgets('fitted objects scale with the geometry on screen AND on '
        'disk; a second calibration applies each factor once', (tester) async {
      final original = objectScan();
      // The expected states, captured from the pristine scan BEFORE the
      // viewer touches it (scaledBy is pure): after ONE ×2 and after TWO.
      final expected1 = original.scaledBy(2.0).primitives!;
      final expected2 = [
        for (final o in expected1) o.scaledBy(2.0),
      ];

      final scan = await calibrateByUi(tester, original);

      // a. On screen: exactly scaledBy(2.0), field by field — plus
      //    hand-computed spot checks (offset, centroid, outline's first
      //    point) with a tight tolerance.
      expect(scan.primitives, isNotNull,
          reason: 'the calibration must hand the scaled objects to the '
              'scan — unscaled outlines would lag behind the scaled '
              'cloud on screen, in the claims, in the exports and on '
              'disk',);
      expectObjectsScaled(scan.primitives!, expected1);
      expect(scan.primitives![0].d, closeTo(16, 1e-9),
          reason: 'wall fitted at x = 8 m must sit at 16 m after ×2',);
      expect(scan.primitives![1].d, closeTo(20, 1e-9),
          reason: 'wall fitted at x = 10 m must sit at 20 m after ×2',);
      expect(scan.primitives![1].frame.centroid.x, closeTo(20, 1e-9),
          reason: 'the centroid must move with the geometry',);
      expect(scan.primitives![1].outline.first.x, closeTo(20, 1e-9),
          reason: 'the outline must move with the geometry',);
      expect(scan.primitives![1].rmsMm, 2,
          reason: 'the fit record (rmsMm) never scales',);

      // b. On disk: the save that follows the calibration (viewer's
      //    _calibrateScale → ScanStore.save) wrote the SCALED objects into
      //    the sidecar. scan.json — written AFTER the sidecar — is the
      //    completeness marker, so once it exists the sidecar is whole.
      await tester.runAsync(() async {
        Scan? reloaded;
        for (var i = 0; i < 100; i++) {
          await tester.pump(const Duration(milliseconds: 50));
          await Future<void>.delayed(const Duration(milliseconds: 25));
          if (await ScanStore.scanExists(scan.id)) {
            reloaded = await ScanStore.load(scan.id);
            break;
          }
        }
        expect(reloaded, isNotNull,
            reason: 'the save that follows a calibration must complete',);
        expect(reloaded!.primitives, isNotNull,
            reason: 'the saved sidecar must hold the objects',);
        expectObjectsScaled(reloaded.primitives!, scan.primitives!);
      });

      // d. A SECOND calibration scales from the NEW state: each factor
      //    applied exactly ONCE — the objects land at ×4 of the original,
      //    aligned with the mesh span (0→40 m), never ×2 (forgotten) and
      //    never ×8 (double-applied).
      final after2 = await calibrateByUi(
        tester,
        scan,
        span: 20,
        measuredMeters: 20,
        referenceMeters: 40,
        enterMeasureMode: false,
      );
      expect(after2.mesh.positions.sublist(3), [40, 0, 0],
          reason: 'the second calibration must scale the mesh from its '
              'current state',);
      expectObjectsScaled(after2.primitives!, expected2);
      expect(after2.primitives![0].d, closeTo(32, 1e-9),
          reason: '8 m → 16 m → 32 m: each ×2 applied exactly once',);
      expect(after2.primitives![1].d, closeTo(40, 1e-9),
          reason: '10 m → 20 m → 40 m: the objects track the mesh span',);
    });

    testWidgets('a scan without objects stays without them (null stays '
        'null)', (tester) async {
      final scan = await calibrateByUi(tester, objectScan(fitted: false));
      // In memory …
      expect(scan.primitives, isNull);
      // … and on disk.
      await tester.runAsync(() async {
        Scan? reloaded;
        for (var i = 0; i < 100; i++) {
          await tester.pump(const Duration(milliseconds: 50));
          await Future<void>.delayed(const Duration(milliseconds: 25));
          if (await ScanStore.scanExists(scan.id)) {
            reloaded = await ScanStore.load(scan.id);
            break;
          }
        }
        expect(reloaded, isNotNull,
            reason: 'the save that follows a calibration must complete',);
        expect(reloaded!.primitives, isNull);
      });
    });
  });
}
