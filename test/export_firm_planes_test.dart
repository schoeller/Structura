// I07 / R20: the CAD/BIM plane deliverables (DXF, IFC) export the FIRM fitted
// planes by default; doubtful planes are written only on request — DXF on the
// separate STRUCTURA_DOUBTFUL layer, IFC with a standing/reason property set —
// so they cannot be confused with the firm deliverable. The firm/doubtful rule
// is lib/vectorize/persistence.dart's planeStanding (≥1000 inlier points and
// confidence ≥0.25, R13). Objects without a standing (provisional live fits)
// and scans without fitted objects (legacy detected-plane paths) behave
// exactly as before.
//
// The golden digests below were captured from the PRE-change encoders
// (origin/main, before the doubtful-plane default) on this file's
// deterministic fixtures: a firm-only set still exports byte-for-byte as
// before. Regenerate by checking out that commit and printing the digests.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:structura/ar/ar_service.dart';
import 'package:structura/export/export_service.dart';
import 'package:structura/export/exporters.dart';
import 'package:structura/export/ifc_exporter.dart';
import 'package:structura/model/scan.dart';
import 'package:structura/ui/export_location_sheet.dart';
import 'package:structura/ui/viewer_screen.dart';
import 'package:structura/vectorize/persistence.dart';
import 'package:structura/vectorize/plane_objects.dart';
import 'package:vector_math/vector_math_64.dart';

// ── fixtures ────────────────────────────────────────────────────────────────

/// A fitted plane object with controlled standing facts: [firm] makes it
/// stand firm (2400 inliers, confidence 0.5 — R13 thresholds), otherwise it
/// stands doubtful (120 inliers → "only 120 points").
PrimitiveObject obj(
  String id, {
  required VectorClass cls,
  required bool firm,
  bool provisional = false,
}) {
  final inliers = firm ? 2400 : 120;
  final confidence = firm ? 0.5 : 0.1;
  return PrimitiveObject(
    id: id,
    cls: cls,
    kind: PrimitiveKind.plane,
    normal: Vector3(0, 0, 1),
    d: 0,
    frame: PrimitiveFrame.fromNormal(Vector3(0, 0, 1), Vector3.zero()),
    outline: [
      Vector3(-1, -1, 0),
      Vector3(1, -1, 0),
      Vector3(1, 1, 0),
      Vector3(-1, 1, 0),
    ],
    inlierCount: inliers,
    inlierRatio: 0.9,
    extentCovered: 0.9,
    rmsMm: 1,
    confidence: confidence,
    provisional: provisional,
    sourcePass: FitSource.finalPass,
    fittedMesh: FittedMesh.processed,
    bboxExtent: Vector3(2, 2, 0.01),
  );
}

/// Two firm objects (ground + wall). The doubtful objects in the mixed sets
/// are always APPENDED, so the firm objects keep their indices/GUIDs and the
/// default output must equal this set's byte for byte.
List<PrimitiveObject> firmOnly() => [
      obj('f-ground', cls: VectorClass.ground, firm: true),
      obj('f-wall', cls: VectorClass.wall, firm: true),
    ];

/// Firm objects plus two doubtful ones (wall, ground).
List<PrimitiveObject> mixedWithDoubtful() => [
      ...firmOnly(),
      obj('d-wall', cls: VectorClass.wall, firm: false),
      obj('d-ground', cls: VectorClass.ground, firm: false),
    ];

/// A legacy detected-plane record (with outline) and one without.
const wallPlane = ScanPlaneInfo(
  type: 'VERTICAL',
  cx: 1,
  cy: 1.2,
  cz: 0,
  nx: 0,
  ny: 0,
  nz: 1,
  extentX: 2.0,
  extentZ: 0.1,
  polygonVertices: 4,
  polygon: [
    0, 0.2, 0, //
    2, 0.2, 0,
    2, 2.2, 0,
    0, 2.2, 0,
  ],
);

