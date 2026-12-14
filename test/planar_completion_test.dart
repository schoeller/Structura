/// Guards the viewer-only planar completion (inferred flat surfaces over the
/// fitted plane objects so scan gaps are visible): the overlay geometry is
/// built from the fitted objects (and only from them), the switch exists, is
/// OFF by default and disabled with an honest reason when no planes were
/// fitted, the caption labels the inference while it is on — and nothing is
/// persisted: the scan's mesh bytes, the sidecar JSON and the produced export
/// bytes are identical with the switch off and on.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/ar/ar_service.dart';
import 'package:structura/model/scan.dart';
import 'package:structura/ui/mesh_render.dart' show MeshFrame, ShadeMode;
import 'package:structura/ui/mesh_view.dart';
import 'package:structura/ui/planar_completion.dart';
import 'package:structura/ui/viewer_screen.dart';
import 'package:structura/vectorize/plane_objects.dart';
import 'package:vector_math/vector_math_64.dart' as vm;

// ── fixtures ────────────────────────────────────────────────────────────────
// Two fitted plane objects: a 4-point wall outline on the plane x = 2 and a
// 5-point floor outline on the plane y = 0.

PrimitiveObject _planeObject({
  required String id,
  required vm.Vector3 normal,
  required double d,
  required List<vm.Vector3> outline,
}) {
  final centroid = outline.isEmpty
      ? vm.Vector3.zero()
      : outline.fold(vm.Vector3.zero(), (s, p) => s + p) *
          (1 / outline.length);
  return PrimitiveObject(
    id: id,
    cls: VectorClass.unclassifiedPlane,
    kind: PrimitiveKind.plane,
    normal: normal.normalized(),
    d: d,
    frame: PrimitiveFrame.fromNormal(normal, centroid),
    outline: outline,
    inlierCount: 42,
    inlierRatio: 0.6,
    extentCovered: 0.5,
    rmsMm: 2.0,
    confidence: 0.55,
    provisional: false,
    sourcePass: FitSource.finalPass,
    fittedMesh: FittedMesh.processed,
    bboxExtent: vm.Vector3(1, 2, 0.03),
  );
}

final wallObject = _planeObject(
  id: 'p0',
  normal: vm.Vector3(1, 0, 0),
  d: 2,
  outline: [
    vm.Vector3(2, 0, 0),
    vm.Vector3(2, 0, 3),
    vm.Vector3(2, 2.5, 3),
    vm.Vector3(2, 2.5, 0),
  ],
);

final floorObject = _planeObject(
  id: 'p1',
  normal: vm.Vector3(0, 1, 0),
  d: 0,
  outline: [
    vm.Vector3(0, 0, 0),
    vm.Vector3(4, 0, 0),
    vm.Vector3(4, 0, 5),
    vm.Vector3(2, 0, 6),
    vm.Vector3(0, 0, 5),
  ],
);

Scan _scan({bool withPrimitives = true}) => Scan(
      id: 'planar-completion-test',
      createdAt: DateTime(2026, 1, 1),
      quality: CaptureQuality.depthFromMotion,
      name: 'Planar Completion Probe',
      mesh: MeshData(
        positions: Float32List.fromList(
          [0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1],
        ),
        indices: Uint32List.fromList([0, 1, 2, 0, 1, 3]),
      ),
      pointCloud: PointCloud(
        positions: Float32List.fromList([0, 0, 0, 1, 0, 0, 0, 1, 0]),
      ),
    )..primitives = withPrimitives ? [wallObject, floorObject] : null;

MeshFrame _frame(Size size) => MeshFrame.build(
      boundsMin: vm.Vector3(0, 0, 0),
      boundsMax: vm.Vector3(4, 3, 5),
      size: size,
      yaw: 0.6,
      pitch: 0.5,
      distance: 1.0,
      pan: vm.Vector2.zero(),
    );

