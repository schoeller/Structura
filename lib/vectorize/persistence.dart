import 'dart:convert';

import '../model/scan.dart';
import 'plane_objects.dart';

/// vectorize/persistence — the versioned `primitives.json` sidecar and the
/// small pure helpers the app surfaces share for vector objects.
///
/// The sidecar lives BESIDE the scan (next to `scan.json`, never inside it):
///
/// ```json
/// {
///   "formatVersion": 1,
///   "fittedMesh": "processed",       // processed | straightened
///   "voxelSizeMeters": 0.03,
///   "pointCount": 123456,
///   "unclaimedPointCount": 789,
///   "objects": [ …PrimitiveObject.toJson()… ]
/// }
/// ```
///
/// Tolerance contract (never throws on load):
///   • missing file → no objects (the caller keeps `scan.primitives == null`);
///   • unknown or NEWER `formatVersion` → null — a schema this build does not
///     know must not be half-interpreted;
///   • unknown enum names inside an object degrade to the neutral member
///     ([VectorClass.unclassifiedPlane] etc.) — the core parser's contract;
///   • corrupt JSON → null.
///
/// Pure Dart: no Flutter imports, no I/O here (ScanStore owns the files), no
/// clocks, no Random — safe to run in an isolate.

/// The sidecar schema version this build writes. Bump ONLY for a breaking
/// change to the envelope; new object classes/fields do not require a bump
/// (parsers tolerate unknowns).
const int primitivesFormatVersion = 1;

/// The sidecar file name, relative to the scan directory.
const String primitivesFileName = 'primitives.json';

/// One decoded `primitives.json` — the envelope plus the objects.
class PrimitivesFile {
  const PrimitivesFile({
    required this.formatVersion,
    required this.fittedMesh,
    required this.voxelSizeMeters,
    required this.pointCount,
    required this.unclaimedPointCount,
    required this.objects,
  });

  final int formatVersion;
  final FittedMesh fittedMesh;
  final double voxelSizeMeters;
  final int pointCount;
  final int unclaimedPointCount;
  final List<PrimitiveObject> objects;
}

/// Encode the sidecar. Field order follows the documented envelope; the JSON
/// is pretty-printed so the review bundle stays human-readable.
const JsonEncoder _prettyJson = JsonEncoder.withIndent('  ');

String encodePrimitivesJson({
  required List<PrimitiveObject> objects,
  required FittedMesh fittedMesh,
  required double voxelSizeMeters,
  required int pointCount,
  required int unclaimedPointCount,
}) {
  return _prettyJson.convert({
    'formatVersion': primitivesFormatVersion,
    'fittedMesh': fittedMesh.name,
    'voxelSizeMeters': voxelSizeMeters.isFinite ? voxelSizeMeters : 0.0,
    'pointCount': pointCount,
    'unclaimedPointCount': unclaimedPointCount,
    'objects': [for (final o in objects) o.toJson()],
  });
}

/// Decode a sidecar. Returns null when the JSON is corrupt or the
/// `formatVersion` is unknown/newer (never throws). Objects are parsed by
/// the core's tolerant [PrimitiveObject.fromJson].
PrimitivesFile? decodePrimitivesJson(String raw) {
  Object? decoded;
  try {
    decoded = jsonDecode(raw);
  } catch (_) {
    return null;
  }
  if (decoded is! Map) return null;
  final version = decoded['formatVersion'];
  if (version is! int || version != primitivesFormatVersion) return null;
  final objects = <PrimitiveObject>[];
  final rawObjects = decoded['objects'];
  if (rawObjects is List) {
    for (final entry in rawObjects) {
      objects.add(PrimitiveObject.fromJson(entry));
    }
  }
  return PrimitivesFile(
    formatVersion: version,
    fittedMesh: _fittedMeshByName(decoded['fittedMesh']),
    voxelSizeMeters:
        decoded['voxelSizeMeters'] is num
            ? (decoded['voxelSizeMeters'] as num).toDouble()
            : 0.0,
    pointCount: decoded['pointCount'] is int
        ? decoded['pointCount'] as int
        : (decoded['pointCount'] is num
            ? (decoded['pointCount'] as num).toInt()
            : 0),
    unclaimedPointCount: decoded['unclaimedPointCount'] is int
        ? decoded['unclaimedPointCount'] as int
        : (decoded['unclaimedPointCount'] is num
            ? (decoded['unclaimedPointCount'] as num).toInt()
            : 0),
    objects: objects,
  );
}

