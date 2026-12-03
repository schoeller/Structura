import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math_64.dart' show Vector3;

import 'package:structura/model/capture_report.dart';
import 'package:structura/model/scan.dart';

/// The typed capture report: parses the scan's diagnostics JSON tolerantly
/// (old scan.json files have none), computes mesh dimensions, and derives
/// recommendations strictly from measured triggers — each rule fires exactly
/// when its measurement is present, never on invented scores.
void main() {
  /// A unit cube 0..1 m: 8 vertices, 12 indices.
  MeshData unitCube() => MeshData(
        positions: Float32List.fromList(const [
          0, 0, 0, // 0
          1, 0, 0, // 1
          0, 1, 0, // 2
          1, 1, 0, // 3
          0, 0, 1, // 4
          1, 0, 1, // 5
          0, 1, 1, // 6
          1, 1, 1, // 7
        ]),
        indices: Uint32List.fromList(const [
          0, 1, 2, 1, 3, 2, // back
          4, 6, 5, 5, 6, 7, // front
          0, 4, 1, 1, 4, 5, // bottom
          2, 3, 6, 3, 7, 6, // top
          0, 2, 4, 2, 6, 4, // left
          1, 5, 3, 3, 5, 7, // right
        ]),
      );

  Map<String, dynamic> fullDiagnostics() => {
        'sessionStats': {
          'durationMs': 65000,
          'trackingMs': 10000,
          'trackingLostTransitions': 2,
          'depthMs': 2000,
          'freshDepthFrames': 123,
        },
        'counters': {
          'acquired': 1234,
          'fresh': 1000,
          'submitted': 900,
          'integrated': 880,
          'droppedQueueFull': 12,
          'droppedNoBuffer': 3,
          'failedFrames': 5,
        },
        'depthStats': {
          'meanDepthMeters': 2.3456,
          'maxDepthMeters': 7.89,
          'confidenceGated': 4200,
          'framesNoConfidence': 7,
        },
        'cameraConfig': {
          'cameraId': 0,
          'facing': 'BACK',
          'cpuWidth': 640,
          'cpuHeight': 480,
        },
      };

  Scan makeScan({
    CaptureQuality quality = CaptureQuality.lidar,
    Map<String, dynamic>? diagnostics,
    MeshData? mesh,
    List<ScanPlaneInfo> planes = const [],
    ScanGeo? geo,
    String id = 'scan-1',
    ScanPreset? preset,
    ScanLoopInfo? loop,
    ScanCalibration? calibration,
    bool gravityAligned = false,
    String? processMetrics,
  }) =>
      Scan(
        id: id,
        createdAt: DateTime(2026, 1, 1),
        quality: quality,
        mesh: mesh ?? unitCube(),
        planes: planes,
        geo: geo,
        preset: preset,
        loop: loop,
        calibration: calibration,
        gravityAligned: gravityAligned,
        diagnosticsJson:
            diagnostics == null ? null : jsonEncode(diagnostics),
        processMetricsJson: processMetrics,
      );

  group('parsing a full diagnostics payload', () {
    final report = CaptureReport.fromScan(
      makeScan(
        diagnostics: fullDiagnostics(),
        planes: [
          const ScanPlaneInfo(
            type: 'VERTICAL',
            cx: 0, cy: 1, cz: 0,
            nx: 0, ny: 0, nz: 1,
            extentX: 4, extentZ: 2.5,
            polygonVertices: 4,
          ),
          const ScanPlaneInfo(
            type: 'HORIZONTAL_UPWARD',
            cx: 0, cy: 0, cz: 0,
            nx: 0, ny: 1, nz: 0,
            extentX: 4, extentZ: 3,
            polygonVertices: 4,
          ),
        ],
        geo: ScanGeo(
          latitude: 48.2,
          longitude: 16.3,
          altitude: 170,
          horizontalAccuracy: 3.5,
          headingDegrees: 90,
          worldYawOffsetDegrees: 90,
          capturedAt: DateTime(2026, 1, 1),
        ),
      ),
    );

    test('technology from quality, camera from diagnostics', () {
      expect(report.quality, CaptureQuality.lidar);
      expect(report.simulated, isFalse);
      expect(report.technologyLabel, 'LiDAR');
      expect(report.camera?.cpuWidth, 640);
      expect(report.camera?.cpuHeight, 480);
      expect(report.camera?.cameraId, '0');
      expect(report.camera?.summary, '640×480 · camera 0');
    });

    test('session stats travel through', () {
      expect(report.session?.durationMs, 65000);
      expect(report.session?.trackingMs, 10000);
      expect(report.session?.trackingLostTransitions, 2);
      expect(report.session?.depthMs, 2000);
      expect(report.session?.freshDepthFrames, 123);
    });

    test('frame counters travel through', () {
      expect(report.frames?.acquired, 1234);
      expect(report.frames?.fresh, 1000);
      expect(report.frames?.submitted, 900);
      expect(report.frames?.integrated, 880);
      expect(report.frames?.droppedQueueFull, 12);
      expect(report.frames?.droppedNoBuffer, 3);
      expect(report.frames?.failedFrames, 5);
    });

    test('depth statistics travel through', () {
      expect(report.depth?.meanDepthMeters, closeTo(2.3456, 1e-9));
      expect(report.depth?.maxDepthMeters, closeTo(7.89, 1e-9));
      expect(report.depth?.confidenceGated, 4200);
      expect(report.depth?.framesNoConfidence, 7);
    });

    test('geometry measured from the mesh and planes', () {
      expect(report.pointCount, 8);
      expect(report.triangleCount, 12);
      expect(report.planeCount, 2);
      expect(report.dimensionsMeters?.x, 1);
      expect(report.dimensionsMeters?.y, 1);
      expect(report.dimensionsMeters?.z, 1);
      expect(report.approximateDimensions, isFalse); // lidar
      expect(report.keyframeCount, isNull); // field not on Scan yet
    });

    test('geotag summary uses horizontal accuracy', () {
      expect(report.geoSummary, 'GPS · ±3.5 m');
    });

    test('every triggered recommendation fires', () {
      // triggers: 2 tracking losses, depth 20% of tracked, 15 dropped, 5
      // failed — plus the scale hint (the scan carries no calibration).
      expect(report.recommendations, hasLength(5));
      expect(
        report.recommendations.any(
          (r) => r.contains('Tracking was lost 2 times'),
        ),
        isTrue,
      );
      expect(
        report.recommendations.any(
          (r) => r.contains('Depth was available for only 20%'),
        ),
        isTrue,
      );
      expect(
        report.recommendations.any((r) => r.contains('dropped 15 frames')),
        isTrue,
      );
      expect(
        report.recommendations.any(
          (r) => r.contains('5 frames failed to integrate'),
        ),
        isTrue,
      );
      expect(
        report.recommendations,
        contains(CaptureReport.scaleNotCheckedMessage),
        reason: 'no calibration was measured — the scale-check hint fires',
      );
      expect(
        report.recommendations.contains(CaptureReport.allClearMessage),
        isFalse,
      );
    });
  });

  group('tolerating scans without usable diagnostics', () {
    test('null diagnostics: all nulls, no throw, sane recommendations', () {
      final report = CaptureReport.fromScan(
        makeScan(quality: CaptureQuality.depthFromMotion),
      );
      expect(report.camera, isNull);
      expect(report.session, isNull);
      expect(report.frames, isNull);
      expect(report.depth, isNull);
      expect(report.keyframeCount, isNull);
      expect(
        report.technologyLabel,
        'Depth from motion — approximate geometry',
      );
      expect(report.triangleCount, 12);
      expect(report.planeCount, 0);
      expect(report.approximateDimensions, isTrue);
      expect(report.geoSummary, 'No geotag');
      // The one real finding is the unchecked scale; no all-clear is claimed
      // over a session whose statistics were never recorded.
      expect(report.recommendations, [
        CaptureReport.scaleNotCheckedMessage,
      ]);
      expect(
        report.recommendations.contains(CaptureReport.allClearMessage),
        isFalse,
      );
    });

    test('corrupt diagnostics JSON degrades to a geometry-only report', () {
      final scan = makeScan()..diagnosticsJson = '{"counters": not json';
      final report = CaptureReport.fromScan(scan);
      expect(report.frames, isNull);
      expect(report.triangleCount, 12);
      expect(report.recommendations, [
        CaptureReport.scaleNotCheckedMessage,
      ]);
    });

    test('wrong-typed fields become null instead of throwing', () {
      final report = CaptureReport.fromJson(const {
        'counters': 'garbage',
        'sessionStats': [1, 2, 3],
        'depthStats': null,
        'cameraConfig': {'cpuWidth': 'wide', 'cameraId': true},
        'voxelCapReached': 'yes',
        'voxels': 'many',
        'settings': 'none',
        'preset-ish': {'mode': 7},
      });
      expect(report.frames, isNull);
      expect(report.session, isNull);
      expect(report.depth, isNull);
      expect(report.camera, isNotNull);
      expect(report.camera?.cpuWidth, isNull);
      expect(report.camera?.summary, isNull);
      expect(report.voxelCapReached, isNull);
      expect(report.voxelFill, isNull);
      expect(report.preset, isNull);
    });

    test('empty map: nothing measured, technology unknown', () {
      final report = CaptureReport.fromJson(const {});
      expect(report.camera, isNull);
      expect(report.session, isNull);
      expect(report.frames, isNull);
      expect(report.depth, isNull);
      expect(report.technologyLabel, 'Unknown');
    });

    test('simulated scans are labelled from their id convention', () {
      final report =
          CaptureReport.fromScan(makeScan(id: 'sim-1700000000000'));
      expect(report.simulated, isTrue);
      expect(report.technologyLabel, 'Simulated');
    });
  });

  group('recommendations fire exactly when their trigger is measured', () {
    // Every scan built here has a mesh and no calibration, so the honest
    // scale hint fires alongside (or instead of) any tested trigger; only a
    // scan with NOTHING to report falls back to a calm line — and even then
    // the fallback names what was actually checked, never a blanket
    // all-clear.
    const scaleHint = CaptureReport.scaleNotCheckedMessage;
    const calm = CaptureReport.noProblemsMessage;
    const noStats = CaptureReport.noSessionStatsMessage;

    CaptureReport reportWith({
      Map<String, dynamic>? sessionStats,
      Map<String, dynamic>? counters,
      bool emptyMesh = false,
      bool calibrated = false,
    }) {
      final diag = <String, dynamic>{
        if (sessionStats != null) 'sessionStats': sessionStats,
        if (counters != null) 'counters': counters,
      };
      return CaptureReport.fromScan(
        makeScan(
          diagnostics: diag,
          mesh: emptyMesh
              ? MeshData(
                  positions: Float32List(0),
                  indices: Uint32List(0),
                )
              : null,
          calibration: calibrated
              ? ScanCalibration(
                  referenceMeters: 1,
                  measuredMeters: 1,
                  factor: 1,
                  createdAt: DateTime(2026, 1, 1),
                )
              : null,
        ),
      );
    }

    test('tracking losses', () {
      expect(
        reportWith(
          sessionStats: {'trackingLostTransitions': 3},
        ).recommendations.first,
        contains('Tracking was lost 3 times'),
      );
      expect(
        reportWith(
          sessionStats: {'trackingLostTransitions': 0},
        ).recommendations,
        [scaleHint],
      );
      expect(
        reportWith(
          sessionStats: {'durationMs': 1000},
        ).recommendations,
        [scaleHint],
      );
    });

    test('depth availability relative to tracked time', () {
      expect(
        reportWith(
          sessionStats: {'trackingMs': 10000, 'depthMs': 2000},
        ).recommendations.first,
        contains('Depth was available for only 20%'),
      );
      // Depth for most of the tracked time — no complaint.
      expect(
        reportWith(
          sessionStats: {'trackingMs': 10000, 'depthMs': 8000},
        ).recommendations,
        [scaleHint],
      );
      // Tracked time unknown — the ratio is not measured, so no claim.
      expect(
        reportWith(sessionStats: {'depthMs': 2000}).recommendations,
        [scaleHint],
      );
    });

    test('dropped frames (queue full + no buffer)', () {
      expect(
        reportWith(
          counters: {'droppedQueueFull': 2, 'droppedNoBuffer': 3},
        ).recommendations.first,
        contains('The device dropped 5 frames'),
      );
      expect(
        reportWith(
          counters: {
            'droppedQueueFull': 0,
            'droppedNoBuffer': 0,
          },
        ).recommendations,
        [scaleHint],
      );
    });

    test('failed frames', () {
      expect(
        reportWith(counters: {'failedFrames': 1}).recommendations.first,
        contains('1 frame failed to integrate'),
      );
      expect(
        reportWith(counters: {'failedFrames': 0}).recommendations,
        [scaleHint],
      );
    });

    test('empty mesh (no surface produced)', () {
      final report = reportWith(emptyMesh: true);
      // No mesh → no scale hint (there is nothing to measure a length on);
      // the one finding is the missing surface.
      expect(report.recommendations, [contains('produced no surface')]);
    });

    test('a fully clean, calibrated session yields the calm line', () {
      final report = reportWith(
        calibrated: true,
        sessionStats: {'durationMs': 30000, 'depthMs': 9000},
        counters: {
          'acquired': 500,
          'fresh': 400,
          'submitted': 400,
          'integrated': 400,
        },
      );
      expect(report.recommendations, [calm]);
      expect(
        report.recommendations.contains(CaptureReport.allClearMessage),
        isFalse,
        reason: 'the blanket all-clear is retired',
      );
    });

    test('a clean session with nothing else recorded says so', () {
      // Session statistics present → the calm line names what was checked.
      expect(
        reportWith(
          calibrated: true,
          sessionStats: {'durationMs': 30000},
        ).recommendations,
        [calm],
      );
      // No session statistics at all → the report says nothing was recorded
      // instead of implying a check happened.
      expect(
        reportWith(calibrated: true, counters: {'acquired': 10}).recommendations,
        [noStats],
      );
    });
  });

  group('dimensions on a mesh', () {
    test('unit cube is 1×1×1; offset cube measured from its bounds', () {
      final unit = CaptureReport.fromScan(makeScan());
      expect(unit.dimensionsMeters, isNotNull);
      expect(unit.dimensionsMeters!.x, 1);
      expect(unit.dimensionsMeters!.y, 1);
      expect(unit.dimensionsMeters!.z, 1);

      final positions = Float32List(8 * 3);
      var i = 0;
      for (final c in [
        Vector3(-1, -1, -1),
        Vector3(1, 1, 1),
        Vector3(-1, 1, -1),
        Vector3(1, -1, -1),
        Vector3(-1, -1, 1),
        Vector3(1, 1, -1),
        Vector3(-1, 1, 1),
        Vector3(1, -1, 1),
      ]) {
        positions[i++] = c.x;
        positions[i++] = c.y;
        positions[i++] = c.z;
      }
      final cube2 = CaptureReport.fromScan(
        makeScan(
          mesh: MeshData(
            positions: positions,
            indices: Uint32List.fromList(const [
              0, 1, 2, 3, 4, 5, 6, 7, 0, 1, 2, 3,
            ]),
          ),
        ),
      );
      expect(cube2.dimensionsMeters!.x, 2);
      expect(cube2.dimensionsMeters!.y, 2);
      expect(cube2.dimensionsMeters!.z, 2);
      expect(
        CaptureReport.formatDimensions(cube2.dimensionsMeters),
        '2.00 × 2.00 × 2.00 m',
      );
    });

    test('no geometry at all: dimensions are null, shown as "—"', () {
      final report = CaptureReport.fromScan(
        makeScan(
          mesh: MeshData(
            positions: Float32List(0),
            indices: Uint32List(0),
          ),
        ),
      );
      expect(report.dimensionsMeters, isNull);
      expect(CaptureReport.formatDimensions(null), '—');
    });
  });

  group('preset label', () {
    test('a scan with a preset reports "Captured as …"', () {
      expect(
        CaptureReport.fromScan(makeScan(preset: ScanPreset.room))
            .presetCaption,
        'Captured as Room',
      );
      expect(
        CaptureReport.fromScan(makeScan(preset: ScanPreset.object))
            .presetCaption,
        'Captured as Object',
      );
      expect(
        CaptureReport.fromScan(makeScan(preset: ScanPreset.outdoor))
            .presetCaption,
        'Captured as Outdoor',
      );
    });

    test('no preset anywhere: null, shown as "—" — never invented', () {
      final report = CaptureReport.fromScan(makeScan());
      expect(report.preset, isNull);
      expect(report.presetCaption, isNull);
    });

    test('old scans derive the preset from diagnostics settings.mode', () {
      final derived = CaptureReport.fromScan(
        makeScan(
          diagnostics: {
            'settings': {'mode': 'object', 'voxelCap': 900000},
          },
        ),
      );
      expect(derived.preset, ScanPreset.object);
      expect(derived.presetCaption, 'Captured as Object');

      // The scan's own preset wins over the diagnostics.
      final explicit = CaptureReport.fromScan(
        makeScan(
          preset: ScanPreset.room,
          diagnostics: {
            'settings': {'mode': 'outdoor'},
          },
        ),
      );
      expect(explicit.preset, ScanPreset.room);

      // Unknown mode names degrade to null instead of throwing.
      final odd = CaptureReport.fromScan(
        makeScan(
          diagnostics: {
            'settings': {'mode': 'underwater'},
          },
        ),
      );
      expect(odd.preset, isNull);
    });
  });

  group('voxel-grid cap', () {
    test('cap recommendation fires exactly when voxelCapReached', () {
      final hit = CaptureReport.fromScan(
        makeScan(
          diagnostics: {
            'voxelCapReached': true,
            'voxels': 900000,
            'settings': {'voxelCap': 900000},
          },
        ),
      );
      expect(
        hit.recommendations,
        contains(CaptureReport.voxelCapRecommendation),
      );
      expect(hit.voxelCapReached, isTrue);
      expect(hit.voxelFill, 1.0);

      final notHit = CaptureReport.fromScan(
        makeScan(
          diagnostics: {
            'voxelCapReached': false,
            'voxels': 100,
            'settings': {'voxelCap': 900000},
          },
        ),
      );
      expect(
        notHit.recommendations,
        isNot(contains(CaptureReport.voxelCapRecommendation)),
      );

      // Key absent (old files / iOS): no recommendation, no crash.
      final absent = CaptureReport.fromScan(makeScan());
      expect(absent.voxelCapReached, isNull);
      expect(
        absent.recommendations,
        isNot(contains(CaptureReport.voxelCapRecommendation)),
      );
    });

    test('voxelFill is measured from voxels ÷ settings.voxelCap', () {
      CaptureReport reportWith(Map<String, dynamic> diag) =>
          CaptureReport.fromScan(makeScan(diagnostics: diag));

      expect(
        reportWith({
          'voxels': 720000,
          'settings': {'voxelCap': 900000},
        }).voxelFill,
        closeTo(0.8, 1e-9),
      );
      expect(
        reportWith({
          'voxels': 720000,
          'settings': {'voxelCap': 900000},
        }).voxelFillSummary,
        '80%',
      );
      // Either side missing → not measured.
      expect(reportWith({'voxels': 100}).voxelFill, isNull);
      expect(
        reportWith({
          'settings': {'voxelCap': 100},
        }).voxelFill,
        isNull,
      );
      // Degenerate cap → not measured, never divides by zero or throws.
      expect(
        reportWith({
          'voxels': 5,
          'settings': {'voxelCap': 0},
        }).voxelFill,
        isNull,
      );
      // Over-cap counts clamp to 1 — the value is a 0..1 ratio.
      expect(
        reportWith({
          'voxels': 10,
          'settings': {'voxelCap': 5},
        }).voxelFill,
        1.0,
      );
    });
  });

  group('room accuracy measurements', () {
    const deg = math.pi / 180.0;

    ScanPlaneInfo plane(
      String type,
      List<double> c,
      List<double> n,
    ) =>
        ScanPlaneInfo(
          type: type,
          cx: c[0],
          cy: c[1],
          cz: c[2],
          nx: n[0],
          ny: n[1],
          nz: n[2],
          extentX: 4,
          extentZ: 4,
          polygonVertices: 4,
        );

    /// A tilted floor (3°) plus four walls: A/B opposing (2.00 m apart),
    /// A⊥C and B⊥C square, C/D 96° apart (6° off square).
    List<ScanPlaneInfo> roomPlanes() {
      final s3 = math.sin(3 * deg), c3 = math.cos(3 * deg);
      final s96 = math.sin(96 * deg), c96 = math.cos(96 * deg);
      return [
        plane('HORIZONTAL_UPWARD', [0, 0, 0], [s3, c3, 0]),
        plane('VERTICAL', [-1, 1, 0], [1, 0, 0]), // A
        plane('VERTICAL', [1, 1, 0], [-1, 0, 0]), // B — opposes A
        plane('VERTICAL', [0, 1, -1], [0, 0, 1]), // C — ⊥ A and B
        plane('VERTICAL', [0, 1, 1], [s96, 0, c96]), // D — 96° off C
      ];
    }

    test('null when there are no planes or no mesh — never invented', () {
      expect(CaptureReport.fromScan(makeScan()).roomMeasurements, isNull);
      expect(
        CaptureReport.fromScan(
          makeScan(
            planes: [plane('VERTICAL', [0, 1, 0], [0, 0, 1])],
            mesh: MeshData(positions: Float32List(0), indices: Uint32List(0)),
          ),
        ).roomMeasurements,
        isNull,
      );
    });

    test('floor tilt, squareness and wall-to-wall spans are measured', () {
      final r = CaptureReport.fromScan(
        makeScan(planes: roomPlanes(), gravityAligned: true),
      );
      final m = r.roomMeasurements!;
      expect(m.floorTiltDeg!, closeTo(3, 0.01));
      expect(m.ceilingTiltDeg, isNull);
      expect(m.rightAngleErrorsDeg, hasLength(3));
      expect(m.rightAngleErrorsDeg.last, closeTo(6, 0.01));
      expect(m.wallToWall, hasLength(2));
      expect(m.wallToWall.first.meters, closeTo(2.0, 1e-9));
      expect(m.planes, hasLength(5));
      // Per-plane rows: every non-degenerate plane reports its type.
      expect(m.planes.first.type, 'HORIZONTAL_UPWARD');
      expect(m.planes[1].type, 'VERTICAL');
    });

    test('tilt needs gravity alignment — otherwise null, never a guess', () {
      final r = CaptureReport.fromScan(
        makeScan(planes: roomPlanes(), gravityAligned: false),
      );
      expect(r.roomMeasurements!.floorTiltDeg, isNull);
      expect(r.roomMeasurements!.ceilingTiltDeg, isNull);
    });

    test('wall flatness summary aggregates worst RMS over planes/points', () {
      // A floor the unit cube actually lies on: 4 vertices at y=0.
      final r = CaptureReport.fromScan(
        makeScan(
          planes: [plane('HORIZONTAL_UPWARD', [0.5, 0, 0.5], [0, 1, 0])],
        ),
      );
      expect(
        r.wallFlatnessSummary,
        'Walls flat within 0.0 mm RMS (1 planes, 4 points)',
      );
    });

    test('right-angle summary counts pairs and names the worst', () {
      final r = CaptureReport.fromScan(
        makeScan(planes: roomPlanes(), gravityAligned: true),
      );
      expect(r.rightAngleSummary, contains('worst 6.0° over 3 corner pairs'));

      final none = CaptureReport.fromScan(
        makeScan(
          planes: [plane('VERTICAL', [0, 1, 0], [0, 0, 1])],
        ),
      );
      expect(none.rightAngleSummary, 'no near-square corner pairs found');
    });

    test('wall-to-wall summaries show metres with fit uncertainty', () {
      final r = CaptureReport.fromScan(
        makeScan(planes: roomPlanes(), gravityAligned: true),
      );
      expect(r.wallSpanSummaries.first, '2.00 m ± 0 mm');
    });

    test('loop summary: closed reports the seam; open says not checked', () {
      final closed = CaptureReport.fromScan(
        makeScan(
          loop: const ScanLoopInfo(
            closed: true,
            driftMeters: 0.123,
            pathMeters: 24.56,
          ),
        ),
      );
      expect(closed.loopDriftMeters, closeTo(0.123, 1e-9));
      expect(closed.loopPathMeters, closeTo(24.56, 1e-9));
      expect(
        closed.loopSummary,
        'Returned to start: ends were 12 cm apart after 24.6 m walked.',
      );

      final open = CaptureReport.fromScan(
        makeScan(
          loop: const ScanLoopInfo(closed: false, driftMeters: 0, pathMeters: 5),
        ),
      );
      expect(open.loopDriftMeters, isNull);
      expect(open.loopSummary, CaptureReport.noLoopCheckMessage);

      expect(
        CaptureReport.fromScan(makeScan()).loopSummary,
        CaptureReport.noLoopCheckMessage,
      );
    });

    test('scale status shows the real measured error when calibrated', () {
      final checked = CaptureReport.fromScan(
        makeScan(
          calibration: ScanCalibration(
            referenceMeters: 0.9,
            measuredMeters: 0.92,
            factor: 0.9 / 0.92,
            createdAt: DateTime(2026, 1, 1),
          ),
        ),
      );
      expect(
        checked.scaleStatus,
        'Scale checked against your reference: '
        'measured error +2.2% (corrected)',
      );
      // Measured shorter than reality: the error keeps its sign.
      final short = CaptureReport.fromScan(
        makeScan(
          calibration: ScanCalibration(
            referenceMeters: 0.9,
            measuredMeters: 0.88,
            factor: 0.9 / 0.88,
            createdAt: DateTime(2026, 1, 1),
          ),
        ),
      );
      expect(short.scaleStatus, contains('measured error -2.2%'));
    });

    test('depth usable is the measured depth/tracked ratio', () {
      final r = CaptureReport.fromScan(
        makeScan(
          diagnostics: {
            'sessionStats': {'trackingMs': 10000, 'depthMs': 2500},
          },
        ),
      );
      expect(r.depthAvailability, closeTo(0.25, 1e-9));
      expect(CaptureReport.formatRatio01(r.depthAvailability), '25%');

      // Either side missing or zero → not measured.
      expect(
        CaptureReport.fromScan(
          makeScan(
            diagnostics: {
              'sessionStats': {'trackingMs': 10000},
            },
          ),
        ).depthAvailability,
        isNull,
      );
      expect(
        CaptureReport.fromScan(
          makeScan(
            diagnostics: {
              'sessionStats': {'trackingMs': 0, 'depthMs': 100},
            },
          ),
        ).depthAvailability,
        isNull,
      );
    });
  });

  group('accuracy recommendations fire exactly on their measured trigger', () {
    const deg = math.pi / 180.0;

    ScanPlaneInfo plane(String type, List<double> c, List<double> n) =>
        ScanPlaneInfo(
          type: type,
          cx: c[0],
          cy: c[1],
          cz: c[2],
          nx: n[0],
          ny: n[1],
          nz: n[2],
          extentX: 4,
          extentZ: 4,
          polygonVertices: 4,
        );

    test('loop drift > 0.10 m warns about the start/end seam', () {
      final drifted = CaptureReport.fromScan(
        makeScan(
          loop: const ScanLoopInfo(
            closed: true,
            driftMeters: 0.123,
            pathMeters: 24,
          ),
        ),
      );
      expect(
        drifted.recommendations,
        contains(
          'The scan’s ends were 12 cm apart after a full loop — walls near '
          'the start/end seam may be doubled.',
        ),
      );

      final tight = CaptureReport.fromScan(
        makeScan(
          loop: const ScanLoopInfo(
            closed: true,
            driftMeters: 0.08,
            pathMeters: 24,
          ),
        ),
      );
      expect(
        tight.recommendations.any((r) => r.contains('full loop')),
        isFalse,
      );

      // An open scan was never loop-checked: no drift claim either way.
      final open = CaptureReport.fromScan(
        makeScan(
          loop: const ScanLoopInfo(
            closed: false,
            driftMeters: 0.5,
            pathMeters: 24,
          ),
        ),
      );
      expect(
        open.recommendations.any((r) => r.contains('full loop')),
        isFalse,
      );
    });

    test('floor tilt > 2° asks to check the scan is upright', () {
      final s3 = math.sin(3 * deg), c3 = math.cos(3 * deg);
      final tilted = CaptureReport.fromScan(
        makeScan(
          gravityAligned: true,
          planes: [plane('HORIZONTAL_UPWARD', [0, 0, 0], [s3, c3, 0])],
        ),
      );
      expect(
        tilted.recommendations,
        contains(
          'The floor plane is 3.0° off level — check that the scan is upright.',
        ),
      );

      final s1 = math.sin(1 * deg), c1 = math.cos(1 * deg);
      final level = CaptureReport.fromScan(
        makeScan(
          gravityAligned: true,
          planes: [plane('HORIZONTAL_UPWARD', [0, 0, 0], [s1, c1, 0])],
        ),
      );
      expect(
        level.recommendations.any((r) => r.contains('off level')),
        isFalse,
      );
    });

    test('a corner > 5° off square is called out', () {
      final s96 = math.sin(96 * deg), c96 = math.cos(96 * deg);
      final offSquare = CaptureReport.fromScan(
        makeScan(
          planes: [
            plane('VERTICAL', [0, 1, -1], [0, 0, 1]),
            plane('VERTICAL', [0, 1, 1], [s96, 0, c96]),
          ],
        ),
      );
      expect(
        offSquare.recommendations,
        contains('One wall corner is 6.0° off square.'),
      );

      final square = CaptureReport.fromScan(
        makeScan(
          planes: [
            plane('VERTICAL', [0, 1, -1], [0, 0, 1]),
            plane('VERTICAL', [0, 1, 1], [-1, 0, 0]),
          ],
        ),
      );
      expect(
        square.recommendations.any((r) => r.contains('off square')),
        isFalse,
      );
    });

    test('no calibration → the scale hint; calibrated → no hint', () {
      final unchecked = CaptureReport.fromScan(makeScan());
      expect(
        unchecked.recommendations,
        contains(CaptureReport.scaleNotCheckedMessage),
      );

      final checked = CaptureReport.fromScan(
        makeScan(
          calibration: ScanCalibration(
            referenceMeters: 1,
            measuredMeters: 1,
            factor: 1,
            createdAt: DateTime(2026, 1, 1),
          ),
        ),
      );
      expect(
        checked.recommendations.contains(CaptureReport.scaleNotCheckedMessage),
        isFalse,
      );

      // No mesh → nothing to measure a length on, no hint.
      final noMesh = CaptureReport.fromScan(
        makeScan(
          mesh: MeshData(positions: Float32List(0), indices: Uint32List(0)),
        ),
      );
      expect(
        noMesh.recommendations
            .contains(CaptureReport.scaleNotCheckedMessage),
        isFalse,
      );
    });
  });

  group('formatting helpers', () {
    test('durations', () {
      expect(CaptureReport.formatClock(null), '—');
      expect(CaptureReport.formatClock(0), '0:00');
      expect(CaptureReport.formatClock(65000), '1:05');
      expect(CaptureReport.formatClock(30000), '0:30');
      expect(CaptureReport.formatSeconds(null), '—');
      expect(CaptureReport.formatSeconds(12300), '12.3 s');
      expect(CaptureReport.formatSeconds(480), '480 ms');
    });

    test('counts with thousands separators', () {
      expect(CaptureReport.formatCount(null), '—');
      expect(CaptureReport.formatCount(0), '0');
      expect(CaptureReport.formatCount(999), '999');
      expect(CaptureReport.formatCount(1234), '1,234');
      expect(CaptureReport.formatCount(1234567), '1,234,567');
    });

    test('metres with two decimals', () {
      expect(CaptureReport.formatMeters(null), '—');
      expect(CaptureReport.formatMeters(2.5), '2.50 m');
      expect(CaptureReport.formatMeters(0.123), '0.12 m');
    });

    test('0..1 ratios as whole percentages', () {
      expect(CaptureReport.formatRatio01(null), '—');
      expect(CaptureReport.formatRatio01(0), '0%');
      expect(CaptureReport.formatRatio01(0.8), '80%');
      expect(CaptureReport.formatRatio01(0.806), '81%');
      expect(CaptureReport.formatRatio01(1), '100%');
    });
  });

  group('live fit note (Phase 2)', () {
    test('flag off (or an old scan) → no live-fit row at all', () {
      final r = CaptureReport.fromScan(
        makeScan(diagnostics: fullDiagnostics()),
      );
      expect(r.liveFitActive, isFalse);
      expect(r.liveFitSummary, isNull);
    });

    test('live fit on, never judged complete → the honest never line', () {
      final r = CaptureReport.fromScan(
        makeScan(
          diagnostics: fullDiagnostics(),
          processMetrics: jsonEncode({'liveVectorize': true}),
        ),
      );
      expect(r.liveFitActive, isTrue);
      expect(r.liveFitEnoughSeconds, isNull);
      expect(r.liveFitSummary, 'Live fit never judged the scan complete.');
    });

    test('judged complete at 95 s → "after 1:35."', () {
      final r = CaptureReport.fromScan(
        makeScan(
          diagnostics: fullDiagnostics(),
          processMetrics: jsonEncode({
            'verticesBefore': 1,
            'liveVectorize': true,
            'liveFitEnoughSeconds': 95,
          }),
        ),
      );
      expect(r.liveFitEnoughSeconds, 95);
      expect(
        r.liveFitSummary,
        'Live fit judged the scan complete after 1:35.',
      );
    });

    test('corrupt processMetrics degrade to no live-fit record', () {
      final r = CaptureReport.fromScan(
        makeScan(
          diagnostics: fullDiagnostics(),
          processMetrics: '{not json',
        ),
      );
      expect(r.liveFitActive, isFalse);
      expect(r.liveFitSummary, isNull);
    });
  });

  group('live objects provisional note (Phase 3)', () {
    test('flag off (or an old scan) → no provisional-objects row', () {
      final r = CaptureReport.fromScan(
        makeScan(diagnostics: fullDiagnostics()),
      );
      expect(r.liveProvisionalSummary, isNull);
    });

    test('live fit on → the disclosure that the live objects were '
        'provisional and the vector rows are the final re-fit', () {
      final r = CaptureReport.fromScan(
        makeScan(
          diagnostics: fullDiagnostics(),
          processMetrics: jsonEncode({
            'liveVectorize': true,
            'liveFitEnoughSeconds': 42,
          }),
        ),
      );
      expect(r.liveProvisionalSummary, CaptureReport.liveObjectsProvisionalNote);
      expect(r.liveProvisionalSummary, contains('provisional'));
    });
  });
}
