import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import '../model/scan.dart';
import '../vectorize/plane_fit.dart';
import '../vectorize/plane_objects.dart';
import '../vectorize/persistence.dart';
import 'colour_neutralise.dart';
import 'dedrift.dart';
import 'optimize.dart';

/// The point-cloud view of the CURRENT processed mesh. Raw capture clouds stay
/// available as raw_* diagnostic artifacts; they are not current-scan geometry.
///
/// A scan whose origin is [PointCloudOrigin.fusedVoxels] NEVER goes through
/// here: its plugin points ARE the scan's geometry (CONTRACT v2 section 1)
/// and keep their arrays — only the mesh is the derived by-product.
PointCloud cloudFromMesh(MeshData mesh) => PointCloud(
      positions: mesh.positions,
      colors: mesh.colors,
    );

/// ScanProcessor — the stage that turns a RAW capture into a usable scan.
///
/// This is the piece that was missing: capture produced a dense, noisy,
/// seam-duplicated ARKit/ARCore mesh and handed it straight to the viewer, so the
/// app "took something but didn't know what to process." ScanProcessor owns the
/// "raw → clean" transform — it decides the parameters from the capture quality,
/// runs the [MeshOptimizer] pipeline **on a background isolate** (so a
/// half-million-triangle scan never janks the UI), and reports staged progress.
///
/// One place owns raw→clean. Both the post-capture auto-pass and the viewer's
/// manual "Optimize" button call [process] / [reclean] here, never MeshOptimizer
/// directly — so the behaviour can't drift between the two entry points.
class ScanProcessor {
  ScanProcessor._();

