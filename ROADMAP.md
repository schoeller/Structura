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
- ✅ **v0.9.0** — Vectorize Phase 1: plane objects after a scan (flag, default
  OFF), report rows, DXF/IFC export, DXF fixes. - ✅ **v0.10.0** — Vectorize Phase 2: live fit during the scan with a verdict
  on whether more scanning is needed (Android, flag default OFF).
- ✅ **v0.11.0** — Vectorize Phase 3: live overlay drawing and drift
  handling (Android); fixes from a full code review, including lost
  recordings at scan start.
- ✅ **v0.12.0** — corridor fixes measured on a real recording (Room cutoff
  64, fitter searches unassigned points and merges surfaces, live fit from
  the first second).
- ✅ **v0.13.0** — scan quality batch: faster recording, tracked feature
  points, ceiling class, thick-surface merging, aim-to-fit preview,
  stabilising phase, graphics-processor rendering.
- ✅ **v0.15.0** — fixes from the code review of 2026-12-05 (exports, storage,
  capture screen, Android recording and session handling, iPhone mesh reading),
  and an optional, off-by-default hiding of scanned points behind nearer
  objects on Android. None of it has run on a phone; see `docs/HANDOVER.md`.
- ✅ **v0.14.0** — iPhone app builds on GitHub CI; camera view, live fitting,
  overlays and surface preview on iPhone (compiled, not run on a device).
- ✅ **v0.8.0** — scan precision fixes, per-preset processing, 'Straighten walls'
  (with undo), opt-in 'Flatter walls' switch, report Accuracy section.
  Open: seam correction from loop drift, larger voxel grid, range-limit
  validation on a real device recording.
- ✅ **v0.7.0** — screen kept on during scans; self-test out-of-memory fix (recursion);
  PDF scan report; LAS 1.4 / E57 / IFC 4x3 exports; `View in AR` availability;
  Outdoor preset. iOS parity batch 1 is written but **not compiled or tested**
  (needs a Mac build); iOS frame recording and replay are still missing.
- ✅ **v0.1.0–v0.1.1** — CI APK pipeline (runs on pushes to `main` and
  `correctness-and-replay`, on every pull request and by hand; releases on
  `v*` tags); honest ARCore diagnostics with in-app install/update path
- ✅ **v0.1.2 — Android live capture**: camera background + fused, coloured
  point cloud (DEPTH16 back-projection through camera-image intrinsics, YUV
  colour sampled per point), auto-orbiting coverage preview inset, saved as a
  coloured cloud through `ScanProcessor` into the viewer
- ✅ **Fusion self-test diagnostics** — `runSelfTest` channel method runs the
  staged synthetic-cube roundtrip (`ScanFusionSelfTest`) on a worker thread;
  Diagnostics screen (home app bar) shows device capability checks plus
  per-stage error (RMS/max mm), so an unusable scan localizes to a named
  failing stage — or proves the ARCore depth/pose input was the problem
