# Structura — Roadmap
Scaffold status and the ordered build after it. ✅ done · 🟡 partial · ⬜ next.

## Done (scaffold)
- ✅ Flutter project skeleton (pubspec, theme, home/capture/viewer screens)
- ✅ Scan data model (`MeshData`, `PointCloud`, `Scan`, honest `CaptureQuality`)
- ✅ Capture channel contract + STM1/STC1 binary codec
- ✅ Mesh optimization (weld · islands · vertex-cluster decimate · normals · autoClean)
- ✅ Exporters: OBJ, glTF/GLB, PLY (mesh + cloud), STL, DXF, LAS 1.4, E57,
  IFC 4x3, PDF scan report
- ✅ Export service (share sheet + save-to-Photos). USDZ native round-trip is
  **not implemented** — the `structura/export` channel has no native handler on
  either platform (Dart degrades to a typed `ExportException`)
- ✅ Unit tests for the pure-Dart core
- ✅ Docs (README, ARCHITECTURE, PRIVACY), Info.plist + AndroidManifest privacy

## Shipped
Version history, chronological. The validation state is stated per release
("not run on a phone" means desktop-compiled and desktop-tested only).

- ✅ **v0.1.0–v0.1.1** — CI APK pipeline (runs on pushes to `main` and
  `correctness-and-replay`, on every pull request and by hand; releases on
  `v*` tags); honest ARCore diagnostics with in-app install/update path
- ✅ **v0.1.2** — Android live capture: camera background + fused, coloured
  point cloud (DEPTH16 back-projection through camera-image intrinsics, YUV
  colour sampled per point), auto-orbiting coverage preview inset, saved as a
  coloured cloud through `ScanProcessor` into the viewer
- ✅ **v0.7.0** — screen kept on during scans; self-test out-of-memory fix (recursion);
  PDF scan report; LAS 1.4 / E57 / IFC 4x3 exports; `View in AR` availability;
  Outdoor preset. iOS parity batch 1 written (compiled later, with v0.14.0);
  iOS frame recording arrived in v0.15.4 and replay is still Android-only
- ✅ **v0.8.0** — scan precision fixes, per-preset processing, 'Straighten walls'
  (with undo), opt-in 'Flatter walls' switch, report Accuracy section.
  Open: seam correction from loop drift, larger voxel grid, range-limit
  validation on a real device recording
- ✅ **v0.9.0** — Vectorize Phase 1: plane objects after a scan (flag, default
  OFF), report rows, DXF/IFC export, DXF fixes. Not device-validated
- ✅ **v0.10.0** — Vectorize Phase 2: live fit during the scan with a verdict
  on whether more scanning is needed (Android, flag default OFF). Not
  device-validated
- ✅ **v0.11.0** — Vectorize Phase 3: live overlay drawing and drift
  handling (Android); fixes from a full code review, including lost
  recordings at scan start. Not device-validated
- ✅ **v0.12.0** — corridor fixes measured on a real recording (Room cutoff
  64, fitter searches unassigned points and merges surfaces, live fit from
  the first second)
- ✅ **v0.13.0** — scan quality batch: faster recording, tracked feature
  points, ceiling class, thick-surface merging, aim-to-fit preview,
  stabilising phase, graphics-processor rendering. Measured on three real
  Pixel 7a recordings; the release itself not run on a phone
- ✅ **v0.14.0** — iPhone app builds on GitHub CI; camera view, live fitting,
  overlays and surface preview on iPhone (compiled, not run on a device).
  Android unchanged
- ✅ **v0.15.0** — fixes from the code review of 2026-12-05 (exports, storage,
  capture screen, Android recording and session handling, iPhone mesh reading),
  and an optional, off-by-default hiding of scanned points behind nearer
  objects on Android. None of it has run on a phone; see `docs/HANDOVER.md`
- ✅ **v0.15.1** — same app code as v0.15.0; releases carry the unsigned iPhone
  file `Structura-ios-unsigned.ipa` and `app.json`
- ✅ **v0.15.2** — iPhone Info.plist standard entries; the v0.15.1 iPhone file
  could not be signed by sideloading tools
- ✅ **v0.15.3** — iPhone: camera and location access through Apple's own
  interfaces, refusal messages with an Open Settings path, app icons, fusion
  self-test. First confirmed run on an iPhone 15 Pro: signing, install and
  both prompts work