  /// Process a freshly-finished [scan], returning a new cleaned [Scan].
  ///
  /// Runs off the UI thread. [onStage] reports human-readable progress for the
  /// capture screen's spinner. [onDrift] fires after processing with the
  /// duplication analysis: `(factor, merged)` — factor ~1.0 is a clean single
  /// surface, ≥1.4 is drift-doubled. AUTOMATIC MERGING IS OFF by default
  /// ([autoDeDrift] = false): the analysis is always measured and reported,
  /// but the merge only runs when the caller explicitly opts in (or the user
  /// merges from the viewer banner) — a measured registration improvement has
  /// not been demonstrated yet, so the raw surface ships untouched.
  ///
  /// Metadata (loop, geo, calibration, planes) is carried through UNCHANGED;
  /// the point cloud's origin statement ([Scan.pointCloudOrigin]) is set to
  /// [PointCloudOrigin.processedMesh] — the cloud this scan saves IS the
  /// processed mesh's vertices. THE EXCEPTION is a scan the plugin handed
  /// over with origin `fused-voxels` ("points are the scan", CONTRACT v2
  /// section 1): its cloud keeps the plugin's fused points, arrays and
  /// origin; only the mesh is the by-product that gets cleaned. Safe on an
  /// empty scan (returns it untouched).
  ///
  /// With [vectorizePlanes] (default OFF), ONE extra pass runs AFTER the
  /// existing operations: [fitPlanes] fits parametric plane objects to the
  /// PROCESSED mesh, seeded from the scan's detected planes, and the result
  /// rides on the scan as [Scan.primitives] (persisted as the versioned
  /// `primitives.json` sidecar at save time). The flag OFF changes nothing —
  /// the output is byte-identical (test/vectorize_flagoff_golden_test.dart).
  /// The scan's voxel size comes from the diagnostics'
  /// `settings.voxelSizeMeters` when present, else the fitter's default.
  ///
  /// With [neutraliseColour] (default OFF), ONE extra step rewrites the
  /// processed mesh's vertex colours with the measured warm cast cancelled —
  /// see lib/mesh/colour_neutralise.dart. An ESTIMATE, applied here (the one
  /// place every export draws colours from) so the saved mesh, its point
  /// cloud and every export carry the SAME corrected colours; uncoloured
  /// meshes stay uncoloured. The flag OFF changes nothing — the colours come
  /// through byte-identical, and no metrics record the step.
  static Future<Scan> process(
    Scan scan, {
    void Function(ProcessStage stage)? onStage,
    void Function(double factor, bool merged)? onDrift,
    void Function(ProcessMetrics metrics)? onMetrics,
    bool autoDeDrift = false,
    bool vectorizePlanes = false,
    bool neutraliseColour = false,
  }) async {
    if (scan.mesh.isEmpty) {
      onStage?.call(ProcessStage.done);
      return scan;
    }

    // Parameters scale with how trustworthy the sensor was, and — for the
    // noisier depth-from-motion path — with the capture preset: a small
    // Object scan must not lose its fine detail to Room-tuned culling, and
    // an Outdoor scan's coarser, noisier surface wants a looser weld. This
    // is the "knows what to process" part — the decision the raw hand-off
    // never made.
    final params = _ProcessParams.forQuality(
      scan.quality,
      preset: scan.preset,
    );

    onStage?.call(ProcessStage.preparing);
    final request = _ProcessRequest(
      positions: scan.mesh.positions,
      indices: scan.mesh.indices,
      normals: scan.mesh.normals,
      colors: scan.mesh.colors,
      params: params,
      autoDeDrift: autoDeDrift,
      neutraliseColour: neutraliseColour,
    );

    onStage?.call(ProcessStage.cleaning);
    // compute() hops to an isolate; the heavy weld/island/decimate/normals run
    // there. The top-level entry point [_runProcess] must be a free function.
    final result = await compute(_runProcess, request);
    onDrift?.call(result.driftFactor, result.driftMerged);
    onMetrics?.call(result.metrics);

    onStage?.call(ProcessStage.done);
    final resultMesh = MeshData(
      positions: result.positions,
      indices: result.indices,
      normals: result.normals,
      colors: result.colors.isEmpty ? null : result.colors,
    );

    // Vectorize pass (flag OFF → skipped entirely): fit the plane objects on
    // the PROCESSED mesh, seeded from the scan's detected planes. Straighten
    // shares these same fitted planes (owner decision D4 — fitting IS
    // straightening), so the objects and the straightened mesh agree by
    // construction. Pure Dart and deterministic; the processed mesh here is
    // small enough that the pass runs in the order of milliseconds.
    List<PrimitiveObject>? primitives;
    if (vectorizePlanes && !resultMesh.isEmpty) {
      final options = PlaneFitOptions()
        ..voxelSizeMeters = voxelSizeFromDiagnosticsJson(scan.diagnosticsJson);
      final fit = fitPlanes(
        resultMesh,
        scan.planes,
        options: options,
        provisional: false,
        sourcePass: FitSource.finalPass,
        fittedMesh: FittedMesh.processed,
        scanId: scan.id,
      );
      primitives = List.unmodifiable(fit.objects);
    }

    // Points are the scan (CONTRACT v2 section 1): a fused-voxels cloud is
    // the scan's geometry and KEEPS its arrays (confidence, sample count,
    // class) — the weld/island/decimate pass above only rewrote the
    // by-product mesh, so the plugin's points are carried over untouched
    // with their fused-voxels origin. Every other scan is processed as
    // today: the cloud is rebuilt from the processed mesh's vertices and
    // the origin says so.
    final pointsAreTheScan =
        scan.pointCloudOrigin == PointCloudOrigin.fusedVoxels;
    final processedCloud = pointsAreTheScan
        ? scan.pointCloud
        : cloudFromMesh(resultMesh);
    final processedOrigin = pointsAreTheScan
        ? PointCloudOrigin.fusedVoxels
        : PointCloudOrigin.processedMesh;

    return Scan(
      id: scan.id,
      createdAt: scan.createdAt,
      quality: scan.quality,
      preset: scan.preset,
      name: scan.name,
      gravityAligned: scan.gravityAligned,
      pointCloud: processedCloud,
      // The saved cloud IS the processed mesh's vertices now — say so (the
      // fused-voxels case keeps both the cloud and its origin statement
      // above). The native cloud of today's paths (iOS: one last frame's
      // sceneDepth WITH confidence; Android: the fused TSDF surface) stays
      // behind only as the archived raw_* artifact.
      pointCloudOrigin: processedOrigin,
      planes: scan.planes,
      loop: scan.loop,
      geo: scan.geo,
      calibration: scan.calibration,
      diagnosticsJson: scan.diagnosticsJson,
      recordingPath: scan.recordingPath,
      mesh: resultMesh,
      primitives: primitives,
    );
  }

