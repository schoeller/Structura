# STRUCTURA VECTORIZE — Agent Master Brief
# Semantic vectorized civil-engineering objects with live overlay
# Status: refined direction (v4). Read this file fully before your session task.

This is the refined version of the owner's brief. Changes from v1 are listed at
the end so they can be reviewed in one place.

## Context (agent: read only these files before starting any phase)
- docs/ARCHITECTURE.md (data flow, capture contract, STR1 replay, binary blob layouts)
- ROADMAP.md (Shipped v0.8.0 + Known limitations)
- docs/HANDOVER.md (verification commands, toolchain paths, known limitations)
- lib/mesh/scan_processor.dart, lib/mesh/optimize.dart
- lib/mesh/regularize.dart (plane snapping, per-plane flatness, tilt, right angles,
  wall-to-wall measurements — the "Straighten walls" geometry)
- lib/mesh/straighten.dart (the switchable Straighten-walls policy and undo)
- lib/model/capture_report.dart (the Report tab and the PDF both read this)
- lib/export/ifc_exporter.dart, lib/export/exporters.dart (DXF)
- docs/EVALUATION-PLAN.md if present
Do not explore the host/native code beyond the files a phase explicitly names.

## Product goal
After and during a scan, Structura recognizes civil-engineering objects in the
mesh — ground surface, road, wall, column, trench, pipeline, sheet-pile wall —
as PARAMETRIC primitives (planes, cylinders, plane-intersection profiles) with
per-object fit residual, rendered live in the scan scene as translucent
overlays and exported through the existing IFC 4x3 / DXF exporters.

Every fitted object is a VECTOR: a parametric primitive plus its outline, in the
scan's coordinate frame. A sheet-pile wall is recognized and exported as a
sheet-pile object, a column as a column, and so on. A plane that cannot be
classed is still exported as an "unclassified plane"; nothing detected is
dropped for lack of a class.

## Accepted behaviors (decided by owner, do not revisit)
- Overlay lag of ~1-2 s is accepted and intended; not a defect.
- Live re-fitting (objects changing while more data arrives) is expected
  behavior; visualize it via confidence, never hide it.
- Drift handling is REQUIRED and bounded (see Phase 3):
  - during a scan, drift is detected and disclosed — affected objects are
    labelled provisional and the seam is reported;
  - after finish, objects are re-fitted on the final mesh and those are
    authoritative;
  - mid-session re-warping of the scan is out of scope.

## Non-negotiables (repo culture)
- On-device, offline, no new network behavior, no analytics.
- Honest metrics only: report "fit residual (RMS mm)" and "inliers / extent
  covered". Never the word "accuracy" for a fit. Provisional live objects must
  be labelled provisional in UI and report.
- Non-destructive passes: input buffers never written; feature flags default
  OFF until device-validated; existing flag-OFF output must stay byte-identical
  (golden tests, including the committed reference fixtures).
- Pure-Dart modules for all fitting, model, persistence and export logic
  (isolate-safe, no Flutter imports), so the iOS capture path inherits them
  unchanged.
- No new dependencies without the owner's approval.
- Every threshold is a named constant in one place per module, doc-commented
  "unvalidated until device-tested", and logged to DECISIONS.md.
- Fresh session per phase. One phase per session. Update DECISIONS.md (beside
  ROADMAP.md; create if absent) and append one section to
  docs/ARCHITECTURE.md per phase. Never modify ROADMAP.md ownership sections.
- All work is for both platforms unless the owner has explicitly deferred a
  part (the live overlay on iOS is deferred).

## Object model (define in Phase 1, all later phases build on it)
PrimitiveObject {
  id,
  class (ground | road | wall | sheetPile | column | pipeline | trench | unclassified),
  primitive (plane{n, d} | cylinder{axis, r} | profile{planeRefs}),
  // Pose of the object in the scan's coordinate frame. Keep it as a separate,
  // swappable field from day one so a later phase can re-anchor it without
  // touching the fit.
  frame: centroid + basis,
  origin (scan frame at fit time: "live" grid frame or final mesh),
  inlierCount, inlierRatio, extentCovered,
  rmsMm,
  confidence,
  provisional (bool) + staleness,
  sourcePass (live | final),
  fittedMesh (raw | straightened),
  bboxExtent
}

