# Structura — Roadmap
Scaffold status and the ordered build after it. ✅ done · 🟡 partial · ⬜ next.

## Done (scaffold)
- ✅ Flutter project skeleton (pubspec, theme, home/capture/viewer screens)
- ✅ Scan data model (`MeshData`, `PointCloud`, `Scan`, honest `CaptureQuality`)
- ✅ Capture channel contract + STM1/STC1 binary codec
- ✅ Mesh optimization (weld · islands · vertex-cluster decimate · normals · autoClean)
- ✅ Exporters: OBJ, glTF/GLB, PLY (mesh + cloud), STL
- ✅ Export service (share sheet + save-to-Photos), USDZ native round-trip
- ✅ Unit tests for the pure-Dart core
- ✅ Docs (README, ARCHITECTURE, PRIVACY), Info.plist + AndroidManifest privacy

## Shipped
- ✅ **v0.1.0–v0.1.1** — CI APK pipeline (every push/PR; releases on `v*` tags);
  honest ARCore diagnostics with in-app install/update path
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
   points-fallback above 60k tris. `renderScanToPng()` gives the Photos render
   (`ui.PictureRecorder → toImage`). Camera math in `camera_math.dart`, tested.
2. ⬜ **iOS capture wiring** — AR camera platform view; register plugin in
   `AppDelegate`; sample camera colors onto mesh verts (COLOR_0).
3. 🟡 **Android capture wiring** — live depth→cloud fusion shipped (v0.1.2);
   TSDF-style weighted voxel fusion + Surface-Nets mesh extraction implemented
   on `feat/meshing` (v0.2.0) — on-device validation pending. Marching cubes
   can replace Surface Nets later if edge quality demands it.
4. ⬜ **USDZ exporters** — iOS Model I/O (`MDLAsset`); Android converter.
5. ⬜ **Measure tool** — tap-two-points distance; bounding-box readout in-viewport.
6. ⬜ **Editing** — crop-to-box, delete region, set ground plane / re-orient.
7. ⬜ **Isolate the heavy mesh ops** (`compute()`), progress UI.
8. 🟡 **Scan library** — persistence + geotagging + home grid in progress
   (auto-save, thumbnails, rename/delete, opt-in GPS with ARCore-world →
   East-North-Up alignment stored per scan — no VPS, no network).
9. ⬜ **Install/landing page** (GitHub Pages) once a device build runs.
10. ⬜ **Tighter outdoor georeferencing** — queued. The v0.1.3 geotag records a
   single compass reading at session start, and magnetometer heading is ±3–8°
   outdoors (far worse indoors). Planned: average the heading over the first
   few seconds of capture (circular mean across samples), store the spread with
   the scan as an honesty metric, and optionally re-read the heading at
   `finish()` to detect rotation drift between start and end. Still sensor-only:
   no VPS, no network, ARCore-world → East-North-Up convention unchanged.

## Known limitations
- Android `finish()` returns a coloured point cloud + empty mesh until the
  fuse+march step lands (viewer renders points mode; PLY-cloud export works).
- iOS capture is still the ARKit stub — the live capture loop exists on Android
  only.
- `.gltf` currently emits a self-contained GLB under the name; split gltf+bin later.
- Heavy ops run on the UI isolate for now (fine for small meshes).