  /// Re-run cleanup on an already-loaded mesh (the viewer's manual button), at a
  /// caller-chosen triangle budget. Same isolate path as [process].
  static Future<MeshData> reclean(
    MeshData mesh, {
    int triangleBudget = 150000,
  }) async {
    if (mesh.isEmpty) return mesh;
    final request = _ProcessRequest(
      positions: mesh.positions,
      indices: mesh.indices,
      normals: mesh.normals,
      colors: mesh.colors,
      params: _ProcessParams(
        weldEpsilon: 0.002,
        minIslandTriangles: 40,
        triangleBudget: triangleBudget,
      ),
    );
    final r = await compute(_runProcess, request);
    return MeshData(
      positions: r.positions,
      indices: r.indices,
      normals: r.normals,
      colors: r.colors.isEmpty ? null : r.colors,
    );
  }
}

/// Coarse stages surfaced to the capture UI while processing runs.
enum ProcessStage { preparing, cleaning, done }

extension ProcessStageLabel on ProcessStage {
  String get label => switch (this) {
        ProcessStage.preparing => 'Preparing scan…',
        ProcessStage.cleaning => 'Cleaning & optimizing…',
        ProcessStage.done => 'Done',
      };
}

/// Cleanup parameters chosen from the capture quality AND, for the tunable
/// depth-from-motion path, the capture preset.
class _ProcessParams {
  const _ProcessParams({
    required this.weldEpsilon,
    required this.minIslandTriangles,
    required this.triangleBudget,
  });

  /// Metres — verts within this distance are merged. Looser for noisy sensors.
  final double weldEpsilon;

  /// Components smaller than this are treated as sensor speckle and dropped.
  final int minIslandTriangles;

  /// Decimate down to (at most) this many triangles for a phone-friendly result.
  final int triangleBudget;

  /// Depth-from-motion values per preset. Room (and unknown/absent presets)
  /// keeps the historical defaults; Object relaxes every threshold so a small
  /// subject keeps its fine parts (nothing welds away, no speckle culling of
  /// real detail, and the budget is high enough that small objects are never
  /// decimated at all); Outdoor welds and culls harder because distant
  /// depth-from-motion surfaces are noisier and sparser.
  static const _depthFromMotionRoom = _ProcessParams(
    weldEpsilon: 0.004,
    minIslandTriangles: 80,
    triangleBudget: 120000,
  );
  static const _depthFromMotionObject = _ProcessParams(
    weldEpsilon: 0.001,
    minIslandTriangles: 20,
    triangleBudget: 400000,
  );
  static const _depthFromMotionOutdoor = _ProcessParams(
    weldEpsilon: 0.006,
    minIslandTriangles: 200,
    triangleBudget: 200000,
  );

  /// [preset] only tunes the depth-from-motion path: LiDAR and unknown
  /// qualities keep their fixed parameters regardless of preset.
  ///
  /// The "never process a non-empty mesh to empty" safety net is structural,
  /// not numeric: [MeshOptimizer.removeSmallIslands] caps its cutoff at 10%
  /// of the largest component, so the largest island always survives any of
  /// these thresholds — only the tuning below changes.
  factory _ProcessParams.forQuality(CaptureQuality q, {ScanPreset? preset}) =>
      switch (q) {
        // LiDAR: trustworthy geometry — weld tight, keep detail, cull light.
        CaptureQuality.lidar => const _ProcessParams(
            weldEpsilon: 0.0015,
            minIslandTriangles: 30,
            triangleBudget: 200000,
          ),
        // Depth-from-motion: noisy — the preset decides how hard to clean.
        CaptureQuality.depthFromMotion => switch (preset) {
            ScanPreset.object => _depthFromMotionObject,
            ScanPreset.outdoor => _depthFromMotionOutdoor,
            ScanPreset.room || null => _depthFromMotionRoom,
          },
        CaptureQuality.unknown => const _ProcessParams(
            weldEpsilon: 0.003,
            minIslandTriangles: 60,
            triangleBudget: 150000,
          ),
      };
}

