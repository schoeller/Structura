import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:structura/export/e57_exporter.dart';
import 'package:structura/export/exporters.dart';
import 'package:structura/export/las_exporter.dart';
import 'package:structura/export/pts_exporter.dart';
import 'package:structura/mesh/regularize.dart';
import 'package:structura/model/scan.dart';
import 'package:structura/vectorize/plane_objects.dart';
import 'package:structura/vectorize/point_claim.dart';
import 'package:vector_math/vector_math_64.dart' as vm;

/// D-8 — fitted planes claim their points, at export time only
/// (lib/vectorize/point_claim.dart, wired into the LAS/E57/PTS/PLY point
/// exports and the review bundle's points.ply).
///
/// The claim: an UNCLASSIFIED point (class 0) a saved fitted plane claims —
/// on the plane within the straighten pass's eligibility band
/// ([pointClaimBandMeters] = 2 × snapDistance) and inside the plane's
/// footprint with margin 0 — exports under the plane's contract class code
/// (CONTRACT section 3: ground 2, road 11, wall 32, ceiling 33,
/// unclassifiedPlane 36, sheetPile 37). A point that already has a class
/// keeps it; the stored scan and its arrays are never rewritten.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  /// A fitted plane object: y = [y], unit normal +y, square outline over
  /// x/z ∈ [0,1]², of class [cls].
  PrimitiveObject planeAt(double y, VectorClass cls, {String? id}) =>
      PrimitiveObject(
        id: id ?? 'claim-${cls.name}-$y',
        cls: cls,
        kind: PrimitiveKind.plane,
        normal: vm.Vector3(0, 1, 0),
        d: y,
        frame: PrimitiveFrame(
          centroid: vm.Vector3(0.5, y, 0.5),
          basis: [
            vm.Vector3(1, 0, 0),
            vm.Vector3(0, 0, -1),
            vm.Vector3(0, 1, 0),
          ],
        ),
        outline: [
          vm.Vector3(0, y, 0),
          vm.Vector3(1, y, 0),
          vm.Vector3(1, y, 1),
          vm.Vector3(0, y, 1),
        ],
        inlierCount: 4,
        inlierRatio: 1,
        extentCovered: 1,
        rmsMm: 2,
        confidence: 0.9,
        provisional: false,
        sourcePass: FitSource.finalPass,
        fittedMesh: FittedMesh.processed,
        // bboxExtent.x/.y feed the extent-rectangle fallback's extentX/
        // extentZ (x and z extents) — unused here, the outline carries
        // the footprint.
        bboxExtent: vm.Vector3(1, 1, 1),
      );

  /// A scan whose cloud carries the five probe points (see [pointClass]) —
  /// its mesh is empty (the exporters read the cloud) and it has no planes.
  Scan scanWith({
    required List<double> positions,
    Uint8List? pointClass,
    List<PrimitiveObject>? primitives,
    String id = 'claim-1',
  }) =>
      Scan(
        id: id,
        createdAt: DateTime(2026, 1, 1),
        quality: CaptureQuality.depthFromMotion,
        name: 'Claim probe',
        mesh: MeshData(
          positions: Float32List(0),
          indices: Uint32List(0),
        ),
        pointCloudOrigin: PointCloudOrigin.fusedVoxels,
        pointCloud: PointCloud(
          positions: Float32List.fromList(positions),
          colors: Uint8List.fromList(
            List.generate(positions.length ~/ 3 * 4, (i) => 128),
          ),
          pointClass: pointClass,
        ),
        primitives: primitives,
      );

  // The five probe points of the export tests (two overlapping planes:
  // ground y=1.0 → code 2, wall y=0.9975 → code 32):
  //   p0 (0.5, 1.0000, 0.5)  on the ground plane, inside  → 2
  //   p1 (0.5, 1.1000, 0.5)  inside the outline, 10 cm off → 0 (band)
  //   p2 (0.5, 1.0000, 2.5)  on the plane, outside the outline → 0
  //   p3 (0.4, 0.9975, 0.4)  on the wall plane (nearer than ground) → 32
  //   p4 (0.2, 1.0000, 0.2)  on the ground plane, already class 11 → 11
  const positions = <double>[
    0.5, 1.0, 0.5, //
    0.5, 1.1, 0.5, //
    0.5, 1.0, 2.5, //
    0.4, 0.9975, 0.4, //
    0.2, 1.0, 0.2, //
  ];
  final bothPlanes = [
    planeAt(1.0, VectorClass.ground),
    planeAt(0.9975, VectorClass.wall),
  ];

  test('the band constant is the straighten pass\'s eligibility band',
      () {
    expect(pointClaimBandMeters, 2 * RegularizeOptions().snapDistance);
    expect(pointClaimBandMeters, 0.06);
  });

  test('a point on the plane inside the outline gets the plane\'s code; '
      'band, outline and margin exclusions keep 0', () {
    final scan = scanWith(
      positions: positions,
      primitives: bothPlanes,
    );
    final claimed = claimPlaneClasses(scan)!;
    expect(claimed.pointClass, [2, 0, 0, 32, 2],
        reason: 'p0 on ground plane inside outline → 2 (ground); '
            'p1 10 cm off the plane → 0 (outside the band); '
            'p2 outside the outline → 0; '
            'p3 nearer to the wall plane → 32; '
            'p4 on the ground plane inside the outline (no prior class) → 2',);
  });

  test('a point with a non-zero class keeps it — the claim never '
      'overwrites', () {
    final scan = scanWith(
      positions: positions,
      pointClass: Uint8List.fromList([0, 0, 0, 0, 11]),
      primitives: bothPlanes,
    );
    final claimed = claimPlaneClasses(scan)!;
    // p4 sits ON the ground plane (residual 0) but carries 11 already.
    expect(claimed.pointClass![4], 11);
    expect(claimed.pointClass, [2, 0, 0, 32, 11]);
  });

  test('just outside the outline keeps 0 — margin 0, no snapDistance grace',
      () {
    // 2 cm past the outline's z=1 edge, exactly on the ground plane. Not
    // claimed → today's bytes: the same cloud instance, NO class array.
    final scan = scanWith(
      positions: [0.5, 1.0, 1.02],
      primitives: [planeAt(1.0, VectorClass.ground)],
    );
    expect(identical(claimPlaneClasses(scan), scan.pointCloud), isTrue);
    expect(claimPlaneClasses(scan)!.pointClass, isNull);
    // …and just INSIDE: the same point 2 cm shy of the edge is claimed.
    final inside = scanWith(
      positions: [0.5, 1.0, 0.98],
      primitives: [planeAt(1.0, VectorClass.ground)],
    );
    expect(claimPlaneClasses(inside)!.pointClass, [2]);
  });

  test('two planes claiming one point: the smaller |residual| wins, a tie '
      'keeps the first', () {
    // p3 is 5 mm from the wall plane and 2.5 mm… — nearer plane wins.
    final scan = scanWith(positions: positions, primitives: bothPlanes);
    final claimed = claimPlaneClasses(scan)!.pointClass!;
    // p0: ground residual 0.0000, wall residual 0.0025 → ground (2).
    expect(claimed[0], 2);
    // p3: wall residual 0.0000, ground residual 0.0025 → wall (32).
    expect(claimed[3], 32);
    // An exact tie (a point equidistant between two planes of DIFFERENT
    // classes) keeps the FIRST plane's code: the snap's own tie rule.
    final tied = scanWith(
      positions: [0.5, 1.005, 0.5],
      primitives: [
        planeAt(1.0, VectorClass.ground), // residual 0.005 → 2
        planeAt(1.01, VectorClass.ceiling), // residual 0.005 → 33
      ],
    );
    expect(claimPlaneClasses(tied)!.pointClass, [2]);
  });

  test('no primitives (or none that convert): the cloud is returned as it '
      'is — today\'s bytes', () {
    final bare = scanWith(positions: positions);
    expect(identical(claimPlaneClasses(bare), bare.pointCloud), isTrue);
    final empty = scanWith(
      positions: positions,
      primitives: <PrimitiveObject>[],
    );
    expect(identical(claimPlaneClasses(empty), empty.pointCloud), isTrue);
    final noCloud = Scan(
      id: 'claim-nc',
      createdAt: DateTime(2026, 1, 1),
      quality: CaptureQuality.depthFromMotion,
      mesh: MeshData(positions: Float32List(0), indices: Uint32List(0)),
      primitives: bothPlanes,
    );
    expect(claimPlaneClasses(noCloud), isNull);
    // The exports of a primitives-less scan use the raw cloud — the same
    // instance — so every format's bytes are today's, verbatim.
    expect(encodeLasPointCloud(bare), encodeLasPointCloud(bare));
    expect(encodeLasPointCloud(bare).length, 375 + 5 * 67);
  });

  test('the four point exports carry the claimed codes', () {
    final scan = scanWith(
      positions: positions,
      pointClass: Uint8List.fromList([0, 0, 0, 0, 11]),
      primitives: bothPlanes,
    );
    final storedClasses = Uint8List.fromList(scan.pointCloud!.pointClass!);

    // LAS: the class byte at record offset +16 (67-byte record, format 10).
    // App codes 0–31 pass through; the app-only 32 degrades to 1 per the
    // LAS writer's contract (the verbatim code rides in E57).
    final las = encodeLasPointCloud(scan);
    final lasBd = ByteData.sublistView(las);
    final lasOffset = lasBd.getUint32(96, Endian.little);
    expect(lasBd.getUint16(105, Endian.little), 67);
    Uint8List lasClasses() {
      final out = Uint8List(5);
      for (var i = 0; i < 5; i++) {
        out[i] = las[lasOffset + i * 67 + 16];
      }
      return out;
    }
    expect(lasClasses(), [2, 0, 0, 1, 11],
        reason: 'ground 2 passes; wall 32 degrades to 1 in LAS',);

    // E57: the classification lane of the data packet (verbatim codes).
    // Logical layout: 48-byte file header, then the 32-byte vector section
    // header, then the DATA packet — byte 80 physically (page 0 maps
    // logical 0..1019 one to one). Packet: streamCount u16 at +4, lanes
    // SoA from base = 6 + 2·streamCount; x/y/z doubles, 3 colour bytes,
    // then the u8 class lane at base + 27·n.
    final e57 = encodeE57PointCloud(scan);
    final e57Bd = ByteData.sublistView(e57);
    const packetAt = 48 + 32;
    expect(e57[packetAt], 1, reason: 'packetType DATA_PACKET');
    final streamCount = e57Bd.getUint16(packetAt + 4, Endian.little);
    expect(streamCount, 7, reason: 'x, y, z, 3 × colour, classification');
    final base = 6 + 2 * streamCount;
    const classLaneBase = 27; // colorBase 24 + 3 colour bytes
    Uint8List e57Classes() {
      final out = Uint8List(5);
      for (var k = 0; k < 5; k++) {
        out[k] = e57[packetAt + base + classLaneBase * 5 + k];
      }
      return out;
    }
    expect(e57Classes(), [2, 0, 0, 32, 11],
        reason: 'E57 carries the verbatim codes',);

    // PLY: `classification` uchar, per point after x/y/z + RGB (stride 16).
    final ply = MeshExporters.encodePlyCloud(
      claimPlaneClasses(scan)!,
      origin: PointCloudOrigin.fusedVoxels,
    );
    Uint8List plyClasses() {
      const marker = [0x65, 0x6e, 0x64, 0x5f, 0x68, 0x65, 0x61, 0x64, 0x65,
        0x72, 0x0a,]; // 'end_header\n'
      var start = -1;
      outer:
      for (var i = 0; i + marker.length <= ply.length; i++) {
        for (var j = 0; j < marker.length; j++) {
          if (ply[i + j] != marker[j]) continue outer;
        }
        start = i + marker.length;
        break;
      }
      expect(start, greaterThan(0), reason: 'PLY end_header found');
      expect(
        utf8.decode(ply.sublist(0, start)).contains(
          'property uchar classification',
        ),
        isTrue,
      );
      final out = Uint8List(5);
      for (var i = 0; i < 5; i++) {
        out[i] = ply[start + i * 16 + 15];
      }
      return out;
    }
    expect(plyClasses(), [2, 0, 0, 32, 11]);

    // PTS: ASCII "x y z intensity r g b class" — column 8 (index 7).
    final pts = encodePtsPointCloud(scan);
    final lines = const LineSplitter().convert(pts);
    expect(int.parse(lines[0]), 5);
    final ptsClasses = [
      for (var i = 1; i <= 5; i++) int.parse(lines[i].split(' ')[7]),
    ];
    expect(ptsClasses, [2, 0, 0, 32, 11]);

    // The STORED scan kept its original class array through all four
    // exports — the claim is a copy: a fresh claim run returns a DIFFERENT
    // array instance, and the stored one still holds the pre-export bytes.
    expect(scan.pointCloud!.pointClass, storedClasses);
    expect(
      identical(
        claimPlaneClasses(scan)!.pointClass,
        scan.pointCloud!.pointClass,
      ),
      isFalse,
    );
  });

  group('a calibration moves the fitted objects with the geometry (F-3)', () {
    /// A fitted wall: plane x = [x] (unit normal +x), square outline over
    /// y/z ∈ [10, 11] — its whole frame sits ~10 m from the origin, where
    /// an unscaled outline after a calibration silently stops claiming.
    PrimitiveObject wallFar({double x = 10}) => PrimitiveObject(
          id: 'claim-far-wall',
          cls: VectorClass.wall,
          kind: PrimitiveKind.plane,
          normal: vm.Vector3(1, 0, 0),
          d: x,
          frame: PrimitiveFrame(
            centroid: vm.Vector3(x, 10.5, 10.5),
            basis: [
              vm.Vector3(0, 1, 0),
              vm.Vector3(0, 0, 1),
              vm.Vector3(1, 0, 0),
            ],
          ),
          outline: [
            vm.Vector3(x, 10, 10),
            vm.Vector3(x, 11, 10),
            vm.Vector3(x, 11, 11),
            vm.Vector3(x, 10, 11),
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
          thicknessMeters: 0.066,
        );

    /// Two probe points ON the plane (within the 0.06 m band even at
    /// factor 2) and INSIDE the outline.
    const probes = <double>[
      10.005, 10.3, 10.4, //
      9.98, 10.6, 10.7, //
    ];

    List<int> claimedIndices(PointCloud? c) {
      expect(c, isNotNull);
      // A claim that claims nothing returns the SAME cloud — whose class
      // array may be null (nothing has ever been claimed).
      final classes = c!.pointClass;
      if (classes == null) return const [];
      expect(classes.length, probes.length ~/ 3);
      return [
        for (var i = 0; i < classes.length; i++)
          if (classes[i] != 0) i,
      ];
    }

    test('scaledBy scales every metre value, keeps directions and fit '
        'records, and factor 1 changes nothing', () {
      final o = wallFar();
      final s = o.scaledBy(2.0);
      // Metres scale about the origin.
      expect(s.d, 20);
      expect(s.frame.centroid.x, 20);
      expect(s.frame.centroid.y, 21);
      expect(s.frame.centroid.z, 21);
      for (final p in s.outline) {
        expect(p.x, 20);
      }
      expect(s.outline[0].y, 20);
      expect(s.outline[1].y, 22);
      expect(s.outline[2].y, 22);
      expect(s.outline[3].y, 20);
      expect(s.outline[0].z, 20);
      expect(s.outline[2].z, 22);
      expect(s.bboxExtent.x, 2);
      expect(s.thicknessMeters, 0.132);
      // Directions and the fit record do not scale.
      expect(s.normal.x, 1);
      expect(s.normal.y, 0);
      expect(s.normal.z, 0);
      expect(s.frame.basis[0].x, 0);
      expect(s.frame.basis[2].x, 1);
      expect(s.inlierCount, o.inlierCount);
      expect(s.inlierRatio, o.inlierRatio);
      expect(s.extentCovered, o.extentCovered);
      expect(s.rmsMm, o.rmsMm);
      expect(s.confidence, o.confidence);
      expect(s.id, o.id);
      expect(s.cls, o.cls);
      expect(s.kind, o.kind);
      // Factor 1: the same values (a copy is fine).
      final one = o.scaledBy(1.0);
      expect(one.d, o.d);
      expect(one.frame.centroid.x, o.frame.centroid.x);
      expect(one.outline[2].y, o.outline[2].y);
      expect(one.thicknessMeters, o.thicknessMeters);
      expect(one.rmsMm, o.rmsMm);
    });

    test('after scaledBy(2.0) the claim claims the SAME indices — where '
        'the unscaled outline would have missed them', () {
      final scan = scanWith(positions: probes, primitives: [wallFar()]);
      // The unscaled claim: both probes are on the wall inside the
      // outline → claimed (wall = 32).
      final before = claimPlaneClasses(scan);
      expect(claimedIndices(before), [0, 1]);
      expect(before!.pointClass, [32, 32]);

      final scaled = scan.scaledBy(2.0);
      // Points and fitted objects both at ×2 (f32 rounding applies).
      final sp = scaled.pointCloud!.positions;
      expect(sp.length, 6);
      for (var i = 0; i < 6; i++) {
        expect(sp[i], closeTo(probes[i] * 2, 1e-5),
            reason: 'scaled position $i must be exactly twice the original '
                'to f32 precision',);
      }
      expect(scaled.primitives!.single.d, 20);
      final after = claimPlaneClasses(scaled);
      expect(claimedIndices(after), [0, 1],
          reason: 'the calibrated claim must find the same points',);
      expect(after!.pointClass, [32, 32]);

      // The regression this closes: with the objects left unscaled (the
      // behaviour before F-3), the claim silently stops — the outline sits
      // at x≈10 while the points moved to x≈20.
      final stale = scaled..primitives = [wallFar()];
      final missed = claimPlaneClasses(stale);
      expect(claimedIndices(missed), isEmpty,
          reason: 'without scaling the primitives, the claim misses away '
              'from the origin — exactly the bug this fixes',);
    });

    test('a scan without primitives scales without gaining any', () {
      final scan = scanWith(positions: probes);
      expect(scan.primitives, isNull);
      final scaled = scan.scaledBy(2.0);
      expect(scaled.primitives, isNull);
      final sp = scaled.pointCloud!.positions;
      expect(sp.length, 6);
      for (var i = 0; i < 6; i++) {
        expect(sp[i], closeTo(probes[i] * 2, 1e-5));
      }
    });
  });
}