- ✅ **Pipeline de-drift (the "two toilets" fix)** — `DeDrift` is wired into
  `ScanProcessor`: density-normalized duplication analysis (area-derived
  spacing, so dense TSDF meshes don't false-alarm) auto-fuses drift-doubled
  surfaces during the post-capture pass, reports the factor honestly; the
  viewer banner remains as the manual fallback. Also fixes the simulated
  scan path (independent per-copy jitter used to shatter the room into
  3.4k islands and process to an EMPTY scan) and adds an islands safety
  net: a non-empty mesh can never process to empty
- ✅ **Loop-closure detection (360° scans)** — `LoopClosureTracker` feeds
  camera poses per tracking frame, measures the walked path and the seam
  offset when the camera physically returns to its start; the HUD says
  "Loop closed · seam ≈ X cm" live, and finish() ships the measurement
  with the scan (`scan.json` `loop` metadata) so the de-drift pass knows
  what it's fusing. Measures the seam honestly — closing it needs image
  re-localization, still open

## Next
1. ✅ **3D viewport** (`lib/ui/mesh_view.dart`) — interactive software renderer
   (no GL plugin): orbit/pan/pinch, painter's-algorithm depth sort, headlight
   lambert, solid/wireframe/points/confidence modes, FOV-fit framing, auto
   points-fallback above 400k tris (60k before v0.13.0; the graphics processor
   draws the triangles since v0.13.0). `renderScanToPng()` gives the Photos render
   (`ui.PictureRecorder → toImage`). Camera math in `camera_math.dart`, tested.
2. 🟡 **iOS capture wiring** — real ARKit capture in
   `ios/Runner/StructuraCapturePlugin.swift` (ARSessionDelegate; `ARMeshAnchor`
   fusion into STM1/STC1 at finish; keyframe-based vertex colouring), and
   `StructuraArPlugin.swift` presents scans via AR Quick Look. The plugin now
   emits coverage/frameCount/vertexCount/keyframes events plus status and
   typed capture-state events, and finish/checkpoint send `diagnostics`
   (settings/counters/sessionStats) and `planes`. Honest caveat: compiled by
   the iOS CI workflow since v0.14.0 but never run on a device — so the
   device-validated live capture loop remains Android-only in practice.
3. ✅ **Android capture wiring** — live TSDF + Surface-Nets meshing shipped
   (v0.2.1) and user-validated on a Pixel 7a: "geometry seems usable, needs
   slow movement". v0.3.1 added camera-config and capture-throughput
   diagnostics to the HUD. Marching cubes can replace Surface Nets later if
   edge quality demands it.
4. ⬜ **USDZ exporters** — iOS Model I/O (`MDLAsset`); Android converter.
5. ✅ **Measure tool** — tap-two-points distance; bounding-box readout
   in-viewport. Shipped in v0.2.1.
6. ⬜ **Editing** — crop-to-box, delete region, set ground plane / re-orient.
7. ⬜ **Isolate the heavy mesh ops** (`compute()`), progress UI.
8. ✅ **Scan library** — persistence (`lib/storage/scan_store.dart`: scan.json +
   stm1/stc1 + thumbnail + geojson), home grid with thumbnails, rename/delete
   and a visible overflow menu (`lib/ui/home_screen.dart`), opt-in GPS with
   ARCore-world → East-North-Up alignment stored per scan — no VPS, no network.
9. ⬜ **Install/landing page** (GitHub Pages) once a device build runs.
10. ⬜ **Tighter outdoor georeferencing** — queued. The v0.1.3 geotag records a
   single compass reading at session start, and magnetometer heading is ±3–8°
   outdoors (far worse indoors). Planned: average the heading over the first
   few seconds of capture (circular mean across samples), store the spread with
   the scan as an honesty metric, and optionally re-read the heading at
   `finish()` to detect rotation drift between start and end. Still sensor-only:
   no VPS, no network, ARCore-world → East-North-Up convention unchanged.
11. 🟡 **Capture UX, Phase 3** — Phase 1 shipped in v0.4.0 (setup sheet from
    "New Scan", explicit capture state machine with Pause/Resume, discard
    confirmation and empty-scan guard, HUD with vertex count + elapsed time —
    no coverage percentage — light theme following the system) and Phase 2 in
    v0.5.0 (post-capture 3D/Report review with Done / Scan Again / Discard,
    saved/unsaved state, Android session statistics, iOS status + typed-state
    events, local review bundles). Phase 3 shipped in the v0.6.0 release
    (not device-validated): spatial
    coverage instead of the voxel-count budget, gap direction in the camera
    frame, native checkpoint/resume behind "Continue scanning". Still open:
    expandable live preview and scan annotations.
12. ⬜ **Loop closure and multi-session registration (both platforms)** —
    queued on 2026-12-11, not started. Automatic merging stays OFF and the
    uncorrected capture path stays unchanged until an improvement is measured.
    Work waits for: phone checks on both devices; a measured drift metric on
    real scans; and three decisions in `DECISIONS.md` (Kotlin fusion against
    a new native core for re-fusion under corrected poses; ARKit's saved world
    map against a pose-graph layer on iPhone; adding GTSAM, small_gicp and the
    AprilTag library to both builds). Then, in order: inventory of poses,
    depth and feature points per platform → pose capture and keyframes →
    re-fusion from a pose table → pose graph with verified loops → AprilTags
    across sessions (together with marker calibration) → report of what was
    corrected. Details in `docs/HANDOVER.md`, section 6, item 4.

## Known limitations
- iOS capture is a real ARKit implementation (`StructuraCapturePlugin.swift`,
  LiDAR Scene Reconstruction) emitting coverage/frameCount/vertexCount/
  keyframes events plus status and typed capture-state events, and
  finish/checkpoint send `diagnostics` (settings/counters/sessionStats) and
  `planes`. The Xcode project is tracked (`ios/Runner.xcodeproj`, iOS 14.0
  and up) and the app is built by `.github/workflows/ios-build.yml`, but it
  has never been run on an iPhone.
- iPhone specifics: the point cloud of a finished scan comes from the last
  camera frame only (Android: the whole fused scan); the loop-closure
  measurement is not sent on iPhone; camera keyframes are kept within a
  memory budget; the mesh is encoded off the main thread and its index width
  follows ARKit's index size; frame recording and replay are not ported.
- Plane fitter: outlines are convex hulls, so an L-shaped wall exports with
  its inner corner cut off; the live verdict's "extent captured" is relative
  to the densest plane of the same pass, so the first small wall patch can
  count as captured.
- USDZ export and "View in AR" are not available on either platform (no
  native `structura/export` handler).
- `.gltf` currently emits a self-contained GLB under the name; split gltf+bin later.
- Heavy ops run on the UI isolate for now (fine for small meshes).