const legacyPlane = ScanPlaneInfo(
  type: 'HORIZONTAL_UPWARD',
  cx: 0,
  cy: 0,
  cz: 0,
  nx: 0,
  ny: 1,
  nz: 0,
  extentX: 1.0,
  extentZ: 1.0,
  polygonVertices: 4,
);

Scan scanWith(
  List<PrimitiveObject>? primitives, {
  List<ScanPlaneInfo> planes = const [],
}) =>
    Scan(
      id: 'firm-planes-test',
      createdAt: DateTime.utc(2026, 1, 1, 12, 30),
      quality: CaptureQuality.lidar,
      name: 'Firm planes probe',
      mesh: MeshData(positions: Float32List(0), indices: Uint32List(0)),
      planes: planes,
      primitives: primitives,
    );

// ── DXF record parsing (same helpers as test/exporters_test.dart) ───────────

List<(int, String)> _dxfPairs(String dxf) {
  final lines = dxf.split('\n');
  final pairs = <(int, String)>[];
  for (var i = 0; i + 1 < lines.length; i += 2) {
    pairs.add((int.parse(lines[i]), lines[i + 1]));
  }
  return pairs;
}

List<(String, List<(int, String)>)> _dxfRecords(String dxf) {
  final records = <(String, List<(int, String)>)>[];
  for (final p in _dxfPairs(dxf)) {
    if (p.$1 == 0) {
      records.add((p.$2, []));
    } else {
      records.last.$2.add(p);
    }
  }
  return records;
}

String _group(List<(int, String)> pairs, int code) =>
    pairs.firstWhere((p) => p.$1 == code).$2;

/// The layer (group 8) of every POLYLINE entity, in file order.
List<String> _polylineLayers(String dxf) => [
      for (final r in _dxfRecords(dxf))
        if (r.$1 == 'POLYLINE') _group(r.$2, 8),
    ];

/// The names in the LAYER table.
Set<String> _definedLayers(String dxf) => {
      for (final r in _dxfRecords(dxf))
        if (r.$1 == 'LAYER') _group(r.$2, 2),
    };

// ── IFC STEP line helpers ────────────────────────────────────────────────────

String _ifcText(Scan scan, {bool includeDoubtful = false}) =>
    utf8.decode(encodeIfcPlanes(scan, includeDoubtful: includeDoubtful));

/// The `#N` entity id of the STEP line carrying [needle].
String _entityIdOf(String text, String needle) {
  final line = text.split('\n').firstWhere((l) => l.contains(needle));
  return line.substring(0, line.indexOf('='));
}

/// The related-element ids of every standing IfcRelDefinesByProperties.
List<String> _standingRelTargets(String text) => RegExp(
      r"IFCRELDEFINESBYPROPERTIES\('[^']+',\$,'Standing',\$,\(#(\d+)\)",
    )
        .allMatches(text)
        .map((m) => m.group(1)!)
        .toList();