/// Isolate request payload. Only transferable typed data + plain fields cross the
/// isolate boundary; [MeshData]'s methods stay on the main side.
class _ProcessRequest {
  _ProcessRequest({
    required this.positions,
    required this.indices,
    required this.normals,
    required this.colors,
    required this.params,
    this.autoDeDrift = false,
    this.neutraliseColour = false,
  });
  final Float32List positions;
  final Uint32List indices;
  final Float32List normals;
  final Uint8List colors;
  final _ProcessParams params;
  final bool autoDeDrift;

  /// Opt-in estimated colour neutralisation (see colour_neutralise.dart) —
  /// applied to the processed colours at the END of the pipeline.
  final bool neutraliseColour;
}

/// Geometry facts measured before/after the clean pipeline — surfaced so a
/// capture can be audited (the finish diagnostics carry the native side).
class ProcessMetrics {
  const ProcessMetrics({
    required this.verticesBefore,
    required this.trianglesBefore,
    required this.verticesAfter,
    required this.trianglesAfter,
    required this.weldMerged,
    required this.islandTrianglesDropped,
    required this.decimated,
    required this.componentsBefore,
    required this.componentsAfter,
    this.colourNeutralised = false,
    this.colourCbOffset = 0,
    this.colourCrOffset = 0,
  });

  final int verticesBefore;
  final int trianglesBefore;
  final int verticesAfter;
  final int trianglesAfter;
  final int weldMerged;
  final int islandTrianglesDropped;
  final bool decimated;

  /// Fragmentation of the raw vs cleaned surface (separate connected
  /// components) — heavily fragmented extractions show up here immediately.
  final int componentsBefore;
  final int componentsAfter;

  /// True when the opt-in estimated colour neutralisation was applied to the
  /// processed colours (only possible when the mesh HAS colours). Default
  /// false — the step never ran and no colour was touched.
  final bool colourNeutralised;

  /// The measured chroma cast (YCbCr units from neutral, centred 128) that
  /// the neutralisation removed — see [ColourNeutralisation]. 0/0 when
  /// [colourNeutralised] is false.
  final double colourCbOffset;
  final double colourCrOffset;
}

class _ProcessResult {
  _ProcessResult({
    required this.positions,
    required this.indices,
    required this.normals,
    required this.colors,
    this.driftFactor = 1.0,
    this.driftMerged = false,
    required this.metrics,
  });
  final Float32List positions;
  final Uint32List indices;
  final Float32List normals;
  final Uint8List colors;

  /// Duplication factor of the final mesh (~1 clean, ≥1.4 doubled) and whether
  /// the pipeline fused overlapping copies.
  final double driftFactor;
  final bool driftMerged;
  final ProcessMetrics metrics;
}

/// Count connected components (by shared vertices) of a mesh — the
/// fragmentation metric for [ProcessMetrics].
int _componentCount(MeshData m) {
  if (m.isEmpty) return 0;
  final parent = Int32List(m.vertexCount);
  for (var i = 0; i < parent.length; i++) {
    parent[i] = i;
  }
  int find(int x) {
    while (parent[x] != x) {
      parent[x] = parent[parent[x]];
      x = parent[x];
    }
    return x;
  }
  for (var t = 0; t + 2 < m.indices.length; t += 3) {
    final ra = find(m.indices[t]), rb = find(m.indices[t + 1]);
    if (ra != rb) parent[ra] = rb;
    final rc = find(m.indices[t + 2]);
    if (rb != rc) parent[rb] = rc;
  }
  final roots = <int>{};
  for (var t = 0; t + 2 < m.indices.length; t += 3) {
    roots.add(find(m.indices[t]));
  }
  return roots.length;
}