/// A point well behind the orbit camera for [_frame]: past the eye along the
/// eye direction (this projection rejects clip-w ≤ 0, and w = −z_view flips
/// sign exactly behind the camera).
vm.Vector3 _behindEye() {
  const yaw = 0.6, pitch = 0.5;
  final eyeDir = vm.Vector3(
    math.cos(pitch) * math.sin(yaw),
    math.sin(pitch),
    math.cos(pitch) * math.cos(yaw),
  );
  return vm.Vector3(2, 1.5, 2.5) + eyeDir * 1000.0;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('completion geometry from the fitted objects', () {
    test('one surface per object: each outline fans into its triangles', () {
      final wallTris = planarCompletionTriangles(wallObject);
      expect(wallTris, hasLength(2), reason: '4-point outline → 2 triangles');
      final floorTris = planarCompletionTriangles(floorObject);
      expect(floorTris, hasLength(3), reason: '5-point outline → 3 triangles');
      // count equals the number of objects × their fan slices
      expect(
        [
          for (final o in [wallObject, floorObject])
            ...planarCompletionTriangles(o),
        ],
        hasLength(5),
      );
    });

    test('every triangle lies on its object plane and reuses outline vertices',
        () {
      for (final o in [wallObject, floorObject]) {
        for (final (a, b, c) in planarCompletionTriangles(o)) {
          for (final v in [a, b, c]) {
            expect(
              v.dot(o.normal),
              closeTo(o.d, 1e-6),
              reason: 'on the fitted plane n·x = d',
            );
            expect(
              o.outline.any((p) => (p - v).length < 1e-9),
              isTrue,
              reason: 'vertices come from the outline, never invented',
            );
          }
        }
      }
    });

    test('degenerate outlines produce nothing', () {
      final twoPoint = _planeObject(
        id: 'p2',
        normal: vm.Vector3(0, 1, 0),
        d: 0,
        outline: [vm.Vector3(0, 0, 0), vm.Vector3(1, 0, 0)],
      );
      expect(planarCompletionTriangles(twoPoint), isEmpty);
      final allDuplicate = _planeObject(
        id: 'p3',
        normal: vm.Vector3(0, 1, 0),
        d: 0,
        outline: [
          vm.Vector3(0, 0, 0),
          vm.Vector3(0, 0, 0),
          vm.Vector3(0, 0, 0),
        ],
      );
      expect(planarCompletionTriangles(allDuplicate), isEmpty);
    });

    test('polygon projection: every outline point, or null once one is '
        'behind the camera (no wrapped polygon)', () {
      final frame = _frame(const Size(600, 600));
      final poly = planarCompletionPolygon(wallObject, frame.project)!;
      expect(poly, hasLength(wallObject.outline.length));

      final behind = _planeObject(
        id: 'p4',
        normal: vm.Vector3(0, 1, 0),
        d: 0,
        outline: [
          vm.Vector3(0, 0, 0),
          vm.Vector3(1, 0, 0),
          vm.Vector3(1, 0, 1),
          _behindEye(),
        ],
      );
      expect(planarCompletionPolygon(behind, frame.project), isNull);
    });

    test('painting draws a translucent fill plus a solid outline', () async {
      final rec = ui.PictureRecorder();
      paintPlanarCompletion(
        ui.Canvas(rec),
        [wallObject, floorObject],
        _frame(const Size(256, 256)),
      );
      final img = await rec.endRecording().toImage(256, 256);
      final px = (await img.toByteData(format: ui.ImageByteFormat.rawRgba))!
          .buffer
          .asUint8List();
      var translucentViolet = 0;
      var solidOutline = 0;
      for (var p = 0; p < px.length; p += 4) {
        final a = px[p + 3], r = px[p], g = px[p + 1], b = px[p + 2];
        // premultiplied violet (0x9C4DFF): blue > red > green
        if (b > r && r > g) {
          if (a > 8 && a < 128) translucentViolet++;
          if (a >= 200) solidOutline++;
        }
      }
      expect(
        translucentViolet,
        greaterThan(0),
        reason: 'low-opacity fill present (scanned surface reads through)',
      );
      expect(solidOutline, greaterThan(0), reason: 'outline drawn');
    });
  });

  group('viewer switch', () {
    testWidgets('exists, labelled, OFF by default; caption hidden while off',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: ViewerScreen(
            scan: _scan(),
            ar: _StubAr(ArAvailability.supported),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final tile = tester.widget<Switch>(find.byType(Switch));
      expect(tile.value, isFalse, reason: 'default OFF');
      expect(find.text(planarCompletionLabel), findsOneWidget);
      expect(find.text(planarCompletionCaption), findsNothing);
    });

    testWidgets('enabling draws surfaces and shows the always-visible caption',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: ViewerScreen(
            scan: _scan(),
            ar: _StubAr(ArAvailability.supported),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byType(Switch));
      await tester.tap(find.byType(Switch));
      await tester.pumpAndSettle();
      expect(
        tester.widget<Switch>(find.byType(Switch)).value,
        isTrue,
      );
      expect(find.text(planarCompletionCaption), findsOneWidget);
    });

    testWidgets('disabled without fitted planes, with the honest reason',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: ViewerScreen(
            scan: _scan(withPrimitives: false),
            ar: _StubAr(ArAvailability.supported),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final tile = tester.widget<Switch>(find.byType(Switch));
      expect(tile.onChanged, isNull, reason: 'no planes → nothing to complete');
      expect(find.textContaining(planarCompletionNoPlanesReason), findsOneWidget);
    });

    testWidgets('MeshView paints the completion without errors in every mode',
        (tester) async {
      for (final mode in ShadeMode.values) {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: MeshView(
                scan: _scan(),
                mode: mode,
                planarCompletion: true,
                completionObjects: [wallObject, floorObject],
              ),
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull, reason: 'mode ${mode.label}');
      }
    });
  });

  group('nothing is persisted or exported', () {
    late Directory tmp;
    final sharedCalls = <Map<String, dynamic>>[];

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('structura-completion-test');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        ..setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async =>
              call.method == 'getTemporaryDirectory' ? tmp.path : null,
        )
        ..setMockMethodCallHandler(
          const MethodChannel('dev.fluttercommunity.plus/share'),
          (call) async {
            sharedCalls.add((call.arguments! as Map).cast<String, dynamic>());
            return 'dev.fluttercommunity.plus/share/unavailable';
          },
        );
    });

    tearDown(() async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        ..setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          null,
        )
        ..setMockMethodCallHandler(
          const MethodChannel('dev.fluttercommunity.plus/share'),
          null,
        );
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    /// Open the export sheet from the already-pumped viewer, share [option],
    /// and return the produced file's bytes.
    Future<Uint8List> exportViaSheet(WidgetTester tester, String option) async {
      sharedCalls.clear();
      await tester.ensureVisible(find.text('Export'));
      await tester.tap(find.text('Export'));
      await tester.pumpAndSettle();
      expect(find.text('Export to…'), findsOneWidget);
      await tester.tap(find.text(option));
      await tester.pumpAndSettle();
      // The export chain interleaves fake-time platform round-trips with REAL
      // file I/O — alternate fake pumps and real-time windows until the share
      // mock records the produced file (same pattern as viewer_export_test).
      await tester.runAsync(() async {
        var waited = 0;
        while (sharedCalls.isEmpty && waited < 400) {
          await tester.pump(const Duration(milliseconds: 50));
          await Future<void>.delayed(const Duration(milliseconds: 25));
          waited++;
        }
      });
      await tester.pumpAndSettle();
      expect(sharedCalls, isNotEmpty, reason: 'tapping "$option" must share');
      final path = (sharedCalls.first['paths']! as List).first as String;
      late Uint8List bytes;
      await tester.runAsync(() async {
        bytes = await File(path).readAsBytes();
      });
      return bytes;
    }

    testWidgets('mesh bytes, sidecar JSON and export bytes are identical '
        'with the switch off and on', (tester) async {
      final scan = _scan();
      Uint8List meshBytes() =>
          Uint8List.fromList(scan.mesh.positions.buffer.asUint8List());
      Uint8List indexBytes() =>
          Uint8List.fromList(scan.mesh.indices.buffer.asUint8List());
      String sidecarJson() =>
          json.encode(scan.primitives!.map((o) => o.toJson()).toList());
      final meshOff = meshBytes();
      final indexOff = indexBytes();
      final sidecarOff = sidecarJson();

      await tester.pumpWidget(
        MaterialApp(
          home: ViewerScreen(
            scan: scan,
            ar: _StubAr(ArAvailability.supported),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final objOff = await exportViaSheet(tester, 'OBJ (Blender / CAD)');
      final plyOff = await exportViaSheet(tester, 'PLY (point cloud / MeshLab)');

      await tester.ensureVisible(find.byType(Switch));
      await tester.tap(find.byType(Switch));
      await tester.pumpAndSettle();
      expect(
        tester.widget<Switch>(find.byType(Switch)).value,
        isTrue,
      );

      // The toggle changed no scan bytes: mesh, indices and the sidecar
      // payload are untouched (completion is paint-only).
      expect(meshBytes(), meshOff, reason: 'mesh bytes unchanged');
      expect(indexBytes(), indexOff, reason: 'index bytes unchanged');
      expect(sidecarJson(), sidecarOff, reason: 'primitives.json unchanged');

      final objOn = await exportViaSheet(tester, 'OBJ (Blender / CAD)');
      final plyOn = await exportViaSheet(tester, 'PLY (point cloud / MeshLab)');

      expect(objOn, objOff, reason: 'OBJ bytes identical with completion on');
      expect(plyOn, plyOff, reason: 'PLY bytes identical with completion on');
    });
  });
}

/// A stub AR service: availability comes from the test, every call is recorded.
class _StubAr extends ArService {
  _StubAr(this.availability);
  final ArAvailability availability;
  final List<Scan> viewCalls = [];

  @override
  Future<ArAvailability> checkAvailability(Scan scan) async => availability;

  @override
  Future<bool> isSupported() async => availability.supported;

  @override
  Future<void> viewInAR(Scan scan) async {
    viewCalls.add(scan);
  }
}