- ✅ **v0.15.4** — iPhone frame recording in the Android STR1 format at up to
  10 frames/s (`test/fixtures/ios_sample.str1`; since v0.16.0 that file is the
  version-6 recording of the iOS pipeline, pull request #61). Confirmed on the
  phone: install and prompts. On the phone, saving a scan failed (invalid
  diagnostics JSON) — fixed in v0.15.5
- ✅ **v0.15.5** — iPhone scan saving repaired (confirmed on the owner's
  iPhone 15 Pro; self-test OK, a scan saves); frame-recording linkage after
  checkpoints (desktop-tested, not run on a phone)
- ✅ **v0.15.6** — firm/doubtful plane standings, relative coverage bars, 12 s
  stall hint, untrained Gaussian splat seed export, viewer-only planar
  completion; recording cleanup. 819 Flutter + 260 JVM tests on the desktop;
  NOT run on a phone
- ✅ **v0.15.7** — capture screen: camera image hidden by default (owner
  decision), measured surface points in real colour on iPhone. Owner report
  from the phone: camera image hidden and the switch works; points did not
  always show real room colour
- ✅ **v0.15.8** — live scanned points take colour from the current camera
  frame first, stored views second. Compiled on GitHub, NOT run on a phone
- ✅ **v0.15.9** — mesh thinning sizes its grid off the surface, not the
  bounding box (Room_3 replay: 105,755 of 128,533 points kept where the old
  rule kept 3,988). Desktop-tested; NOT run on a phone

- ✅ **v0.15.10** — six changes from the external review and from the
  owner's phone test of v0.15.9: thinning of large scans keeps the surface
  and stays under the triangle limit (v0.15.9 saved 4,995 of 580,972 points
  on a corridor scan), plane repair (duplicate walls, one floor level,
  outlines with corners), firm planes by default in DXF and IFC, the origin
  of the saved point cloud, saved scans linked to their recording, and an
  optional colour neutralisation switch. Desktop-tested; NOT run on a phone

- ✅ **v0.15.11** — four changes. (1) PTS point-cloud export with a
  provenance block, one LAS 1.4 correction, LAZ not built (I08, read
  back with laspy and Open3D). (2) Check spans withheld from the scale fit
  and an accuracy verdict in the report and PDF (I03, measurement only;
  no loop seam is shown because iPhone scans store no camera positions).
  (3) Coverage guidance during and after a scan: seen, well-observed and
  stale cells, floor and ceiling goals, tracking state and scene-size
  warnings (I04; guidance only). (4) A small same-class patch on the floor
  or ceiling inside the larger surface's footprint is no longer a second
  level (I07 follow-up; found on the owner's Corridor_2c scan). All
  four compiled and tested on the desktop; none run on a phone. The floor
  rule was checked by hand against that one scan and not seen working in
  a fit reproduced here.

- ✅ **v0.15.12** — nine changes in six pull requests (#47–#52). Three fixes for
  the owner's phone test of v0.15.11 (iPhone 15 Pro): (1) the review
  bundle sheet keeps its notes field and save button above the keyboard
  and closes it on an outside tap. (2) Measuring by tapping the 3D view
  picks among mesh points, and the viewer fits a phone screen: lists
  scroll, the 3D view keeps half the height, larger text and buttons.
  (3) The fit tells ground from ceiling by a mid-height with 1 % of the
  points trimmed at each end, so a real ceiling stays a ceiling (I07;
  found on Corridor_2C). Five on the capture side: (4) a scan-area-full
  marker and a walk-path mini-map on the scan screen (Android only).
  (5) Less weight for Android depth beyond 4 m, down to a quarter at
  6 m — on by default (the owner's decision of 2026-12-15), **not
  validated on a device**: no scan was taken with it, none replayed as a
  fusion result. (9) A switch in the capture setup sheet turns the
  far-depth weight off for one Room or Outdoor scan on Android; off
  counts every pixel at full weight. (6) No geometry from ARKit frames
  with limited tracking (iPhone). (7) Android recordings of version 5;
  older ones replay as captured. (8) The plane fit: pipe points
  are set aside before fitting, a wide floor is claimed in full, isolated
  points are removed before the fit (I07; shown on ten synthetic scenes
  and four real scans on the desktop). The fit is slower than before:
  1.3 to 3.3 times the time on every input measured. All compiled and
  tested on the desktop; none run on a phone.
- ✅ **v0.15.13** — the iPhone capture fixes of the external review of
  2026-12-16 (one pull request, #54; R33 in `DECISIONS.md`). The owner's
  corridor scan (`Corridor_2C`, taken with v0.15.11; the colour path is
  the same in v0.15.12) was nowhere near Dot3D. Measured on that one
  take, with its recording and its saved mesh: (1) every vertex colour
  was read about 90° off its vertex; it is now read at a landscape
  pinhole projection. (2) Nothing checked that the colouring view saw
  the vertex — 72.8 % of the vertices were coloured through a depth
  contradiction; a view now counts only if its depth map agrees (2 cm +
  2 %, a 3×3 window). (3) The colour is the score-weighted mean of the
  best 4 views instead of one. (4) The ring of camera views holds 144
  reduced copies (640 wide, plus the depth map; 0.66 MB each) instead of
  24 full ones and drops the most redundant view, not the oldest — the
  ring of 24 had held only the last 62.9 s of the 164.4 s take. (5) The
  iPhone point cloud is no longer mirrored top-bottom. In a simulation of
  the new rule on the recording the median colour deviation falls from
  83.6 to 15.5 levels. Not in the simulation, so not measured: the turn
  weight of the eviction, the live preview's depth gate and its 48-view
  lookback. Unchanged: the scan is still ARKit's mesh (30 mm between
  vertices), no depth is fused on the phone, colours are not normalised
  for exposure. The Swift was compiled by the CI only; none of it ran on
  a phone.
- ✅ **v0.16.0** — "Points are the scan": the saved point cloud becomes
  the scan itself, on both platforms (six pull requests, #57 #58 #60 #59
  #56 #61; R34 in `DECISIONS.md`). On the iPhone a scan now fuses every
  recorded depth frame into one point cloud on the phone, instead of
  keeping only the last frame's cloud: each fused point carries the mean
  colour, the mean confidence and a per-point sample count, and the pose
  is corrected to the estimated floor before the fusion (#56). Every
  fused point also gets a semantic class from ARKit's per-face labels
  (wall, floor, ceiling, door, window, table/seat; nearest face centroid
  within 0.10 m, else none), and the classes reach the LAS, E57, PLY and
  PTS exports together with the sample counts (#57, #59). Android gains
  STR1 recording version 6 — per-frame light, pose-correction and
  second-depth sections behind their own flag bytes plus a settings
  header JSON — and reads it back, with the replay overrides `voxelCap`,
  `poseCorrection` and `confidenceMode` and a phase-0 replay sweep over
  three recorded takes (#58): in all twelve sweep cells the true voxel
  counts (up to 11,222,481 voxels in one cell) exceed today's
  1,500,000-voxel cap and none reaches the sweep cap of 12,000,000.
  Android saves the per-voxel sample count into the STC1 cloud (section
  flag `0x4`) and states the origin `pointCloudOrigin: "fused-voxels"`
  (#60); the count is one observation = one depth sample's update of one
  voxel in the truncation band — not a count of distinct depth samples.
  One Details-panel switch records the second depth map on either
  platform (iPhone `recordSmoothedDepth`, Android `recordFullDepth`,
  default off), a scale calibration now scales points, planes and fitted
  objects exactly once, a straighten snaps the fused points together
  with the mesh and Undo gives them back (#57, #59). The committed
  sample `test/fixtures/ios_sample.str1` is replaced by the version-6
  recording the iOS pipeline on `main` writes — byte-identical from
  Linux and GitHub's macos-15 runner, 96,489 bytes, sha256
  `3ca0d328…4f1b0` — and an Android JVM test reads and replays it
  (#61); never recorded on an iPhone.
  Not in this release: R4 full-rate recording (60 Hz); the keyframe ring
  measured as built; a mesh from points; the Android floor estimate per
  frame (its writer sets `hasPoseFix = 0`); exposure normalisation;
  grey-world normalisation; the Android room preset (phase 0 reports,
  the owner decides).
  Compiled and tested by CI and on one Linux machine; nothing of it ran
  on a phone; the twelve acceptance rows of the two plans stay open
  until a take of a place Dot3D has scanned.
Feature highlights without a single version:

- ✅ **Fusion self-test diagnostics** — `runSelfTest` channel method runs the
  staged synthetic-cube roundtrip (`ScanFusionSelfTest`) on a worker thread;
  Diagnostics screen (home app bar) shows device capability checks plus
  per-stage error (RMS/max mm), so an unusable scan localizes to a named
  failing stage — or proves the ARCore depth/pose input was the problem
- ✅ **Pipeline de-drift (the "two toilets" fix)** — `DeDrift` is wired into
  `ScanProcessor`: density-normalized duplication analysis (area-derived
  spacing, so dense TSDF meshes don't false-alarm) runs on every scan —
  analysis on, automatic merge off — and reports the factor honestly; merging
  stays a manual viewer action until a measured registration improvement
  exists. Also fixes the simulated scan path (independent per-copy jitter used
  to shatter the room into 3.4k islands and process to an EMPTY scan) and adds
  an islands safety net: a non-empty mesh can never process to empty
- ✅ **Loop-closure detection (360° scans)** — `LoopClosureTracker` feeds
  camera poses per tracking frame, measures the walked path and the seam
  offset when the camera physically returns to its start; the HUD says
  "Loop closed · seam ≈ X cm" live, and finish() ships the measurement
  with the scan (`scan.json` `loop` metadata) so the de-drift pass knows
  what it's fusing. The measurement exists; verified correction is not
  implemented (Android only — iPhone sends no loop measurement)
- ✅ **3D viewport** (`lib/ui/mesh_view.dart`) — interactive software renderer
  (no GL plugin): orbit/pan/pinch, painter's-algorithm depth sort, headlight
  lambert, solid/wireframe/points/confidence modes, FOV-fit framing, auto
  points-fallback above 400k tris (60k before v0.13.0; the graphics processor
  draws the triangles since v0.13.0). `renderScanToPng()` gives the Photos render
  (`ui.PictureRecorder → toImage`). Camera math in `camera_math.dart`, tested
- ✅ **Android capture wiring** — live TSDF + Surface-Nets meshing shipped
  (v0.2.1) and user-validated on a Pixel 7a: "geometry seems usable, needs
  slow movement". v0.3.1 added camera-config and capture-throughput
  diagnostics to the HUD. Marching cubes can replace Surface Nets later if
  edge quality demands it
- ✅ **Far-depth distance weight (Android)** — depth beyond 4 m counts less
  in the fusion (full weight to 4 m, floored at 0.25 from 6 m), ON by
  default, with a switch in the capture setup sheet (Android only, Room
  and Outdoor — hidden for Object, whose preset caps depth at 2.5 m while
  the band starts at 4 m; OFF sends `distanceWeight: false`, ON sends
  nothing). NOT validated on a device
- ✅ **Measure tool** — tap-two-points distance; bounding-box readout
  in-viewport. Shipped in v0.2.1
- ✅ **Scan library** — persistence (`lib/storage/scan_store.dart`: scan.json +
  stm1/stc1 + raw blobs + primitives.json + thumbnail + geojson), home grid
  with thumbnails, rename/delete and a visible overflow menu
  (`lib/ui/home_screen.dart`), opt-in GPS with ARCore-world → East-North-Up
  alignment stored per scan — no VPS, no network
- ✅ **Heavy mesh ops isolated** — `ScanProcessor` runs the ops via `compute()`
  on a background isolate and reports `ProcessStage` progress
- 🟡 **iOS capture wiring** — real ARKit capture in
  `ios/Runner/StructuraCapturePlugin.swift` (ARSessionDelegate; `ARMeshAnchor`
  fusion into STM1/STC1 at finish; keyframe-based vertex colouring), and
  `StructuraArPlugin.swift` presents scans via AR Quick Look. The plugin emits
  coverage/frameCount/vertexCount/keyframes events plus status and typed
  capture-state events, and finish/checkpoint send `diagnostics`
  (settings/counters/sessionStats) and `planes`. Phone-run since v0.15.3
  (prompts, self-test, saving since v0.15.5; Room_1/Room_2 captured with it);
  the v0.15.6–v0.15.9 fixes are not phone-confirmed and replay is not ported

## Next
Ordered by the accepted external review of 2026-12-13 (DECISIONS.md R18/R23):
phone qualification and measurement first, visualisation research last.

1. ⬜ **I01 — Phone-qualify v0.15.9** on three iPhone scenes (Room_2-like,
   9 m corridor, ceiling); publish counts, failures and replay retention
   before further feature work.
2. ⬜ **I02 — Same-room reference benchmark**: one independently measured room
   scanned with Dot3D and Structura, three paired runs; report surface-distance
   median/p95, completeness at 5 cm, five known-span errors, repeatability and
   region/ceiling coverage.
3. 🟡 **I03 — Minimum accuracy assurance** (check spans and verdict merged in v0.15.11, desktop-tested; not run on a phone; loop seam needs stored poses and is open): multiple control/check spans (at
   least two withheld from calibration) and the loop-seam measurement ported
   to iPhone poses — measurement only, no geometry correction.
4. 🟡 **I04 — Absolute coverage guidance** (coverage line and warnings merged in v0.15.11, desktop-tested; not run on a phone; iPhone gives no poses and no memory value): stored surface cells (seen /
   well-observed / stale), ceiling/floor goals, tracking state and
   scene-size/memory warnings; coverage colour stays an explicit alternative
   to real colour.
5. ⬜ **I05 — Colour correctness and calibration**: test YCbCr matrix/range,
   transfer function, orientation and exposure with swatches; one colour
   policy for live and saved output.
6. 🟡 **I06 — Point-cloud provenance and confidence** (origin statement merged in v0.15.10, desktop-tested; the rest of the item is open): preserve source
   metadata, keep raw STC1 diagnostic-only, export the whole processed cloud
   by default, represent absent confidence as absent.
7. 🟡 **I07 — Plane fitting and export gating** (code merged in v0.15.10; the mid-height rule, pipe exclusion, full floors and the outlier fence merged in v0.15.12, desktop-tested on synthetic scenes and four real scans, slower than before; not run on a phone; the rest of the item is open): merge coplanar duplicates,
   detect incompatible gravity classes, non-convex outlines; DXF/IFC default
   to firm planes, doubtful only on request on a separate layer.
8. 🟡 **I08 — Open-format interoperability** (PTS export and one LAS 1.4 correction merged in v0.15.11, read back with open-source readers; LAZ and tests with commercial readers are open): add PTS and LAZ, standardise
   units/RGB/provenance, round-trip through independent readers; proprietary
   RCS/POD deferred.
9. ⬜ **I09 — Large-scan envelope**: measure and bound iPhone long-scan memory
   and checkpoint stalls before Append.
10. ⬜ **I10 — Professional review workflow**: area, crop/delete/re-orient and
    notes first; a simple floor plan only from firm planes (after I03/I07).
11. ⬜ **I11 — Verified optimisation, then Append**: calibrated AprilTags,
    scale/control constraints, verified geometric loops, a pose table behind
    an off switch; Append last, gated on independent checks improving.

## Explicitly later
Deferred by the review of 2026-12-13 until I01–I11 are done:

- ⬜ **USDZ / AR** — Model I/O exporter and AR Quick Look / AR view (no native
  handler exists today).
- ⬜ **Photo / TrueDepth modes** — photogrammetry and front-camera capture.
- ⬜ **Web sharing** — offline viewer/bundle first; a shareable web link would
  conflict with the no-network policy.
- ⬜ **Trained splats / NeRF** — training and rendering stay research-grade;
  the untrained seed export exists.
- Carried over, unscheduled: GitHub Pages install page; tighter outdoor
  georeferencing (heading averaging); expandable live preview.

## Known limitations
- iOS capture is a real ARKit implementation (`StructuraCapturePlugin.swift`,
  LiDAR Scene Reconstruction) emitting coverage/frameCount/vertexCount/
  keyframes events plus status and typed capture-state events, and
  finish/checkpoint send `diagnostics` (settings/counters/sessionStats) and
  `planes`. The Xcode project is tracked (`ios/Runner.xcodeproj`, iOS 14.0
  and up) and the app is built by `.github/workflows/ios-build.yml`. It has
  run on the owner's iPhone 15 Pro since v0.15.3 (prompts, self-test, saving
  since v0.15.5, capture used for Room_1/Room_2); the v0.15.6–v0.15.9 fixes
  are not phone-confirmed, and nothing of v0.16.0 ran on a phone
  (DECISIONS.md R34).
- iPhone specifics: since v0.16.0 the point cloud of a finished scan is
  fused on the phone from every valid depth sample of every fused frame
  (voxel-mean; sample count, mean confidence, class per point) instead of
  the last camera frame — compiled by CI, not run on a phone (DECISIONS.md
  R34); on Android it is the whole fused scan, since v0.16.0 with a sample
  count per vertex; the loop-closure measurement is not sent on iPhone;
  camera keyframes are kept within a memory budget (144 since v0.15.13);
  the mesh is encoded off the main thread and its index width follows
  ARKit's index size. Frame recording is ported (v0.15.4, Android format;
  version 6 since v0.16.0); replay exists only in the Android engine.
- Plane fitter: outlines are convex hulls, so an L-shaped wall exports with
  its inner corner cut off; the live verdict's "extent captured" is relative
  to the densest plane of the same pass, so the first small wall patch can
  count as captured.
- USDZ export and "View in AR" are not available on either platform (no
  native `structura/export` handler).
- `.gltf` currently emits a self-contained GLB under the name; split gltf+bin later.
- The iPhone checkpoint processes the whole scan on the main thread and can
  freeze the screen; the shared mesh processing otherwise runs on a background
  isolate.