FittedMesh _fittedMeshByName(Object? name) {
  if (name is String) {
    for (final v in FittedMesh.values) {
      if (v.name == name) return v;
    }
  }
  return FittedMesh.processed;
}

// ── save-time derivations ────────────────────────────────────────────────────

/// The voxel size the fit ran with: the scan diagnostics' recorded capture
/// setting when present (`settings.voxelSizeMeters`, or `settings.voxelSize`
/// — the key the Android plugin serializes), else the fitter's default.
/// The SAME derivation feeds [fitPlanes] and the sidecar writer, so the
/// header always matches the fit.
double voxelSizeFromDiagnosticsJson(String? diagnosticsJson) {
  if (diagnosticsJson != null) {
    try {
      final decoded = jsonDecode(diagnosticsJson);
      if (decoded is Map) {
        final settings = decoded['settings'];
        if (settings is Map) {
          for (final key in const ['voxelSizeMeters', 'voxelSize']) {
            final v = settings[key];
            if (v is num && v > 0) return v.toDouble();
          }
        }
      }
    } catch (_) {
      // Corrupt diagnostics → the default below. Never throws.
    }
  }
  return PlaneFitOptions.defaultVoxelSizeMeters;
}

/// Which mesh the objects describe, derived from the scan's own state: the
/// straighten record in processMetricsJson ("straightened": true) means the
/// current mesh is the one snapped to these same fitted planes; anything
/// else means the processed mesh the fit ran on. Straighten/undo rewrite
/// that record, so the derivation follows every mesh change exactly.
FittedMesh fittedMeshForScan(Scan scan) {
  final raw = scan.processMetricsJson;
  if (raw != null) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map && decoded['straightened'] == true) {
        return FittedMesh.straightened;
      }
    } catch (_) {
      // Corrupt metrics → the processed reading. Never throws.
    }
  }
  return FittedMesh.processed;
}

/// The sidecar's `unclaimedPointCount`, derived exactly the way the fitter
/// computes it: every vertex not claimed by a surviving object
/// (`pointCount − Σ inlierCount`, lib/vectorize/plane_fit.dart).
int unclaimedPointCountFor(List<PrimitiveObject> objects, int pointCount) {
  var claimed = 0;
  for (final o in objects) {
    if (o.inlierCount > 0 && o.inlierCount <= pointCount) {
      claimed += o.inlierCount;
    }
  }
  final rest = pointCount - claimed;
  return rest < 0 ? 0 : rest;
}

// ── road tag (decision D2: road is a user tag, never a geometry class) ───────

/// A plane counts as near-horizontal for un-tagging when |n·up| reaches
/// this. Unvalidated until device-tested.
const double kRoadUntagHorizontalNy = 0.8;

/// [o] re-classed as [cls]. [PrimitiveObject] is immutable, so the copy goes
/// through the object's own JSON round trip — stable against future fields.
PrimitiveObject withVectorClass(PrimitiveObject o, VectorClass cls) {
  final j = o.toJson();
  j['class'] = cls.name;
  return PrimitiveObject.fromJson(j);
}

/// Removing a road tag restores the class the geometry supports: a
/// near-horizontal plane returns to ground, anything else to unclassified.
/// (The pre-tag class is not stored — the sidecar schema stays the core's —
/// so the honest fallback is re-classing from the plane's own normal.)
PrimitiveObject withoutRoadTag(PrimitiveObject o) => withVectorClass(
      o,
      o.normal.y.abs() >= kRoadUntagHorizontalNy
          ? VectorClass.ground
          : VectorClass.unclassifiedPlane,
    );

/// True when the user could tag [o] as a road: ground and unclassified
/// planes only (never a wall, a sheet pile, or an existing road).
bool canTagAsRoad(PrimitiveObject o) =>
    o.cls == VectorClass.ground || o.cls == VectorClass.unclassifiedPlane;