void main() {
  group('standing derivations (the firm/doubtful rule under test)', () {
    test('firm / doubtful / provisional per planeStanding (R13)', () {
      expect(
        planeStanding(obj('a', cls: VectorClass.wall, firm: true)),
        PlaneStanding.firm,
      );
      final doubtful = obj('b', cls: VectorClass.wall, firm: false);
      expect(planeStanding(doubtful), PlaneStanding.doubtful);
      expect(
        planeStandingDoubtReason(doubtful),
        'only 120 points',
        reason: 'sub-threshold points dominate the reason',
      );
      expect(
        planeStanding(
          obj(
            'c',
            cls: VectorClass.wall,
            firm: true,
            provisional: true,
          ),
        ),
        isNull,
        reason: 'provisional objects carry no standing — written as before',
      );
    });
  });

  group('DXF: firm planes by default (R20)', () {
    test('firm-only set is byte-for-byte the old output', () {
      final dxf = MeshExporters.encodeDxfVectorObjects(firmOnly());
      expect(
        sha256.convert(utf8.encode(dxf)).toString(),
        '4d7b5d6a73eb5d4a4a199b3554ee70e5e1b1167934c83df66d4911edda2135a0',
        reason: 'digest captured from the pre-change encoder (origin/main)',
      );
    });

    test('default: doubtful objects are omitted (count check)', () {
      final dxf = MeshExporters.encodeDxfVectorObjects(mixedWithDoubtful());
      expect(
        _polylineLayers(dxf),
        [
          'STRUCTURAVECTOR_GROUND',
          'STRUCTURAVECTOR_WALL',
        ],
        reason: 'only the 2 firm objects are written',
      );
      expect(dxf, isNot(contains('STRUCTURA_DOUBTFUL')));
      expect(_definedLayers(dxf), {
        'STRUCTURAVECTOR_GROUND',
        'STRUCTURAVECTOR_WALL',
      });
    });

    test('default output equals the old output over the firm subset', () {
      expect(
        MeshExporters.encodeDxfVectorObjects(mixedWithDoubtful()),
        MeshExporters.encodeDxfVectorObjects(firmOnly()),
      );
    });

    test('opted-in: doubtful objects land ONLY on STRUCTURA_DOUBTFUL', () {
      final dxf = MeshExporters.encodeDxfVectorObjects(
        mixedWithDoubtful(),
        includeDoubtful: true,
      );
      expect(
        _polylineLayers(dxf),
        [
          'STRUCTURAVECTOR_GROUND',
          'STRUCTURAVECTOR_WALL',
          'STRUCTURA_DOUBTFUL',
          'STRUCTURA_DOUBTFUL',
        ],
        reason: 'firm objects keep their class layers, doubtful planes get '
            'the one separate layer — never a class layer',
      );
      // Every record of a doubtful outline (VERTEX flags, SEQEND) names the
      // same separate layer.
      final seqendLayers = [
        for (final r in _dxfRecords(dxf))
          if (r.$1 == 'SEQEND') _group(r.$2, 8),
      ];
      expect(
        seqendLayers.where((l) => l == 'STRUCTURA_DOUBTFUL'),
        hasLength(2),
      );
      // The LAYER table defines every referenced layer (strict R12 readers).
      expect(_definedLayers(dxf), contains('STRUCTURA_DOUBTFUL'));
      final referenced = {
        for (final r in _dxfRecords(dxf))
          if (r.$1 != 'LAYER' && r.$1 != 'TABLE')
            for (final p in r.$2)
              if (p.$1 == 8) p.$2,
      };
      expect(_definedLayers(dxf).containsAll(referenced), isTrue);
    });

    test('provisional objects (no standing) are written as before', () {
      final objects = [
        obj('p-ground', cls: VectorClass.ground, firm: true, provisional: true),
      ];
      final dxf = MeshExporters.encodeDxfVectorObjects(objects);
      expect(
        _polylineLayers(dxf),
        ['STRUCTURAVECTOR_GROUND'],
        reason: 'no standing → the historical class layer',
      );
      expect(dxf, isNot(contains('STRUCTURA_DOUBTFUL')));
      // And includeDoubtful changes nothing for them.
      expect(
        MeshExporters.encodeDxfVectorObjects(objects, includeDoubtful: true),
        dxf,
      );
    });

    test('legacy path (no fitted objects) is unchanged, flag or not', () {
      final legacy = scanWith(null, planes: [wallPlane, legacyPlane]);
      expect(
        MeshExporters.encodeDxfForScan(legacy),
        MeshExporters.encodeDxfPlanes([wallPlane, legacyPlane]),
      );
      expect(
        MeshExporters.encodeDxfForScan(legacy, includeDoubtful: true),
        MeshExporters.encodeDxfPlanes([wallPlane, legacyPlane]),
      );
    });
  });

  group('IFC: firm planes by default (R20)', () {
    test('firm-only set is byte-for-byte the old output', () {
      final ifc = encodeIfcPlanes(scanWith(firmOnly()));
      expect(
        sha256.convert(ifc).toString(),
        'ffe523823319f75907c1494fd6b382311ea45970f73235cd2dfde2ea35367e49',
        reason: 'digest captured from the pre-change encoder (origin/main)',
      );
    });

    test('default: doubtful objects are omitted (count check)', () {
      final t = _ifcText(scanWith(mixedWithDoubtful()));
      expect('IFCSLAB('.allMatches(t).length, 1, reason: 'firm ground only');
      expect('IFCWALL('.allMatches(t).length, 1, reason: 'firm wall only');
      expect('IFCFACETEDBREP('.allMatches(t).length, 2);
      expect(t, isNot(contains('IFCPROPERTYSET(')));
      expect(t, isNot(contains("'Standing'")));
      expect(t, isNot(contains('d-wall')));
      expect(t, isNot(contains('d-ground')));
    });

    test('default output equals the old output over the firm subset', () {
      expect(
        _ifcText(scanWith(mixedWithDoubtful())),
        _ifcText(scanWith(firmOnly())),
        reason: 'doubtful objects are appended, so firm ids/GUIDs are '
            'unchanged and the default file is byte-identical',
      );
    });

    test('opted-in: doubtful elements carry the standing property ONLY', () {
      final t = _ifcText(
        scanWith(mixedWithDoubtful()),
        includeDoubtful: true,
      );
      // All four elements are written, doubtful ones keep their class keyword.
      expect('IFCSLAB('.allMatches(t).length, 2);
      expect('IFCWALL('.allMatches(t).length, 2);
      expect('IFCFACETEDBREP('.allMatches(t).length, 4);
      // One property set per doubtful element — and only for doubtful ones.
      expect('IFCPROPERTYSET('.allMatches(t).length, 2);
      expect(
        "IFCPROPERTYSINGLEVALUE('Standing',\$,IFCLABEL('doubtful'),\$)"
            .allMatches(t)
            .length,
        2,
      );
      expect(
        "IFCPROPERTYSINGLEVALUE('DoubtReason',\$,IFCLABEL('only 120 points'),\$)"
            .allMatches(t)
            .length,
        2,
        reason: 'the dominating reason travels with the standing',
      );
      expect(t, contains("'Structura plane standing'"));
      final targets = _standingRelTargets(t);
      expect(targets, hasLength(2));
      // NB: the vector elements' Tag is written unquoted in the STEP file
      // (pre-existing writer behaviour, kept byte-for-byte) — the needles
      // below match that form.
      expect(
        targets,
        containsAll([
          _entityIdOf(t, 'd-wall').substring(1),
          _entityIdOf(t, 'd-ground').substring(1),
        ]),
        reason: 'the standing rels reference exactly the doubtful elements',
      );
      final firmIds = [
        _entityIdOf(t, 'f-ground').substring(1),
        _entityIdOf(t, 'f-wall').substring(1),
      ];
      for (final id in firmIds) {
        expect(
          targets,
          isNot(contains(id)),
          reason: 'firm elements carry no standing property',
        );
      }
    });

    test('provisional objects are written as before, without properties', () {
      final objects = [
        obj('p-wall', cls: VectorClass.wall, firm: true, provisional: true),
      ];
      final t = _ifcText(scanWith(objects));
      expect('IFCWALL('.allMatches(t).length, 1);
      expect(t, isNot(contains('IFCPROPERTYSET(')));
      // includeDoubtful alone changes nothing for them.
      expect(
        _ifcText(scanWith(objects), includeDoubtful: true),
        t,
      );
    });

    test('legacy path (no fitted objects) is unchanged, flag or not', () {
      final legacy = scanWith(null, planes: [wallPlane, legacyPlane]);
      expect(
        _ifcText(legacy, includeDoubtful: true),
        _ifcText(legacy),
        reason: 'detected planes carry no standing — the flag is a no-op',
      );
      expect('IFCBUILDINGELEMENTPROXY('.allMatches(_ifcText(legacy)).length, 2);
    });
  });

  group('export sheet summary line (R20)', () {
    test('mixed set: firm written + doubtful left out', () {
      expect(
        ExportService.planeExportSummary(
          scanWith(mixedWithDoubtful()),
          ExportFormat.dxf,
        ),
        'DXF: 2 firm planes; 2 doubtful planes not exported',
      );
      expect(
        ExportService.planeExportSummary(
          scanWith(mixedWithDoubtful()),
          ExportFormat.ifc,
        ),
        'IFC: 2 firm planes; 2 doubtful planes not exported',
      );
    });

    test('singular wording', () {
      final objects = [
        obj('f-ground', cls: VectorClass.ground, firm: true),
        obj('d-wall', cls: VectorClass.wall, firm: false),
      ];
      expect(
        ExportService.planeExportSummary(scanWith(objects), ExportFormat.dxf),
        'DXF: 1 firm plane; 1 doubtful plane not exported',
      );
    });

    test('firm-only: no doubtful clause', () {
      expect(
        ExportService.planeExportSummary(scanWith(firmOnly()), ExportFormat.dxf),
        'DXF: 2 firm planes',
      );
    });

    test('provisional planes are named in the written count', () {
      final objects = [
        obj('f-ground', cls: VectorClass.ground, firm: true),
        obj('p-wall', cls: VectorClass.wall, firm: true, provisional: true),
        obj('d-ground', cls: VectorClass.ground, firm: false),
      ];
      expect(
        ExportService.planeExportSummary(scanWith(objects), ExportFormat.dxf),
        'DXF: 1 firm plane, 1 provisional plane; 1 doubtful plane not exported',
      );
    });

    test('all-doubtful: honest zero', () {
      final objects = [
        obj('d-wall', cls: VectorClass.wall, firm: false),
        obj('d-ground', cls: VectorClass.ground, firm: false),
      ];
      expect(
        ExportService.planeExportSummary(scanWith(objects), ExportFormat.ifc),
        'IFC: 0 firm planes; 2 doubtful planes not exported',
      );
    });

    test('legacy planes: plain count (no standing exists)', () {
      final legacy = scanWith(null, planes: [wallPlane, legacyPlane]);
      expect(
        ExportService.planeExportSummary(legacy, ExportFormat.dxf),
        'DXF: 2 planes',
      );
      expect(
        ExportService.planeExportSummary(legacy, ExportFormat.ifc),
        'IFC: 2 planes',
      );
    });

    test('null for other formats and empty scans', () {
      expect(
        ExportService.planeExportSummary(scanWith(firmOnly()), ExportFormat.obj),
        isNull,
        reason: 'mesh/cloud formats are untouched by R20',
      );
      expect(
        ExportService.planeExportSummary(scanWith(firmOnly()), ExportFormat.e57),
        isNull,
      );
      expect(
        ExportService.planeExportSummary(scanWith(null), ExportFormat.dxf),
        isNull,
        reason: 'no planes at all: the row shows its disabled reason instead',
      );
    });
  });

  group('the doubtful ask (same place and style as the location ask)', () {
    Future<bool?> result = Future.value(null);

    Future<void> pumpTrigger(WidgetTester tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => Center(
                child: FilledButton(
                  onPressed: () =>
                      result = askExportIncludeDoubtfulPlanes(
                        context,
                        ExportFormat.dxf,
                      ),
                  child: const Text('ask'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('ask'));
      await tester.pumpAndSettle();
    }

    Finder askSwitch() => find.descendant(
          of: find.ancestor(
            of: find.text('Include doubtful planes (separate layer)'),
            matching: find.byType(SwitchListTile),
          ),
          matching: find.byType(Switch),
        );

    testWidgets('default OFF; confirm resolves true', (tester) async {
      await pumpTrigger(tester);
      expect(find.text('Export DXF (CAD planes)'), findsOneWidget);
      expect(
        tester.widget<Switch>(askSwitch()).value,
        isFalse,
        reason: 'the option defaults to off',
      );
      await tester.tap(askSwitch());
      await tester.pumpAndSettle();
      await tester.tap(find.text('Export file'));
      await tester.pumpAndSettle();
      expect(await result, isTrue);
    });

    testWidgets('confirm without toggling resolves false', (tester) async {
      await pumpTrigger(tester);
      await tester.tap(find.text('Export file'));
      await tester.pumpAndSettle();
      expect(await result, isFalse);
    });

    testWidgets('dismissal resolves null (nothing exported)', (tester) async {
      await pumpTrigger(tester);
      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();
      expect(await result, isNull);
    });

    test('only the plane deliverables are asked (DXF, IFC)', () {
      expect(formatCarriesPlaneStanding(ExportFormat.dxf), isTrue);
      expect(formatCarriesPlaneStanding(ExportFormat.ifc), isTrue);
      for (final f in [
        ExportFormat.obj,
        ExportFormat.ply,
        ExportFormat.stl,
        ExportFormat.glb,
        ExportFormat.las,
        ExportFormat.e57,
      ]) {
        expect(
          formatCarriesPlaneStanding(f),
          isFalse,
          reason: '${f.name} is not plane-based — never asked',
        );
      }
    });
  });

  group('viewer export sheet, end-to-end', () {
    late Directory tmp;
    final sharedCalls = <Map<String, dynamic>>[];

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('structura-firm-planes');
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

    /// A saved scan with 1 firm + 1 doubtful fitted plane.
    Scan viewerScan() => Scan(
          id: 'viewer-firm-test',
          createdAt: DateTime.utc(2026, 1, 1),
          quality: CaptureQuality.depthFromMotion,
          name: 'Firm Viewer Probe',
          mesh: MeshData(positions: Float32List(0), indices: Uint32List(0)),
          primitives: [
            obj('f-ground', cls: VectorClass.ground, firm: true),
            obj('d-wall', cls: VectorClass.wall, firm: false),
          ],
        );

    Finder askSwitch() => find.descendant(
          of: find.ancestor(
            of: find.text('Include doubtful planes (separate layer)'),
            matching: find.byType(SwitchListTile),
          ),
          matching: find.byType(Switch),
        );

    /// Pump the viewer, open the export sheet, tap [option], run [afterTap],
    /// then wait for the mocked share call.
    Future<Map<String, dynamic>> exportViaSheet(
      WidgetTester tester, {
      required String option,
      Future<void> Function()? afterTap,
    }) async {
      sharedCalls.clear();
      await tester.pumpWidget(
        MaterialApp(
          home: ViewerScreen(
            scan: viewerScan(),
            ar: _StubAr(ArAvailability.supported),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Export'));
      await tester.tap(find.text('Export'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text(option));
      await tester.pumpAndSettle();
      await tester.tap(find.text(option));
      await tester.pumpAndSettle();
      await afterTap?.call();
      await tester.runAsync(() async {
        var waited = 0;
        while (sharedCalls.isEmpty && waited < 400) {
          await tester.pump(const Duration(milliseconds: 50));
          await Future<void>.delayed(const Duration(milliseconds: 25));
          waited++;
        }
      });
      await tester.pumpAndSettle();
      expect(sharedCalls, isNotEmpty, reason: 'a file must be shared');
      return sharedCalls.first;
    }

    /// The shared file as text. Synchronous read, like the location group in
    /// test/viewer_export_test.dart.
    String sharedText(Map<String, dynamic> call) =>
        File((call['paths']! as List).first as String).readAsStringSync();

    testWidgets('the DXF row carries the summary line', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: ViewerScreen(
            scan: viewerScan(),
            ar: _StubAr(ArAvailability.supported),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Export'));
      await tester.tap(find.text('Export'));
      await tester.pumpAndSettle();
      final tile = tester.widget<ListTile>(
        find.ancestor(
          of: find.text('DXF (CAD planes)'),
          matching: find.byType(ListTile),
        ),
      );
      expect(
        (tile.subtitle! as Text).data,
        'DXF: 1 firm plane; 1 doubtful plane not exported',
      );
      final ifcTile = tester.widget<ListTile>(
        find.ancestor(
          of: find.text('IFC 4x3 planes (.ifc)'),
          matching: find.byType(ListTile),
        ),
      );
      expect(
        (ifcTile.subtitle! as Text).data,
        'IFC: 1 firm plane; 1 doubtful plane not exported',
      );
      await tester.pumpAndSettle();
    });

    testWidgets('default export omits the doubtful plane; the ask defaults '
        'OFF and a plain confirm writes firm planes only', (tester) async {
      final call = await exportViaSheet(
        tester,
        option: 'DXF (CAD planes)',
        afterTap: () async {
          expect(
            find.text('Include doubtful planes (separate layer)'),
            findsOneWidget,
            reason: 'the scan has a doubtful plane, so it is asked',
          );
          expect(tester.widget<Switch>(askSwitch()).value, isFalse);
          await tester.tap(find.text('Export file'));
          await tester.pumpAndSettle();
        },
      );
      expect((call['paths']! as List).first, endsWith('.dxf'));
      final text = sharedText(call);
      expect(
        _polylineLayers(text),
        ['STRUCTURAVECTOR_GROUND'],
        reason: 'the doubtful wall is left out by default',
      );
      expect(text, isNot(contains('STRUCTURA_DOUBTFUL')));
    });

    testWidgets('opted-in export writes the doubtful plane on the separate '
        'layer only', (tester) async {
      final call = await exportViaSheet(
        tester,
        option: 'DXF (CAD planes)',
        afterTap: () async {
          expect(
            find.text('Include doubtful planes (separate layer)'),
            findsOneWidget,
          );
          await tester.tap(askSwitch());
          await tester.pumpAndSettle();
          await tester.tap(find.text('Export file'));
          await tester.pumpAndSettle();
        },
      );
      final text = sharedText(call);
      expect(_polylineLayers(text), [
        'STRUCTURAVECTOR_GROUND',
        'STRUCTURA_DOUBTFUL',
      ]);
    });

    testWidgets('a scan without doubtful planes is never asked', (tester) async {
      sharedCalls.clear();
      await tester.pumpWidget(
        MaterialApp(
          home: ViewerScreen(
            scan: Scan(
              id: 'viewer-firm-only',
              createdAt: DateTime.utc(2026, 1, 1),
              quality: CaptureQuality.depthFromMotion,
              name: 'Firm Only Probe',
              mesh: MeshData(positions: Float32List(0), indices: Uint32List(0)),
              primitives: firmOnly(),
            ),
            ar: _StubAr(ArAvailability.supported),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Export'));
      await tester.tap(find.text('Export'));
      await tester.pumpAndSettle();
      // The summary shows the firm count with no doubtful clause…
      final tile = tester.widget<ListTile>(
        find.ancestor(
          of: find.text('DXF (CAD planes)'),
          matching: find.byType(ListTile),
        ),
      );
      expect((tile.subtitle! as Text).data, 'DXF: 2 firm planes');
      // …and tapping exports straight away, without the doubtful ask.
      await tester.tap(find.text('DXF (CAD planes)'));
      await tester.runAsync(() async {
        var waited = 0;
        while (sharedCalls.isEmpty && waited < 400) {
          await tester.pump(const Duration(milliseconds: 50));
          await Future<void>.delayed(const Duration(milliseconds: 25));
          waited++;
        }
      });
      await tester.pumpAndSettle();
      expect(
        find.text('Include doubtful planes (separate layer)'),
        findsNothing,
      );
      expect(sharedCalls, isNotEmpty);
      final text = sharedText(sharedCalls.first);
      expect(_polylineLayers(text), hasLength(2));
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