/// Top-level isolate entry — runs the full clean pipeline. Must be a free
/// function (compute() can't take a closure or a static method with captured
/// state). Mirrors [MeshOptimizer.autoClean] but with quality-tuned parameters.
///
/// NON-DESTRUCTIVE: the request's typed data is never written — every stage
/// builds new buffers (pinned by test/scan_processor_test.dart).
_ProcessResult _runProcess(_ProcessRequest req) {
  final p = req.params;
  final beforeVerts = req.positions.length ~/ 3;
  final beforeTris = req.indices.length ~/ 3;
  var m = MeshData(
    positions: req.positions,
    indices: req.indices,
    normals: req.normals.isEmpty ? null : req.normals,
    colors: req.colors.isEmpty ? null : req.colors,
  );
  final componentsBefore = _componentCount(m);

  var weldMerged = 0;
  var islandsDropped = 0;
  var decimated = false;

  m = MeshOptimizer.weld(m, epsilon: p.weldEpsilon);
  weldMerged = beforeVerts - m.vertexCount;
  final trisAfterWeld = m.triangleCount;
  m = MeshOptimizer.removeSmallIslands(m, minTriangles: p.minIslandTriangles);
  islandsDropped = trisAfterWeld - m.triangleCount;
  if (m.triangleCount > p.triangleBudget) {
    m = MeshOptimizer.decimate(m, targetRatio: p.triangleBudget / m.triangleCount);
    decimated = true;
  }

  // De-drift, last before normals: the density-normalized analysis (see
  // DeDrift.analyze) ALWAYS runs and reports, but merging only happens when
  // the caller explicitly opted in ([autoDeDrift]) — without a measured
  // registration-based improvement, an automatic merge silently rewrites
  // geometry. The raw surface ships; the viewer's banner stays the explicit
  // path. Merge drops normals, so it must precede the normals rebuild.
  var driftFactor = 1.0;
  var driftMerged = false;
  if (m.triangleCount > 0) {
    final report = DeDrift.analyze(m);
    driftFactor = report.factor;
    if (report.doubled && req.autoDeDrift) {
      m = DeDrift.merge(m, cell: report.suggestedCell);
      driftMerged = true;
    }
  }

  m = MeshOptimizer.recomputeNormals(m);

  // Opt-in estimated colour neutralisation, LAST: it rewrites the colours of
  // the mesh that actually ships (uncoloured meshes pass through untouched —
  // see colour_neutralise.dart). The applied offsets ride the metrics so the
  // scan record can state the estimate.
  var colourNeutralised = false;
  var cbOffset = 0.0, crOffset = 0.0;
  if (req.neutraliseColour && m.hasColors) {
    const applied = ColourNeutralisation.measured;
    m.colors = neutraliseVertexColours(m.colors, n: applied);
    colourNeutralised = true;
    cbOffset = applied.castCb;
    crOffset = applied.castCr;
  }

  return _ProcessResult(
    positions: m.positions,
    indices: m.indices,
    normals: m.normals,
    colors: m.colors,
    driftFactor: driftFactor,
    driftMerged: driftMerged,
    metrics: ProcessMetrics(
      verticesBefore: beforeVerts,
      trianglesBefore: beforeTris,
      verticesAfter: m.vertexCount,
      trianglesAfter: m.triangleCount,
      weldMerged: weldMerged,
      islandTrianglesDropped: islandsDropped,
      decimated: decimated,
      componentsBefore: componentsBefore,
      componentsAfter: _componentCount(m),
      colourNeutralised: colourNeutralised,
      colourCbOffset: cbOffset,
      colourCrOffset: crOffset,
    ),
  );
}