// ── shared display wording (Report tab, PDF, viewer, exports) ────────────────

/// The honest human label of a vector class. Sheet piles are candidates by
/// construction (the ripple test is unvalidated on real corrugation).
String vectorClassLabel(VectorClass cls) => switch (cls) {
      VectorClass.ground => 'Ground',
      VectorClass.road => 'Road',
      VectorClass.wall => 'Wall',
      VectorClass.sheetPile => 'Sheet pile (candidate)',
      VectorClass.ceiling => 'Ceiling',
      VectorClass.unclassifiedPlane => 'Unclassified plane',
    };

/// DXF layer suffix for a class: `STRUCTURAVECTOR_<SUFFIX>`.
String vectorClassLayerSuffix(VectorClass cls) => switch (cls) {
      VectorClass.ground => 'GROUND',
      VectorClass.road => 'ROAD',
      VectorClass.wall => 'WALL',
      VectorClass.sheetPile => 'SHEETPILE',
      VectorClass.ceiling => 'CEILING',
      VectorClass.unclassifiedPlane => 'UNCLASSIFIED',
    };

// ── standing: firm vs doubtful support verdict (display-time only) ───────────

/// How strongly the facts a fitted plane object already carries support it:
/// [PlaneStanding.firm] — enough measured support to read the object as
/// drawn — or [PlaneStanding.doubtful] — the object stays on the map, in the
/// report and in every export, but the surfaces say plainly that its support
/// is thin. Derived at display time from fields the object already has;
/// never persisted, and never fed back into the fitter, the classes or the
/// exports.
enum PlaneStanding { firm, doubtful }

/// An object stands firm only with enough inlier points (support). 1000:
/// starting value from one real scan (iPhone 15 Pro, "Room_2", 67,884 mesh
/// points, 21 objects) where it separates 7 substantial planes (≥1,594
/// points) from 14 weak ones (≤962 points, of which the weakest carry
/// 135–452); to be confirmed on more scans.
const int kPlaneStandingMinInliers = 1000;

/// …and enough fit confidence ([PrimitiveObject.confidence],
/// √(inlierRatio × extentCovered)). 0.25: starting value from the same
/// scan, same caveat — its substantial planes all reach ≥0.38 confidence
/// while the weak tail sits at ≤0.18; to be confirmed on more scans.
const double kPlaneStandingMinConfidence = 0.25;

/// [o]'s standing, derived from the facts it carries. Null for provisional
/// objects — a live refit is labelled provisional everywhere, it is not
/// graded. Missing or unparsable numbers read as 0 (the tolerant parser's
/// contract), and a non-finite confidence never compares true, so damaged
/// objects degrade to doubtful: doubt is the honest default, never invented
/// confidence.
PlaneStanding? planeStanding(PrimitiveObject o) {
  if (o.provisional) return null;
  return o.inlierCount >= kPlaneStandingMinInliers &&
          o.confidence >= kPlaneStandingMinConfidence
      ? PlaneStanding.firm
      : PlaneStanding.doubtful;
}

/// The ONE dominating reason an object stands doubtful, as a short phrase
/// for a report row or list subtitle. The point count is the primary
/// support measure: a plane fitted from a handful of points is thin however
/// tidy the residual looks, so a sub-threshold count dominates ("only 162
/// points"); only a plane with plenty of points but a poor fit explains its
/// doubt through confidence ("confidence 0.09 low"). Only meaningful when
/// the object stands doubtful.
String planeStandingDoubtReason(PrimitiveObject o) =>
    o.inlierCount < kPlaneStandingMinInliers
        // A doubtful-by-points object is always below 1000, so no thousands
        // separator is needed here.
        ? 'only ${o.inlierCount} points'
        : 'confidence ${o.confidence.toStringAsFixed(2)} low';

/// "doubtful — only 162 points", the marker the report's object rows and the
/// viewer's object list show. Null when there is nothing to flag: firm
/// objects need no marker, and provisional objects carry no standing.
String? planeStandingMarker(PrimitiveObject o) =>
    planeStanding(o) == PlaneStanding.doubtful
        ? 'doubtful — ${planeStandingDoubtReason(o)}'
        : null;