## Phase plan — one session each, in order

### Phase 1 — V1 plane fitter (post-capture, no ML)
Files: new lib/vectorize/plane_objects.dart (model), plane_fit.dart,
persistence.dart; edit lib/mesh/scan_processor.dart, the exporters, the PDF
report code. Import from lib/mesh/regularize.dart; leave lib/mesh/straighten.dart
untouched.
1. Seeding and clustering
   - Seed clusters from the scan's detected planes when the scan has them
     (Android and iOS both record planes with outlines, normals and extents).
   - When there are none, seed from a dominant-normal histogram.
   - Refine each cluster by region growing: normal similarity above a constant,
     distance band of AT LEAST one voxel size (a fixed 2 cm band is finer than
     the Room preset's 3 cm voxels). Then refine by weighted least squares,
     weighting by per-vertex confidence where it exists.
   - Minimum region size as a named constant.
2. Rule-based classing V1 (geometry only)
   - Near-horizontal and below the scan's mid-height → ground.
   - Near-vertical → wall.
   - Near-vertical, tall and narrow, with a periodic ripple across its width
     → sheet-pile candidate at reduced confidence. Its vector form is the
     plane plus the ripple parameters (period, amplitude) when the ripple is
     measurable, otherwise the plane alone with class sheet-pile candidate.
     (Unvalidated: real sheet piles are corrugated; if the ripple test is
     unreliable, report it.)
   - Every other plane → "unclassified plane", still a vector object.
   - Road is NOT assigned by geometry. Roads lie at ground level, so height
     cannot separate them from ground. Road is a user tag in the review until
     Phase 4.
3. Flag `vectorizePlanes` (default OFF) in ScanProcessor after the existing
   operations.
4. Fitting objects IS straightening (owner's decision). One set of fitted
   planes drives both:
   - fit the objects on the mesh as it is after the existing processing steps;
   - "Straighten walls" snaps the mesh to THOSE fitted planes (today it snaps
     to the phone's detected planes; with `vectorizePlanes` ON it uses the
     fitted objects instead — generalise lib/mesh/regularize.dart to accept
     them, and keep its current behaviour byte-identical when the flag is OFF);
   - because the mesh is snapped to the same planes the objects were fitted
     to, the objects and the straightened mesh agree by construction. The
     report states the residual as scanned ("as scanned") and after snapping
     ("after straightening").
5. Persistence: write a versioned `primitives.json` beside the scan (schema
   version field; unknown or newer versions load as "no objects", never throw).
   Include it in the review bundle. Old scans without the file load unchanged.
6. Report Accuracy section: one row per object (class, provisional or final,
   inliers and extent covered, RMS mm). Exports: DXF — one closed outline
   per object; IFC — ground → IfcSlab, wall → IfcWall, sheet pile → IfcPile
   with the sheet-pile type (check the exact entity and type names against the
   IFC 4x3 schema before using them; IFC 4x3 also has road and trench entities
   for later phases). Flag OFF → exports and all other output byte-identical.
7. Tests: synthetic mesh (two walls, a floor, a ripple wall, Gaussian noise) →
   correct cluster count, sub-millimetre residual on clean input, graceful
   degradation with noise, no road assigned by geometry; golden flag-OFF test;
   persistence round trip and unknown-version tolerance; existing
   straighten-walls tests pass unchanged.
Done gate: `flutter test` green; report shows plane rows; DECISIONS.md records
D1 and D2 as "agent default, pending owner".

### Phase 2 — Live fit during the scan (Android) — the "is more scanning
needed?" judgement
Owner's requirement: objects are fitted DURING the scan, with the accepted
1-2 s lag, so the user can judge while scanning whether more scanning is needed.
Files named by the session when it starts: the Android capture plugin (snapshot
path only), the capture event channel, a new lib/vectorize/live_fit.dart and
lib/vectorize/coverage_verdict.dart (pure Dart), the capture HUD.
Flag `liveVectorize` (default OFF).
1. Live point stream: reuse the existing decimated point snapshot path that
   feeds the native inset view. Cap each update at a bounded number of points
   (a named constant of a few tens of thousands). Send positions and normals.
   Drop an update when busy; never queue it. No GL-thread allocation beyond
   pool reuse.
2. Dart isolate worker: refits the Phase 1 plane fitter on each snapshot,
   warm-started from the previous objects. Publishes an immutable list of
   PROVISIONAL objects (labelled provisional in every surface that shows them).
   Cadence is a named constant of about one second.
3. Coverage verdict (pure Dart, unit-tested): from the provisional objects and
   the observed-direction sectors already sent with progress events, decide
   what is missing and say why. Output one of: keep scanning (with the reason),
   or enough for a [room | object] scan (with what was found). Rules, all named
   constants: a wall counts as captured only above a minimum extent with no
   open edge; a room counts as enough when floor, ceiling and walls are found
   on all sides; never report a percentage as coverage or accuracy.
   Examples: "Keep scanning: the wall to your left is only partly captured",
   "Nothing captured behind you yet", "Enough for a room: floor, ceiling and
   walls on all sides".
4. HUD: the verdict is the single guidance line while recording; the Details
   section lists the provisional objects (class, inliers, residual,
   provisional). The compass ring may highlight directions with no object yet.
5. At finish the post-capture fit (Phase 1) is authoritative; live objects are
   discarded. Record in diagnostics how long the scan took to first reach
   "enough" (if it did).
6. iOS: no live point stream exists on iOS yet, so live fitting is
   Android-first. Say so in DECISIONS.md as a deferred item; post-capture
   fitting works on both platforms.
Tests: synthetic snapshot sequences → verdict changes from keep scanning to
enough only when the rules say so; open-edge walls do not count as captured;
worker output is immutable; flag OFF → byte-identical behaviour.
Done gate: on a device, a room scan shows the verdict line updating within
2 s of the geometry appearing.

### Phase 3 — V3 live overlay drawing + drift handling (required, Android only)
Files named by the session when it starts. Native: the Android capture view
renderer. Shared: the Phase 2 live stream and worker. iOS: deferred (step 7).
1. Input: the provisional objects published by the Phase 2 worker. No second
   snapshot path and no second worker.
2. Object geometry for drawing: each provisional object's outline in the scan
   frame, bounded to the extent actually captured.
3. Native overlay in the capture view: translucent per-class colours, opacity
   following confidence, drawn above the camera image. The 1-2 s trailing
   appearance is intended.
4. Drift handling (required, bounded as stated under Accepted behaviors):
   a. Mark objects stale and re-fit them at the next snapshot when tracking is
      lost and regained, or when the part of the grid they occupy changes beyond
      a named threshold. (ARCore has no "relocalization" callback; tracking
      state changes and pose jumps are the available signals.)
   b. While the measured loop seam exceeds a named constant, do not create new
      objects in the seam region. On loop closure, re-fit the affected region
      within a bounded budget. If the density-normalized duplication check
      transfers to a live window, apply it live; otherwise detect, disclose
      (dim the objects and report the seam) and correct only at finish. Log
      which variant shipped in DECISIONS.md.
   c. At finish, re-fit on the final mesh; those objects are authoritative.
      Live objects are labelled provisional in the report.
   d. Anchor binding is NOT required: objects fitted from the live grid are
      already expressed in the camera session's own coordinate frame, which
      does not change during a scan.
5. STR1: record the snapshot cadence. Golden replay test: the replayed overlay
   converges to the post-capture objects within a named tolerance.
6. Tests: synthetic scenes with an injected tracking loss and an injected seam
   offset → re-fit occurs, no crash, staleness reported honestly.
7. iOS: the live overlay is Android-only for now (owner's decision). Record
   this in DECISIONS.md as a deferred item. Post-capture fitting, the vector
   objects and export work on iOS regardless.
Non-goals: no pose-graph or SLAM, no mid-session re-warping, no image
re-localization.
Done gate: on a device, a scan of a wall-floor corner shows the overlay within
2 s; objects re-fit after an injected tracking loss; replay golden test green.

### Phase 4 — V2 cylinders + trench profiles
Files: new lib/vectorize/cylinder_fit.dart, profile_fit.dart; wired like
Phase 1 behind flag `vectorizeCylinders` (default OFF).
1. Cylinder fit on the points not claimed by planes (Gaussian-Newton or Pratt;
   self-contained, no new dependencies): column (near-vertical axis) and
   pipeline (any axis). Minimum radius, maximum radius and aspect ratio are
   named constants.
2. Trench: two opposing, parallel vertical planes below the ground plane, with
   a minimum separation → a profile object from the plane intersections.
   Class "trench" only when the geometry is unambiguous, else "unclassified".
3. IFC: column → IfcColumn, pipeline → IfcPipeSegment, trench → the IFC 4x3
   trench entity if it exists, else IfcElementAssembly. Document the mapping
   honestly in the report.
4. Tests: synthetic cylinder scene and synthetic trench box scene; residual
   thresholds as named constants.
Done gate: tests green; flag-OFF golden tests still green.

### Phase 5 — Semantic labels from ARCore Scene Semantics (Outdoor, Android)
Replaces the earlier plan of running a TensorFlow Lite segmentation model: no
model to train and no new dependency. Scene Semantics is part of the ARCore SDK
already in use. It works outdoors only, in portrait orientation, and on devices
that support the Depth API (the Pixel 7a does). It has no iOS equivalent.
Files named by the session when it starts: the Android capture plugin and
packet worker, the STR1 format and replay, the Dart fitting code, the exporters.
Flag `semanticLabels` (default OFF).
1. Labels: ARCore gives a label and a confidence per camera pixel. The labels
   are sky, building, tree, road, vehicle, sidewalk, terrain, structure, water,
   object, person. Google rates sky, building, tree, road and vehicle as more
   reliable, and sidewalk, terrain, structure, water and object as less
   reliable.
2. Carry the label onto geometry: each scan point takes the label of the camera
   pixel it came from, using the existing depth-to-pixel mapping. Store the
   per-object label counts (a vote), never the label image per frame.
3. Classification per object:
   - The label with a clear majority of an object's points suggests its class.
   - Geometry overrides the label: a label that contradicts the shape (for
     example "road" on a vertical plane) makes the object unclassified, and the
     label is kept as a note.
   - When no label has a clear majority, the object stays unclassified and the
     rule-based class (if any) is kept as a note.
   - Objects classed this way are labelled "suggested by the on-device model"
     and remain editable by the user.
   - Minimum majority share and minimum confidence are named constants,
     unvalidated until device-tested.
4. Scope: apply to the Outdoor preset only. The API is not intended for indoor
   scenes. Indoors, and on iOS, the rule-based classification and user tags
   remain the only source of classes.
5. IFC mapping for labelled objects (checked against the IFC 4x3 schema):
   | Label | IFC 4x3 entity |
   |---|---|
   | building | near-vertical plane: IfcWall; high near-horizontal plane: IfcRoof; otherwise IfcBuildingElementProxy |
   | terrain | IfcGeographicElement; IfcEarthworksCut only when the shape is a sloped cut |
   | road | IfcRoad |
   | sidewalk | IfcPavement with the object name "Sidewalk" (IfcSidewalk does not exist) |
   | tree | IfcGeographicElement with the object name "Tree" (IfcVegetation does not exist) |
   | water | IfcGeographicElement with the object name "Water" (IfcWaterbody does not exist) |
   | structure | IfcBuildingElementProxy, or IfcBridge where the geometry supports it |
   | sky, person, vehicle, object | not exported |
   Verify every entity and type name with an IFC reader before shipping.
6. STR1 and replay: extend the recording with the per-object label votes and
   the snapshot cadence (versioned, backward compatible; old recordings replay
   unchanged).
7. Tests: synthetic label votes → correct majority class; a contradicting label
   → unclassified with the label as a note; no majority → rule-based class kept;
   flag OFF → byte-identical output; IFC entity counts.
Done gate: replay with synthetic votes classifies a road and a façade correctly;
old recordings replay unchanged; golden tests green.

## Future primitives (preview only — not in any current phase)
Do not implement these in Phases 1-4. They are listed so the object model is
not designed in a way that blocks them.

| Primitive | Parameters | Used for | How it would be fitted |
|---|---|---|---|
| Curved wall (cylinder section) | axis, radius, start and end angle | curved façades, tunnel walls, tanks, retaining walls | fit a cylinder to points not claimed by planes, then trim it to the angular range covered |
| Sloped ramp | a tilted plane plus its lower and upper edge lines | ramps, embankments, sloped slabs | a plane that is neither horizontal nor vertical, bounded by two measured edge lines |
| Pipe with bends (swept cylinder) | axis line, radius, list of bend points and bend angles | pipelines, handrails, cables | fit straight cylinder runs first, then join neighbouring runs at their bend points |
| Stairs | direction, step count, rise, run | staircases | a sequence of small parallel treads at regular height intervals |
| Cone / frustum | axis, two radii, height | hoppers, piles, tapered columns, manhole shafts | least squares fit to points left over after cylinders |
| Smooth surface (quadric) | centre, axes, curvature | domes, dish shapes, erosion surfaces | fit a second-order surface to points no other primitive claims |

Known limits (unvalidated on a device):
- Curved wall: a large-radius curve looks nearly flat at scan resolution. A
  20 m radius wall over a 2 m span deviates from a straight line by about
  2.5 cm, close to the Room voxel size, so gentle curves may be classed as
  flat walls unless the object is long enough.
- Sloped ramp: the tilted plane is simple; detecting its edges reliably is
  the harder part.
- Pipe with bends: depends on the straight cylinder fit (Phase 2); short
  bends are often not resolved in a scan, so neighbouring runs may not meet
  cleanly.
- Stairs: step heights must be well above the voxel size. At the Outdoor
  preset's 5 cm voxels, a normal 16 cm step is only three voxels tall.
- Cone and smooth surface: fitted to leftover points, so they depend on the
  earlier classes being correct first.

Suggested order if these are taken up later: sloped ramp, curved wall, pipe
with bends, then stairs, cone and smooth surface.

## Decision points (agent defaults now; a review session with the owner before
finalizing any threshold that affects shipped output)
- D1: cluster seeding — detected-plane seeds first, dominant-normal histogram
  as fallback (default).
- D2: road vs ground without ML — user tag at review time (default);
  automatic classification deferred to Phase 4.
- D3: which live drift variant shipped in Phase 3 (4b).
- D4 (decided by owner): fitting objects and straightening share one set of
  fitted planes (Phase 1, step 4).
- D5: the thresholds of the "is more scanning needed?" verdict (Phase 2, 3).

## Changes from v1
- Drift is now defined as detect + disclose during the scan, and a re-fit at
  finish; v1 called it a hard requirement while forbidding the methods that
  could correct it mid-scan.
- Anchor binding and "relocalization event" removed from Phase 3: ARCore has
  no such callback, and objects fitted from the live grid already live in the
  session's coordinate frame.
- iOS overlay: deferred by the owner's decision; post-capture work is for both
  platforms.
- Fitting and "Straighten walls" are one operation sharing the same fitted
  planes (owner's decision).
- Every detected plane is exported as a vector object, classed or not.
- Phase 5 now uses ARCore Scene Semantics (Outdoor, Android) instead of a
  TensorFlow Lite model. The IFC mapping was corrected: IfcSidewalk,
  IfcVegetation and IfcWaterbody do not exist in IFC 4x3.
- Live fitting moved ahead of cylinders: it is now Phase 2, so the user can
  judge during a scan whether more scanning is needed. Drawing translucent
  overlays and drift handling follow in Phase 3; cylinders and trenches moved
  to Phase 4; semantic labels to Phase 5.
- Plane seeding now starts from the planes every scan already records, on both
  platforms; the histogram is the fallback.
- The distance band is tied to the voxel size instead of a fixed 2 cm.
- The rule "near-horizontal above a height → road" was removed: roads are at
  ground level.
- Sheet pile → IfcPile rather than IfcWall; road and trench entities noted
  for IFC 4x3, to be verified against the schema.
- Added: persistence of objects, inclusion in the review bundle, which mesh is
  fitted, a cap on live snapshot size, reuse of the existing snapshot path,
  and the current file list (the TensorFlow Lite approval was later dropped
  when Phase 5 moved to ARCore Scene Semantics).
