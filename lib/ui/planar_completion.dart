/// Planar completion — the viewer-only "where does the scan have gaps" overlay.
///
/// For each fitted plane object ([PrimitiveObject]) a flat, translucent
/// surface is drawn over the object's outline at the object's own plane, so
/// the user can see where the scan has gaps. The surfaces are INFERRED, and
/// the honest-limits rule is on screen while the switch is on: outlines are
/// convex hulls, so the inner corner of an L-shaped wall is cut off.
///
/// Drawing only: nothing here touches the scan's mesh, the exports or
/// `primitives.json` — the completion exists in the paint pass alone and is
/// never persisted (viewer switch, default OFF, kept in memory for the app
/// session).
library;

import 'package:flutter/material.dart';
import 'package:vector_math/vector_math_64.dart' as vm;

import '../vectorize/plane_objects.dart';
import 'mesh_render.dart' show MeshFrame;

/// The viewer switch's label.
const String planarCompletionLabel = 'Planar completion (inferred)';

/// Always-visible caption while the completion is on — honest labelling of
/// what is inferred, that it is not scanned geometry, and the known
/// convex-hull limit.
const String planarCompletionCaption =
    'Inferred flat surfaces from the fitted planes — not scanned geometry; '
    'inner corners are cut off';

/// The short reason shown when the scan has no fitted plane objects (the
/// switch is disabled — there is nothing to complete from).
const String planarCompletionNoPlanesReason = 'no fitted planes';

/// Completion colours, violet on purpose: distinct from the mesh's blue-grey
/// (0xBFC7D2), the viewer's cyan accent (0xFF4CC2FF) and the amber measure
/// markers (0xFFFFB454). A low-opacity fill plus a solid outline, so a
/// completion can never read as scanned surface — the scanned geometry shows
/// through the fill, and the outline marks the inferred extent.
const Color planarCompletionFillColor = Color(0x2E9C4DFF);
const Color planarCompletionOutlineColor = Color(0xE6B06CFF);

/// One world-space completion triangle: a fan slice of an object's outline.
typedef PlanarCompletionTriangle = (vm.Vector3 a, vm.Vector3 b, vm.Vector3 c);

/// Fan-triangulate one object's closed outline at its own plane. Outlines are
/// convex hulls (fit contract), so a fan around the first vertex is exact —
/// which is also the known limit: the inferred surface spans the hull, not
/// the true (possibly concave) wall.
///
/// Degenerate slices (collinear or duplicate outline points) are skipped, so
/// the count is at most `outline.length − 2` per object.
List<PlanarCompletionTriangle> planarCompletionTriangles(
  PrimitiveObject object,
) {
  final outline = object.outline;
  final triangles = <PlanarCompletionTriangle>[];
  if (outline.length < 3) return triangles;
  final a = outline.first;
  for (var i = 1; i + 1 < outline.length; i++) {
    final b = outline[i];
    final c = outline[i + 1];
    final area2 = (b - a).cross(c - a).length;
    if (!area2.isFinite || area2 < 1e-9) continue;
    triangles.add((
      vm.Vector3.copy(a),
      vm.Vector3.copy(b),
      vm.Vector3.copy(c),
    ),);
  }
  return triangles;
}

/// Project one object's outline to screen space; null when ANY vertex is
/// behind the camera — a half-clipped polygon would wrap across the view, so
/// the whole surface is skipped for that frame instead.
List<Offset>? planarCompletionPolygon(
  PrimitiveObject object,
  Offset? Function(vm.Vector3) project,
) {
  if (object.outline.length < 3) return null;
  final screen = <Offset>[];
  for (final p in object.outline) {
    final s = project(p);
    if (s == null) return null;
    screen.add(s);
  }
  return screen;
}

/// Draw the translucent completion surface for every object: one filled,
/// outlined polygon per object at the object's own plane (the outline points
/// lie on it by the fit contract). Called by the mesh painter AFTER the mesh,
/// so the low-alpha fill lets the scanned surface read through; runs in the
/// same per-camera paint pass as the mesh — nothing redraws per frame beyond
/// what the viewer already does.
void paintPlanarCompletion(
  Canvas canvas,
  List<PrimitiveObject> objects,
  MeshFrame frame,
) {
  if (objects.isEmpty) return;
  final fill = Paint()
    ..style = PaintingStyle.fill
    ..color = planarCompletionFillColor;
  final edge = Paint()
    ..style = PaintingStyle.stroke
    ..strokeWidth = 1.4
    ..color = planarCompletionOutlineColor;
  for (final o in objects) {
    final poly = planarCompletionPolygon(o, frame.project);
    if (poly == null) continue;
    final path = Path()..addPolygon(poly, true);
    canvas.drawPath(path, fill);
    canvas.drawPath(path, edge);
  }
}
