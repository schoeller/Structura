# Structura — Engineering Handover

Date: 2026-12-18 · Release: **v0.16.0** (version 0.16.0+46; "points are the scan" on both platforms in six pull requests, #57 #58 #60 #59 #56 #61: the iPhone fuses every recorded depth frame into one point cloud on the phone with per-point sample counts, mean confidence and classes from ARKit's per-face labels, Android writes and reads STR1 version 6 and saves the per-voxel sample count, the classes and counts reach the LAS, E57, PLY and PTS exports, and the committed iOS sample is the version-6 recording of the iOS pipeline; compiled by CI and on one Linux machine, none run on a phone — R34 in DECISIONS.md).
Development happens on feature branches; releases are tagged (`v*`).
Test device: Pixel 7a (ARCore depth-from-motion; no ToF/LiDAR)

---

## 1. What Structura is

A Flutter + ARCore 3D-scanning app for civil-engineering use: indoor
structural-plane recognition with metric dimensions, optional georeferenced
site context, measurement, and export to DXF/PLY/OBJ/STL/GLB/LAS/E57/IFC plus
a PDF report. Outdoor georeferencing through a visual positioning system (VPS)
is planned, not built. A depth-fusion "approximate mesh" mode is retained but
explicitly labeled — it is **not** metrology (see §7).

**Two quality paths by design** (decision log in `docs/QUALITY-REVIEW.md`):
1. **Recognition/registration path** (precision) — ARCore planes and,
   later, markers and on-device element recognition. This is the product
   direction. Planned, not started: ARCore Scene Semantics (outdoor only) and
   an opt-in VPS outdoor module (§6, items 7 and 8). Neither has any code yet.
2. **Depth-fusion path** (approximate) — TSDF + Surface-Nets meshing of
   ARCore raw depth. Validated to ~voxel-size accuracy by the calibration
   harness; limited by depth-from-motion physics on this hardware.

## 2. Repository map

```
lib/
  capture/capture_channel.dart   MethodChannel contract (start/pause/resume/
                                 finish, planes, presets) + MeshCodec (STM1/STC1);
                                 capture_preset.dart (Room/Object/Outdoor),
                                 coverage.dart, self_test.dart,
                                 synthetic_scan.dart (simulated scan)
  model/scan.dart                Scan, MeshData, PointCloud, ScanGeo, ScanPlaneInfo
  model/capture_report.dart      the capture report shown in Review and as PDF
  storage/scan_store.dart        persistence (scan.json + stm1/stc1 + thumb +
                                 geojson), geotag settings, root injectable
                                 for tests
  mesh/                          scan_processor.dart (cleanup pipeline),
                                 optimize.dart (MeshOptimizer), dedrift.dart
                                 (wired into ScanProcessor; auto-merge OFF by
                                 default, analysis always reported),
                                 straighten.dart / regularize.dart ("Straighten
                                 walls"), splat.dart / scan_summary.dart,
                                 vertex_colorizer.dart, llm_namer.dart
  vectorize/                     plane_fit.dart + plane_objects.dart (the fitter
                                 and its options), live_fit.dart +
                                 live_fit_isolate.dart (live fitting during a
                                 scan), live_aim.dart (aim-to-fit preview),
                                 live_overlay.dart (overlay payload),
                                 coverage_verdict.dart ("is more scanning
                                 needed?"), persistence.dart (primitives.json)
  review/                        review_bundle.dart + review_bundle_formats.dart
                                 (the local review-bundle zip)
  export/                        exporters.dart (OBJ/PLY/STL/DXF),
                                 gltf_exporter.dart, las_exporter.dart (LAS 1.4),
                                 e57_exporter.dart (E57), ifc_exporter.dart
                                 (IFC 4x3), report_pdf.dart (PDF scan report),
                                 export_service.dart (share sheet + Photos)
  ar/ar_service.dart             AR Quick Look / Scene Viewer launch
  ui/                            home (scan grid, geotag toggle), capture
                                 (presets, HUD, status line), viewer (shade modes,
                                 measure tool, planes list, export sheet),
                                 review screen + review-bundle sheet, diagnostics
                                 and recordings panels
android/app/src/main/kotlin/com/sinhaankur/structura/
  ScanFusion.kt                  TSDF voxel fusion + Surface-Nets extraction
                                 (worker thread; grid + codec state)
  FusionCore.kt                  pure fusion core: CaptureSettings, TsdfGrid,
                                 integration, live overlay codec
  FusionReplay.kt                replay of a recording through the shared
                                 fusion + extraction path
  Recording.kt                   STR1 frame recording (write + read, versions)
  SurfaceExtractor.kt            Surface-Nets extraction (mesh + cloud)
  SpatialCoverage.kt             sector/floor/ceiling coverage maths
  LoopClosureTracker.kt          walked path + seam offset measurement
  ArDepthRenderer.kt             GL loop: camera bg, raw-depth/confidence/camera-
                                 image copies, fusion feed, plane collection at
                                 finish, lifecycle state machine (GL-thread-only
                                 ARCore calls)
  ArDepthView.kt                 platform view (RGBA8+depth16 EGL, hybrid comp)
  StructuraCapturePlugin.kt      channel methods, async finish handshake,
                                 STM1/STC1 encoders (companion), geotag plane
                                 JSON, ARCore availability + install path
  ReviewBundlePlugin.kt          folder picker that writes the review zip
  ScanFusionSelfTest.kt          staged synthetic roundtrip self-test (engine —
                                 see §6: UI wiring is open)
  MainActivity.kt                plugin and platform-view registration
ios/Runner/
  Runner.xcodeproj/project.pbxproj  the Xcode project (tracked); iOS deployment
                                 target 14.0
  StructuraCapturePlugin.swift   ARKit LiDAR scene-reconstruction capture: live
                                 fitting keys, overlays, planes, session
                                 statistics, diagnostics
  ArViewFactory.swift, FeaturePoints.swift, SessionStats.swift,
  SpatialCoverage.swift, StructuraArPlugin.swift, ReviewBundlePlugin.swift
tool/calibration/                Dart calibration harness (TUM/ETH3D PNG16 +
                                 PLY-GT loaders, fusion replica, NN metrics,
                                 --selftest)
scripts/                         launcher-icon helper
.github/workflows/android-apk.yml  CI: analyze/test/build/sign/release
.github/workflows/ios-build.yml    CI: unsigned iPhone .ipa
DECISIONS.md                      every decision and threshold with the evidence behind it
ROADMAP.md                        status, ordered build, known limitations
PRIVACY.md                        privacy policy
docs/                            ARCHITECTURE, CAPABILITIES, COMPUTE-ACCELERATION,
                                 EVALUATION-PLAN, HANDOVER, IOS-CAPTURE-SPEC,
                                 QUALITY-REVIEW, SPLATTING-SPEC, VECTORIZE-BRIEF
```

(File list taken from `ls` on 2026-12-05. The one-line descriptions of the
files added to this map in that review are short; read them against the code.)

## 3. Toolchain + local setup

- Flutter **3.35.4**, JDK **17**, Android SDK (platform **36**, build-tools 36,
  **NDK 27.0.12077973** — pinned in `android/app/build.gradle` and preinstalled
  by CI with retries)
- All toolchains live in `.toolchains/` (gitignored):
  ```bash
  export PATH=$PWD/.toolchains/flutter/bin:$PATH
  export ANDROID_HOME=$PWD/.toolchains/android-sdk JAVA_HOME=$PWD/.toolchains/jdk17
  ```
- **Signing**: CI builds are signed with a stable keystore stored in GitHub
  secrets (`ANDROID_KEYSTORE_BASE64`, `ANDROID_STORE_PASSWORD`,
  `ANDROID_KEY_ALIAS`, `ANDROID_KEY_PASSWORD`). Backup copy +
  password: `~/.config/structura/`. Local builds without the env fall back to
  debug signing (do not mix local + CI installs on one phone).
- **Workflow**: analyze → test → NDK install (retries) → signed release build →
  artifact. The Android workflow runs on pushes to `main` and
  `correctness-and-replay`, on every pull request, on `v*` tags and by hand;
  `v*` tags additionally publish a GitHub Release.
  Release: bump `pubspec.yaml` version → push tag `vX.Y.Z`.
- **Third-party actions** in both workflows are pinned to the full commit
  hash behind the tag in the comment. To bump one, resolve the new tag to its
  commit with the GitHub API and change the hash and the comment together.

## 4. Verification commands

```bash
flutter analyze   # 0 errors; issue count at baseline parity (58)
flutter test --concurrency=2   # 728 test cases (invariants, store, capture UX, vectorize, native→Dart fixtures, recordings); lower concurrency avoids memory kills
# Gradle needs the toolchain env vars from §3:
export JAVA_HOME=$PWD/.toolchains/jdk17 ANDROID_HOME=$PWD/.toolchains/android-sdk
(cd android && ./gradlew :app:testDebugUnitTest)  # 258 tests: geometry/DDA/projective,
#   convergence, Surface-Nets/compaction, packet ownership, recording/replay/finish
flutter build apk --release
dart run tool/calibration/main.dart --selftest   # harness maths check
# Regenerate native→Dart fixtures after engine changes (run from repository root;
# scene.json carries SHA-256 digests checked by the Dart contract tests):
(cd android && STRUCTURA_FIXTURES_DIR="$PWD/../test/fixtures" \
  ./gradlew :app:testDebugUnitTest --tests '*ReplayDeterminismTest*')
```

Both suites are HARD GATES in `.github/workflows/android-apk.yml` (Dart tests
and the JVM suite run before the APK build). That workflow runs on pushes to
`main` and `correctness-and-replay`, on every pull request, on `v*` tags and by
hand — not on every push to every branch. The iPhone workflow
(`ios-build.yml`) runs on pushes to `feat/ios-ci`, `feat/ios-live` and `main`,
on `v*` tags, and on pull requests that touch `ios/`, `lib/`,
`pubspec.yaml` or the workflow file itself.

## 5. Release history

| Tag | Content |
|-----|---------|
| v0.16.0 | "Points are the scan" (R34; six pull requests #57 #58 #60 #59 #56 #61): the iPhone now fuses every recorded depth frame into one point cloud on the phone — voxel-mean, per-point sample count, mean confidence, pose corrected to the estimated floor — and gives each point a class from ARKit's per-face labels (nearest face centroid within 0.10 m, else none); per-point sampleCount and pointClass reach LAS, E57, PLY and PTS (LAS folds the app codes ≥32 to 1, its 5-bit field cannot hold them; E57 carries both in two non-standard prototype elements); Android records and reads STR1 version 6 (light, pose-correction and second-depth sections behind their flag bytes, a settings header JSON) with the replay overrides voxelCap/poseCorrection/confidenceMode, saves the per-voxel sample count (STC1 flag 0x4 — one observation = one depth sample's update of one voxel in the truncation band, not a count of distinct depth samples) and states pointCloudOrigin "fused-voxels"; one Details switch records the second depth map on either platform (default off); a scale calibration scales points, planes and fitted objects exactly once; a straighten of a fused scan snaps the points with the mesh and Undo restores them from a cloud.raw.stc1 backup; the committed test/fixtures/ios_sample.str1 is the version-6 recording of the iOS pipeline on main — byte-identical from Linux and GitHub's macos-15 runner (96,489 bytes, sha256 3ca0d328…4f1b0), read and replayed by the Android engine in a JVM test (#61); never recorded on an iPhone. Compiled by CI and on one Linux machine; none of it ran on a phone; the twelve acceptance rows of the two plans stay open. |
| v0.15.13 | The iPhone capture fixes of the external review of 2026-12-16 (#54, R33): the colour is read at a landscape pinhole projection instead of 90° off; a view counts only if its depth map agrees; the colour is the mean of the best 4 views; 144 reduced camera views instead of 24 full ones, the most redundant dropped; the point cloud is no longer mirrored. Simulated on the owner's recording: median colour deviation 83.6 → 15.5 levels. The Swift was compiled by the CI only; none run on a phone. |
| v0.15.12 | Nine changes in six pull requests (#47–#52), compiled and tested on the desktop, none run on a phone. (1) Review bundle sheet: padded by the keyboard, closed on an outside tap. (2) Measuring: a tap in measure mode picks among mesh points; the viewer's lists scroll and its text and buttons are phone-sized. (3) Ground or ceiling is decided by a mid-height with 1 % trimmed at each end (Corridor_2C: 1.47 m → 0.97 m), so the real ceiling stays a ceiling. (4) Android: a scan-area-full marker and a hideable mini-map of the walked path and the scanned area. (5) Android: depth beyond 4 m counts less, down to a quarter at 6 m; on by default; not validated on a device, no outcome measurement. (9) Android: a switch in the capture setup sheet turns the far-depth weight off for one Room or Outdoor scan. (6) iPhone: no geometry from frames with limited tracking; anchors ARKit still holds are re-added when tracking returns. (7) Android recordings of STR1 version 5; versions 1–4 replay with the weight off. (8) Plane fit: pipe points are set aside before fitting (needs sensor-facing normals; not on the live fit), each offset cluster is seeded with its own mean normal (deep-wide trench floor 28.1 % → 100 %), isolated points are removed before the fit (6 951 removed where 7 246 are planted, a comparison of counts). Ten synthetic scenes with normals: unclaimed 41 176 → 2 459, phantom planes 23 → 0. Fit time before → after on the corridor scan (76 827 points, desktop): final fit 161 → 303 ms, live fit 174 → 411 ms. Open: the saved unclaimed count ignores removed outliers and pipe points; the live fit on real scans is not the previous one's; details in DECISIONS.md R31. |
| v0.15.11 | Four changes, compiled and tested on the desktop, none run on a phone. (1) PTS export: a text point cloud in metres, one point per line (x y z intensity [r g b]), with a comment block at the end stating unit, colour, intensity and the origin of the cloud. Read back with laspy 2.7.0 and Open3D 0.20.0 on 5,000-point samples (positions and colours exact); commercial readers were not available. The LAS coordinate-system record now ends with a zero byte as LAS 1.4 requires. LAZ is not built. (2) Check spans: a known length entered as a check span is withheld from the scale fit and only tests it; the report and the PDF list every span with its signed difference and give a verdict from two withheld spans on (“Accuracy not checked” below two). Measurement only; no geometry is corrected. No loop seam line appears on real scans because iPhone scans do not store camera positions. (3) Coverage guidance: a line during and after the scan, for example “Covered 42% · floor goal 71% / ceiling goal 34% · tracking ok”, plus a warning when the scan outgrows the limits of its mode. Cells count as seen, well-observed (two delivered batches, a choice) or stale (tracking lost or 90 frames unseen). The iPhone app gives no memory value, so no memory warning is shown on iPhone. The 90-frame rule is not tested against real frame timing. (4) Floor patch: a small ground or ceiling inside the footprint of the larger one (at most 5% of its points, under 0.5 m from its plane, within 25°, 90% of its points inside its outline rectangle) is an unclassified plane instead of a second level. Found on the Corridor_2c scan of v0.15.10 (200-point doubtful second ground over the 11,863-point floor). Checked by hand against that scan’s saved objects (1.69%, 1.87°, 0.087 m, about 94% inside) and on a synthetic scene; the same fit on the saved mesh does not change (the patch is merged into the floor there). Not yet seen working on a phone. v0.15.10 on the phone (owner, Corridor_2c, 103 s, no tracking loss): thinning kept 103,016 of 155,482 points (99.2% of the point limit) where v0.15.9 had kept 4,995 of 580,972; the saved scan links to its recording of 1,020 frames. |
| v0.15.10 | Six changes, none run on a phone. (1) Thinning, found on a real iPhone scan of a corridor ("Corridor_2a", 144 s, 580,972 measured points, 1,069,866 triangles, limit 200,000 triangles): v0.15.9 saved 4,995 points and 10,493 triangles. Cause: distant stray geometry enlarged the measured size of the space and with it the lower limit of the thinning cell, so one coarse sample was saved. The rule now brackets the target and bisects on the measured triangle count and always returns the most detailed result under the limit; an independent review found and corrected two cases that could return more than the limit. Desktop: a mesh of the shape of that scan keeps 198,932 to 199,729 of 200,000 triangles; twelve adversarial rooms keep 88% to 100%; the slowest call took 1.97 s on a desktop (not measured on a phone). (2) Plane fitting: duplicate walls are merged, a scan keeps one floor and one ceiling level, a ceiling of tilted pieces is merged before it is judged, walls with an L or T shape get a rectilinear outline when the points clearly show it. Measured on the iPhone scan Room_2: 21 to 18 objects, floors 3 to 1, firm planes 7 to 8; one large merged wall is now two firm pieces. (3) DXF and IFC contain the firm fitted planes by default; doubtful planes only when asked for, on a separate layer (DXF: STRUCTURA_DOUBTFUL); the export sheet states how many planes were left out. (4) The saved point cloud states where it comes from (iPhone: last camera frame; Android: fused depth; after processing: mesh points) in the scan record, the report and the point exports; an unknown origin is written as unknown and a missing confidence is not written as 0. (5) Recording: a scan saved with "Record frames" on is linked to its closed recording and stores the final frame numbers; on the iPhone a part-way save now ends the recording first, so "Continue scanning" is not offered after a part-way save while recording is on. The iPhone side is three lines of Swift that are not compiled here. (6) Colour switch "Neutralise colours (estimate)", off by default, in the settings of the capture setup sheet: moves the colours of the saved mesh towards neutral by removing the measured warm cast; the live view is unchanged. Measured on Room_2: median colour (119,107,93) becomes (110,108,109). Compiled and tested on the desktop, NOT run on a phone. |
| v0.15.9 | Mesh processing, both platforms (found on a real iPhone scan of a corridor, "Room_3": 127,502 measured points became 2,707). The thinning that applies to scans over the triangle limit divided the longest side of the room into 48 steps (about 19 cm) and merged almost everything. It now estimates its cell size from the surface and reduces a mesh only until it is just under the triangle limit. Measured by a worker on a replay mesh with 243,626 triangles: old rule 3,988 points kept, new rule 105,755 points kept; the step takes about one second on a desktop instead of a few hundredths (not measured on a phone). Compiled and tested on the desktop, NOT run on a phone. |
| v0.15.8 | iPhone (owner report on v0.15.7: camera image fully hidden and the switch works; points did not always show real room colour). Correction: the live scanned points take their colour first from the current camera frame as they appear, and only from a stored camera view when they are no longer visible; a camera view is also stored after a 30 degree turn. Consequence: the live colour and the colour of the saved mesh can differ slightly, because the saved mesh is coloured from stored views only. Compiled on GitHub, NOT run on a phone. |
| v0.15.7 | Capture screen (owner decision, compiled and tested on the desktop, NOT run on a phone): the camera image is hidden by default; the background is one dark grey and the switch "Show camera image" (Details panel, remembered, default off) shows it again. Android had drawn measured points in real colour already; the iPhone now draws them in real colour from the stored camera views instead of white (white until the first view is stored, after about 35 cm of movement). The Details panel scrolls when it is too tall. The iPhone build of this change first failed on one line and passed after the correction. |
| v0.15.6 | Features of capability sections A and B, written by workers and combined; compiled and tested on the desktop (819 Flutter tests, 260 Android tests), NOT run on a phone. Report and viewer: every fitted plane is "firm" or "doubtful" (at least 1000 inlier points and confidence 0.25, starting values from one iPhone scan); the report says "15 walls (6 firm, 9 doubtful)" and doubts nothing without saying why. Capture screen, Details panel: bars for the coverage of eight directions, floor and ceiling, relative to the best-covered direction. Capture screen: a hint after 12 s without new surface (starting value). Export sheet: "Gaussian splat seed (untrained)", an untrained point set that needs training on a computer; usable only when the scan has a point cloud. Viewer: switch "Planar completion (inferred)" drawing flat surfaces over the fitted planes; shown only, never saved or exported. Both platforms: an unfinished recording is removed when a continued session dies in the background, after the scan session is closed. Not fixed: the capture Details panel overflows on a narrow screen with large text (noticed by a worker). |
| v0.15.5 | iPhone (confirmed on the owner's iPhone 15 Pro): a scan can be saved again — since v0.15.4 the iPhone's diagnostics text was not valid JSON, so every save failed, with frame recording on or off. The self-test's short camera session now asks for the depth map; it reports OK. A scan whose diagnostics text cannot be read is saved without that text instead of failing. Both platforms (found by reading the code, tested on the desktop, not run on a phone): a frame recording after a checkpoint is now linked to the saved scan after Done, and the recording folder is removed when the checkpoint scan is discarded. Still open from that: when the app goes to the background during "Continue scanning", the unfinished recording stays behind. |
| v0.15.0 | Fixes from the code review of 2026-12-05. None of it has run on a phone. Exports: LAS 1.4 header bounds in the specified order; IFC TrueNorth with two ratios; typed errors instead of crashes for infinite coordinates in LAS and GLB; a length check before the mesh decoder allocates; scan names the PDF font cannot draw are printed as escaped code points; E57 and IFC exports ask whether to include the location (default off). Storage: `scan.json` is written through a temporary file and renamed. Capture screen: the back gesture asks before it discards a live or unsaved scan; Finish cannot be sent twice; the `resume` probe after a checkpoint no longer restarts a session the user paused (only the Resume button does). Android: recordings store seven more fusion settings (older recordings still replay); a failed write stops the recording instead of leaving a torn block; the finish timeout closes the camera session; replay uses the same frame-time average as live capture; ceilings get their own overlay colour; scanned points are cleared when a new scan starts or the graphics context is recreated. New, off by default, Android only: scanned points fade out where the phone's depth shows a nearer surface (Details panel; DECISIONS.md R12). Sharing a frame recording asks for confirmation first. iPhone (compiled on CI, never run on a device): mesh indices read at the width ARKit reports; the result is encoded off the main thread; the photo-library usage string for saving to an album. 3D view: painting a smaller scan after a larger one no longer crashes. CI: actions pinned to commit hashes; retries in the iOS workflow. Documentation: README, ROADMAP, PRIVACY, ARCHITECTURE, IOS-CAPTURE-SPEC and DECISIONS corrected; GPU review added to COMPUTE-ACCELERATION.md. |
| v0.15.1 | Same app code as v0.15.0; the release additionally carries the unsigned iPhone file `Structura-ios-unsigned.ipa` and the machine-readable release description `app.json` beside the Android APK |
| v0.15.2 | Same app code as v0.15.0. iPhone: the app's Info.plist now carries the standard entries it lacked (executable name, dictionary version, development region, iPad launch screen); the `v0.15.1` iPhone file could not be signed by sideloading tools |
| v0.15.3 | iPhone: camera and location access are requested through Apple's own interfaces (the permission plugin refused on a real iPhone 15 Pro); refusal messages name the settings path and offer Open Settings; app icons generated from the Android launcher artwork; fusion self-test for iPhone (depth support, 3 s live depth session, mesh packing) |
| v0.15.4 | iPhone: frame recording. Scan frames (LiDAR depth, reduced camera image, pose, intrinsics) are written in the Android recording format at up to 10 frames per second and appear under Frame recordings. A sample written by the iPhone encoder on CI is committed as `test/fixtures/ios_sample.str1` and read by an Android test (since v0.16.0: the encoder's version-6 recording of the CI harness's three synthetic frames, pull request #61). Not replayable on the phone; not run on an iPhone |
| v0.1.0–v0.1.1 | CI APK pipeline; honest ARCore diagnostics + install path |
| v0.1.2 | depth-render fixes, Object/Room groundwork |
| v0.1.3 | scan persistence (auto-save, grid, rename/delete) + opt-in GPS geotagging (ARCore-world → ENU, no VPS) |
| v0.2.1 | TSDF + Surface-Nets meshing, Raw Depth + confidence gating + normal-angle weighting, depth-capable camera config, plane recognition layer, measure tool, DXF, review-batch fixes |
| v0.2.2 | depth-freshness-gate fix (inverted comparison dropped 100% of frames), depth-capable config filter hardening, presets end-to-end |
| v0.3.1 | capture geometry/replay correctness fixes, tolerant + strict ARCore image-plane layouts, camera-config and capture-throughput diagnostics (HUD + saved with each scan) |
| v0.4.0 | capture UX Phase 1: setup sheet from New Scan, explicit capture state machine with Pause/Resume, discard confirmation and empty-scan guard, HUD with point count + elapsed time (coverage percentage removed), typed capture status from Android, light theme following the system, scan-card overflow menu |
| v0.5.0 | capture UX Phase 2: post-capture 3D/Report review screen with Done / Scan Again / Discard, unsaved-scan state with Retry / Export / Discard, Android session statistics (duration, tracking, depth availability), iOS status events (uncompiled), local review bundle export (folder picker each time; no camera recordings; GPS only by opt-in) |
| v0.6.0 | capture UX Phase 3: spatial coverage compass with relative guidance (budget-based coverage number removed), checkpoint-based Continue scanning (session kept open until Done/Discard), lifecycle fixes (camera paused in background, no Continue after session close, recording closed on exit), review-bundle export fix, iOS finish fallback and plugin registration order (uncompiled) |
| v0.7.0 | screen stays on during a scan; self-test recursion/out-of-memory fix; PDF scan report; LAS 1.4, E57 (ASTM E2807, validated with libE57Format) and IFC 4x3 exports; `View in AR` disabled with a reason when unavailable; Outdoor capture preset (50 mm voxels, 0.5–12 m); iOS parity batch 1 written in Swift (keep-screen-on, presets, checkpoint/Continue, session statistics, planes, coverage compass, review-bundle and PDF export) — NOT compiled or device-tested; iOS frame recording/replay still missing |
| v0.8.0 | scan precision: half weight for frames without confidence data, distance-scaled edge threshold, pose/depth time gate, voxel-grid fill warning; Object preset uses every depth pixel; per-preset post-processing; viewer action 'Straighten walls' (Room, with undo); opt-in 'Flatter walls (experimental)' switch (Room, Android; VOXEL_CENTER integration); report 'Accuracy' section (wall flatness, tilt, right angles, wall-to-wall, loop check, scale status, depth usable). Reference fixtures regenerated for the edge-threshold change. Not yet device-validated |
| v0.9.0 | Vectorize Phase 1 (flag `vectorizePlanes`, default OFF): plane objects fitted to the processed mesh after a scan — ground, wall, sheet-pile candidate, unclassified plane; road is a user tag. Saved as `primitives.json` beside the scan, included in the review bundle, shown in the report, exported to DXF and IFC 4x3. 'Straighten walls' snaps to the fitted planes when objects exist. DXF export fixes (3D polylines, plane rectangles, layer table, units). Decisions and unvalidated thresholds in DECISIONS.md. Not yet device-validated |
| v0.10.0 | Vectorize Phase 2 (Android, Room scans; flag `liveVectorize`, default OFF): planes are fitted about once a second during the scan from a bounded point snapshot; the scan screen shows a verdict on whether more scanning is needed and why; the report notes when the live fit first judged the scan complete. iOS has no live point stream yet (deferred). Not yet device-validated |
| v0.11.0 | Vectorize Phase 3 (Android): provisional planes drawn as translucent shapes in the camera view; drift handling (dim and refit on tracking loss and on loop closure; correction at finish). Fixes from a full code review: recordings no longer lost at scan start, LAS point layout, damaged scans open without crashing, scan overwrite after a failed checkpoint, camera left on after Done, and others listed in 'Known issues from the code review'. Not yet device-validated |
| v0.12.0 | Corridor fixes, measured on a real 20 m corridor recording: Room confidence cutoff 64 (was 128); plane fitter searches unassigned points, merges coplanar neighbours, hides noise objects, two-voxel band; live fit works from the first second when no planes are detected; soft confidence weighting available for replay, not a default. Real corridor points added as a test fixture. Decisions in DECISIONS.md (D6-D9) |
| v0.13.0 | Scan quality batch, measured on three real recordings: recording syncs every 5 s instead of every frame; tracked feature points; ceiling class and height-band classing; merging of thick surfaces with a thickness cap; aim-to-fit preview; stabilising phase before capture; 3D view drawn on the graphics processor (full surfaces up to 400k triangles); scanned surface drawn across the camera view with a remembered switch. Not yet validated on a phone |
| v0.14.0 | iPhone: camera view in the scan screen (was a placeholder), live fitting, plane overlays, scanned-surface preview, live-fitting switch; first iOS CI build and installation instructions (section 10). Compiled, not run on an iPhone. Android unchanged |

## 6. Open work (priority order)

### State on 2026-12-18 (start here; supersedes the 2026-12-12 block below, which stays for history)
- Release: **v0.16.0** (version 0.16.0+46) on `main`. The release page of
  the tag holds the Android APK, the unsigned iOS IPA and `app.json` — the
  Android workflow creates the release when the tag is pushed, the iOS
  workflow attaches the IPA to it.
- **Nothing of this release ran on a phone**: neither the iPhone fusion and
  its version-6 recording, nor the Android sample count, nor the per-point
  class in the exports. The six pull requests (#57 #58 #60 #59 #56 #61) are
  compiled and tested by CI and on desktop machines only (section 5, first
  row; DECISIONS.md R34). The twelve acceptance rows of the two Dot3D-parity
  plans stay open.
- Local checks on the release branch, measured by the release worker at
  `9cfbef3` (the commit after it changes markdown only): analyzer 58 issues,
  0 errors; 1,114 Flutter tests passed; 318 JVM tests, 0 failures.
- What this changes below: the iPhone point cloud is no longer the last
  camera frame ("Known limitations"). The ordered list of open items is
  `ROADMAP.md`, section "Next"; the open items of this round are R34's list
  "Open after this release".

### State on 2026-12-12 (superseded by the 2026-12-18 block above; supersedes the 2026-12-11 block below, which stays for history)
- Release: **v0.15.5** (version 0.15.5+37) on `main` (release commit `0f234a6`). The
  release page holds the Android APK, `Structura-ios-unsigned.ipa` and
  `app.json`; the iPhone file's SHA-256 (`4681e1f3…a2e2`, 8,217,497 bytes) was
  checked against `app.json`, and the `altstore-source` list carries v0.15.5.
  Local checks at the release commit: analyzer 58 issues, 771 Flutter tests
  passed. The 260 JVM tests were last measured before the two Dart-only fixes
  of this release (no Kotlin changed since).
- **Confirmed by the owner's reports on an iPhone 15 Pro:** sideloading signs
  and installs; the camera prompt appears; the location prompt appears and can
  be granted; the home screen shows the app's icon; the frame recording is
  written (a 443-frame iPhone recording was read by the Android reader in
  strict mode and replayed on the desktop in 12 s); with the code of v0.15.5
  the self-test says OK and a scan saves. **v0.15.4 could not save any scan**
  (with recording on or off) because its diagnostics text was not valid JSON.
- **First iPhone data** (on the owner's computer, not in the repository):
  two review bundles "Room_1" and "Room_2" and one 443-frame recording, taken
  with live fitting on. From "Room_2" (67,884 mesh points, 33 s, no tracking
  loss), measured by worker scripts and not re-measured line by line: the
  fitter reported 15 walls, 3 ground objects and 1 ceiling, but only 7 planes
  are substantial; the ceiling rests on 162 points; three objects classed as
  floor lie at three heights about 1.5 m apart from the lowest to the
  highest; the largest wall is fitted twice; 30% of the
  points lie on no fitted plane, most of them in the upper part of the scan.
  The real room was not measured, so no accuracy against reality is known.
  A checkpoint explains why the recording (443 frames) is longer than the
  bundle's scan (318 frames): the bundle shows the scan at the checkpoint.
- **Pixel 7a:** no new scans since v0.11.0 (the owner cannot deliver them at
  present; the iPhone is the next data source). The three old recordings
  under the owner's `C:\work\structura` replay with the current engine without
  error; the plane counts obtained now differ from those written in
  `DECISIONS.md` for them, and the difference is not resolved.
- **Capabilities of sections A and B of `docs/CAPABILITIES.md`**, released
  in v0.15.6, and the new capture screen of v0.15.7 (camera image hidden by
  default, measured surface in real colour); none run on a phone: doubtful fitted planes
  are marked "doubtful" instead of being counted as plain walls, floors or
  ceilings; relative coverage bars in the capture screen's Details panel; a
  hint when no new surface has been captured for 12 s (a starting value);
  the untrained Gaussian splat seed as a labelled export; a viewer-only
  "planar completion (inferred)" overlay; removal of an unfinished recording
  when a continued session dies in the background. Owner decisions behind
  them: inferred geometry is shown in the viewer and never exported; the
  splat seed is offered in the app.
- **Loop closure and multi-session registration** stays queued (item 4
  below). Only the useful points of an external planning outline were taken
  into item 4; see `docs/POSE-DATA-INVENTORY.md` for the inventory of what
  each platform keeps and drops.

- Release: **v0.15.4** (version 0.15.4+36) on `main`, clean tree. The Android APK is on
  the release page; the unsigned iPhone file and `app.json` are attached by the
  iOS workflow. Passes locally: analyzer 58 issues, 765 Flutter tests,
  260 JVM tests.
- **First run on a phone ever:** the owner installed iPhone builds on an iPhone 15 Pro
  (sideloaded with a free Apple account). Reports from that run, all fixed in code
  and compiled on CI but NOT yet confirmed on the phone:
  - v0.15.1's iPhone file could not be signed (`CFBundleExecutable` was missing from
    Info.plist) → fixed in v0.15.2.
  - camera and location prompts were refused → v0.15.3 requests access through
    Apple's own interfaces, with clearer refusals and an "Open Settings" button.
  - iPhone icon was Flutter's default → v0.15.3 generates it from the Android artwork.
  - the fusion self-test did not exist on iPhone → v0.15.3 adds one (depth-scan
    support, a 3 s live depth session, mesh packing; no millimetre accuracy).
  - frame recording wrote nothing on iPhone → v0.15.4 writes recordings in the
    Android format at up to 10 frames/s. `test/fixtures/ios_sample.str1` was produced
    by the iPhone encoder on CI and is read by `IosRecordingInteropTest`. Since
    v0.16.0 the committed file is the encoder's version-6 recording of the CI
    harness's three synthetic frames (pull request #61) — never recorded on an
    iPhone.
  - **Reports on v0.15.4 from the owner's iPhone 15 Pro (2026-12-11):**
    - confirmed on the phone: the unsigned file is signed and installed;
      the camera prompt appears; the location prompt appears and access can
      be granted. Not reported: which icon the home screen shows.
    - **saving a scan fails** ("Scan could not be saved: Format exception:
      unexpected character"), with frame recording ON and OFF. Cause: the
      iPhone's diagnostics text closed its outer brace before the `recording`
      member (a mistake of v0.15.4), and `ScanStore.save` refused to write
      `scan.json` from unreadable diagnostics. No scan could be saved on an
      iPhone with v0.15.4. Fix: the text is built correctly again, and the store
      leaves unreadable diagnostics out of `scan.json` instead of failing the
      save (the scan itself is then saved without its diagnostics).
    - **the self-test reports "Pipeline FAILED".** A cause in the code: the
      self-test's 3 s camera session never asked for the depth map, so its
      depth count was always 0 and the depth stage could only pass through a
      mesh seen within 3 s. Fix: the session now asks for the depth map. Which
      stage was red on the phone was not reported; the stage list on the phone
      is still needed.
    - The malformed-text case is covered by a Dart test
      (`test/scan_store_test.dart`); the Swift edits have no test on Linux. The
      changed iPhone code is compiled by the iOS workflow of the pull request
      that carries it. Neither fix has run on an iPhone.
- **Distribution:** iPhone builds come from `.github/workflows/ios-build.yml`
  (runner `macos-15-intel`; the arm64 pool was repeatedly unavailable, jobs then end
  with "not acquired by Runner" and have to be re-run). The store list for
  AltStore/SideStore is the branch `altstore-source` (`apps.json`, `icon.png`); it
  must be updated by hand for every release (version, size, SHA-256 of
  `Structura-ios-unsigned.ipa`, download URL). Check whether it already lists
  v0.15.4 before adding an entry.
- **Limits to keep stating:** nothing since v0.11.0 has been run on the Pixel 7a;
  the iOS app has run only up to the point of the reports above; recordings made on
  iPhone cannot be replayed on the phone (replay exists only in the Android engine);
  the depth data of a Pixel 7a without a depth sensor is wrong on blank white
  surfaces (see the 12-05 block).
- **Suggested next steps:** (1) check the five fixes above on the iPhone 15 Pro and
  report exact messages; (2) run the Pixel 7a checks from the 12-05 block;
  (3) decide on a depth-sensor device for reliable blank-surface scans;
  (4) loop closure and multi-session registration is queued as item 4 of the
  list below and waits for (1) and (2) and for the decisions named there.
- **Frame recording after a checkpoint (found by reading the code on 2026-12-11,
  not reported from a phone; fixed in the pull request "link checkpoint scans",
  compiled and tested on the desktop, NOT run on a phone):** with "Record
  frames" on, a scan that took a checkpoint never linked its recording (a
  checkpoint result carries no recording path). Consequences were: Discard
  after a checkpoint left the recording behind as an "incomplete" entry with
  its camera frames; Done after a checkpoint left the closed recording
  unlinked, so deleting the scan did not delete it. Now the recording folder
  is removed when a checkpoint scan is discarded, and the recording is linked
  to the saved scan after Done. Still open: when the app goes to the background
  while scanning continues after a checkpoint, the unfinished recording stays
  behind. Scans without a checkpoint are unchanged.
- **Not built:** user-initiated "Check for updates" (would add network use, which
  the privacy policy excludes); columns/pipes (cylinders) and pits for either platform.

- `main` = tag `v0.15.0`; clean tree; all listed checks pass locally (58 analyzer issues,
  728 Flutter tests, 258 JVM tests). Nothing in v0.12–v0.15 has run on a phone; the
  iPhone code of v0.15.0 compiles on CI and has never run on an iPhone.
- **Nothing since v0.11.0 has been run on a phone.** v0.12–v0.14 were tuned on
  three real recordings from a Pixel 7a (corridor, room, room scanned at the
  ceiling) stored under `C:\work\structura\` on the owner's PC; slices of them
  are committed as fixtures (`test/fixtures/*.f32`).
- **Main technical finding:** the conversion of depth into points matches
  Google's raw-depth sample; the distorted rooms come from the data. On plain
  white surfaces the Pixel 7a's depth-from-motion is wrong by up to ~0.9 m with
  high confidence (ceiling height varied 0.74–1.66 m in one scan; confidence
  cutoff 200 did not help). ARCore's own plane detection was inconsistent too
  (three ceiling planes 1 m apart). Conclusion: for blank surfaces a real depth
  sensor is required. Options reviewed in the conversation: a used Galaxy
  S20+/S20 Ultra (ARCore-supported ToF, no app work), an Orbbec Gemini 335/335L
  USB depth camera (official Android SDK; needs an external-camera input in
  the app), a phone-attached LiDAR such as the Unitree L2 (needs its own
  positioning), or an iPhone Pro. None tested.
- **iPhone:** the app builds unsigned on GitHub CI and installs with a free
  Apple account (section 10) but has never been run. Open: memory grows with
  scan length; a checkpoint runs on the main thread and can freeze the screen.
- **Proposed, not built:** user-initiated "Check for updates" (Android could
  download and install a release; iPhone can only notify). It would add
  network use, which the privacy policy currently excludes.
- Known flaky test: `vectorize_phase1_test.dart` road-tag persistence test
  timed out once on a slow CI runner; its time limit was raised, unverified.

1. **Real-session R0 smoke gate (top)** — install v0.15.0 on the Pixel 7a
   and run the checklists of items 1–2: none of v0.12–v0.14 has been run on a
   phone. Corridor with recording + live fitting on, room with the ceiling,
   then send the review bundles. Recording/replay primitives are
   implemented and usable from Diagnostics (list, replay, baseline-vs-variant,
   share, delete). Record a short Pixel 7a session with confidence/YUV enabled:
   require nonzero recorded frames, zero append/close failures, empty buffer
   pool after finish/cancel, a valid recording link, strict replay success, and
   matching live/replay mesh+cloud digests through production finish. Until R0
   runs, no quality verdict exists and synthetic passes prove ideal-input
   correctness only.
2. **Capture-UX Phase 1 — shipped in v0.4.0, on-device checklist still
   open** — setup sheet from "New Scan" (`lib/ui/capture_setup_sheet.dart`
   + `lib/capture/capture_preset.dart`), explicit capture state machine with
   Pause/Resume, discard confirmation and an empty-scan guard
   (`lib/ui/capture_screen.dart`), HUD with vertex count + elapsed time and no
   coverage percentage, light theme following the system (`lib/ui/theme.dart`,
   `lib/main.dart`) with theme-derived colours on viewer/diagnostics/home/
   recordings screens, visible overflow menu on scan cards. Needs an
   on-device pass before merge:
   - Start, then Pause/Resume — geometry holds, elapsed clock freezes.
   - Closing with points captured asks for discard confirmation.
   - Finish on an empty scan is refused (keep scanning, or discard).
   - Geotagging on delays camera start until the GPS fix (max 15 s).
   - Light-mode readability: HUD sits on fixed dark scrims; check home,
     viewer and diagnostics screens too.
   - Narrow screen + large text: the setup sheet layout stays usable.
   Phase 2 shipped in v0.5.0: post-capture 3D/Report review screen, saved/
   unsaved state (Done / Scan Again / Discard), Android session statistics
   (duration, tracking time, tracking losses, depth availability), iOS status
   events (not compiled or device-tested). Phase 3 shipped in the v0.6.0
   release (not device-validated): spatial
   coverage instead of the voxel-count budget (coverage compass + gap
   direction in the camera frame), native checkpoint/resume behind
   "Continue scanning". Still open from Phase 3: expandable live preview
   (and scan annotations).
3. **Measured real-room evaluation** — implement and run the reference/metric
   collection in `docs/EVALUATION-PLAN.md`: current diagnostics report counts,
   timings and digests, not wall RMS/p95/thickness, known-span error, right
   angles or region completeness. `ReplayOverrides` expose integration/filter/
   range/voxel choices; defaults change only from real measured results.
   Partial-recording salvage remains explicitly disabled until a labelled
   `RECOVER_INCOMPLETE` channel action exists.
4. **Loop closure and multi-session registration (both platforms)** — QUEUED
   on 2026-12-11, not started. For today: `DeDrift.merge` stays OFF by default
   (analysis always reported, viewer banner is the explicit path).
   Before any code is written:
   - (a) phone checks on both devices (Pixel 7a since v0.11.0; iPhone 15 Pro),
     so there is a baseline to prove the uncorrected path is unchanged;
   - (b) a measured drift metric on real scans, because automatic merging is
     re-enabled only when a measured registration improvement is shown;
   - (c) decisions recorded in `DECISIONS.md` on three points:
     1. Fusion core: the Android fusion is Kotlin (`ScanFusion.kt`,
        `FusionCore.kt`); the repository has no C++ of its own. Re-fusing a
        recording under corrected poses needs either a Kotlin pose-table
        input or a new native core on each platform.
     2. iPhone: ARKit does its own relocalisation and offers a saved world
        map, which the app does not use yet. Decide between that and a
        pose-graph layer before building one.
     3. Vendoring GTSAM, small_gicp and the AprilTag library into both builds
        (build time, app size, paid Mac minutes).
   Order of work once these are settled: inventory of poses, depth and
   feature points per platform (read-only, may start at any time) →
   pose capture and keyframes → re-fusion from a pose table (a recording
   plus the same poses must give a bit-identical mesh) → pose graph with
   loop verification → AprilTag across sessions (one item with 5 below) →
   report of what was corrected and what remains estimated.
   The correction stays behind a switch that is OFF on each platform, and
   each phase must state what was and was not validated on a device.
   It does not fix distorted rooms caused by wrong depth on blank surfaces
   (see the main technical finding above): that needs a depth sensor.
   Kept from an external planning outline (2026-12-12), without its wrong
   premises (there is no existing C++ core; the iPhone has written poses,
   depth and camera images into recordings since v0.15.4; on the iPhone the
   mesh comes from ARKit, so re-fusing under corrected poses is a second
   mesh pipeline there, to be decided against ARKit's saved world map):
   - Order of work: inventory (`docs/POSE-DATA-INVENTORY.md`, done) → pose
     capture and keyframes → re-fusion from a pose table → pose graph with
     verified loops → tags shared across sessions → honest reporting.
   - Acceptance test for re-fusion: the same recording and the same poses
     must give a bit-identical mesh (the replay fixture digests already work
     this way).
   - A loop candidate is verified against the point clouds before it is
     accepted, with a residual limit.
   - The correction is switched off per platform until a measured
     improvement exists; the report labels what was corrected and estimates
     no accuracy that was not measured.
   - Library leads to study: GTSAM (BSD licence), small_gicp, the AprilTag
     library and a detector with pose covariances, and the open-source
     reference projects named in the outline for each platform.
   Anchor re-localization + `dedrift.dart` remains the real fix.
5. **Marker/reference calibration** — image-tracked targets or known
   distances → provable scale (done as manual §6.3 flow; automation next).
6. **Plane geometry CAD export** — shipped as real DXF polylines (§6.4).
7. **On-device element recognition** — MediaPipe/TFLite detector
   (pipes/beams/columns) anchored to planes. Note: ARCore Scene Semantics is
   **outdoor-only** — indoor recognition needs the detector.
8. **Geospatial/VPS outdoor module** — Streetscape building meshes + terrain
   (LOD1/LOD2), opt-in network. Design settled, not started.
9. **Minors** — viewer/home `TextEditingController` disposal; temp export
   filename collisions; ARCore `required` meta-data vs
   "simulated scan everywhere" story.

### Known issues from the code review

- **Large scans can run out of memory during meshing.** At the voxel cap
  (1.5 million entries, `hardVoxelCap`) the fusion grid alone holds about
  148 MB of heap, measured with a probe on a desktop JVM; the mesh extraction
  that follows needs memory on top of that. Low-RAM phones may not survive
  the peak. (An earlier figure of about 96 MB for grid + extraction was too
  low.)
- **Older frame recordings do not contain every fusion setting.** Recordings
  made before this branch do not store seven fusion settings:
  `edgeThresholdRelative`, `edgeThresholdMinMeters`,
  `missingConfidenceWeight`, `rejectStalePoseDepthPairs`, `confidenceMode`,
  `confidenceSoftExponent` and `confidenceSoftFloor`. Recordings written by
  this branch store all of them (new settings-block version). Old recordings
  still open, but a replay of one of those sessions runs the seven settings
  with the defaults, not the values the live capture used.

### Known limitations

- **iPhone — point cloud (changed in v0.16.0; not run on a phone).** Up to
  v0.15.13 the point cloud of a finished scan came from the last camera
  frame only — on Android it comes from the whole fused scan — so an iPhone
  point cloud covered only what the camera saw at the end. Since v0.16.0 iOS
  fuses every valid depth sample of every frame into one cloud on the phone
  (voxel-mean with sample count, mean confidence, mean colour and a class
  per point) and saves that cloud with the scan. That is compiled and
  tested by CI only; no phone has shown it (DECISIONS.md R34).
- **iPhone — no loop-closure measurement.** The seam offset between the two
  ends of a 360° scan is measured on Android only; an iPhone scan carries no
  loop measurement.
- **iPhone — keyframes.** The camera images used for vertex colour are kept
  within a memory budget (at most 144 keyframes since v0.15.13, each a 640-wide
  colour grid plus its depth map; v0.15.12 kept 24 full-resolution copies). Over
  the cap the view with the closest neighbour is dropped, not the oldest. The
  live preview consults the newest 48; the export reads all.
- **iPhone — mesh encoding.** The mesh is encoded off the main thread, and
  the width of its triangle index follows the index width ARKit reports
  (`bytesPerIndex`).
- **iPhone — photo library.** `NSPhotoLibraryUsageDescription` is declared
  because "Save to Photos" writes into a named album ("Structura"), which
  iOS treats as access to the photo library, not as add-only.
- **Plane fitter — outlines.** An object's outline is its convex hull. An
  L-shaped wall is therefore exported with its inner corner cut off.
- **Plane fitter — "extent captured".** The live verdict's "extent captured"
  is relative: each plane's point density is compared with the densest plane
  of the same fitting pass. Early in a scan, when the first small patch of a
  wall is the densest surface there is, it counts as fully captured, so the
  verdict can say "enough" too early. Keep scanning and check the result
  after the scan.
- **USDZ export and "View in AR"** are not available on either platform: the
  native `structura/export` channel has no handler on Android or iOS, and the
  Dart side reports a typed `ExportException`.
- **iPhone app status.** The iOS code is compiled by `.github/workflows/
  ios-build.yml` (deployment target iOS 14.0) and installs, but it has never
  been run on an iPhone. Everything in it is "compiled, not device-tested".
- **Android — hiding points behind nearer objects.** A switch in the capture
  screen's Details panel ("Hide points behind nearer objects", off by
  default) fades scanned points where the phone's live depth shows a nearer
  surface. It has never run on a phone: its tolerances are starting values
  and it may hide or show points wrongly.

## 7. Honest limits (do not regress these expectations)

- Pixel 7a depth = **depth-from-motion**: needs 0.5–5 m, texture, and device
  motion. Smooth/featureless objects (pumpkins) and 360° orbits drift and
  drop confidence — external studies show meter-level anchor errors.
- Realistic accuracy: **~voxel-size (5 mm–3 cm)** with good technique;
  millimeter precision requires LiDAR/external depth hardware.
- The recognition/registration path is where civil-engineering value scales.

## 8. Operational notes

- **In-place updates**: CI artifacts share one signing key (see §3) — install
  over the previous build directly. Local builds are debug-signed — don't mix.
- **CI flake**: AGP NDK auto-install can download corrupt zips; the workflow
  preinstalls NDK with retries (keep the version in sync with
  `app/build.gradle`'s `ndkVersion`). The iPhone workflow retries
  `flutter pub get` and `pod install --repo-update` the same way, because
  Mac minutes are paid.
- **GeoJSON sidecar** (`scan.geojson`) travels with geotagged scans; DXF and
  geometry exports are per-scan via the share sheet.

## 9. Review bundles (capture-UX Phase 2)

A review bundle (`lib/review/review_bundle.dart`) packs ONE scan into a
self-describing zip the user hands to an engineer or an AI agent to review
and improve the scanning algorithms: `README.txt` (purpose, privacy, agent
instructions), `manifest.json` (formatVersion 1, creation time, app info,
per-file byte counts + SHA-256 digests, and an explicit `omitted` list),
`scan.json` (store-shape metadata, minus the STR1 pointer and geo unless
opted in), `report.json`, `diagnostics.json`, `mesh.ply` (binary PLY,
metres), `measurements.json` (scale calibrations), plus `notes.txt` and
`location.json` when applicable. Privacy rules are fixed: STR1 frame
recordings are never read or included; GPS coordinates are included only
when the user ticks "include location" for that export (default off);
everything else is in. Building the zip is pure Dart (no file I/O, never
throws for missing data); export is user-initiated and purely local — a
native folder picker writes the bytes (`structura/review_bundle` channel;
platforms without an implementation throw `UnsupportedError`). SHA-256 is a
small pure implementation (`reviewBundleSha256Hex`); `package:crypto` is
dev-only and cross-checks it in `test/review_bundle_test.dart`.

## 10. iPhone build and installation (unsigned)

### Building
The iPhone app is built on a GitHub-hosted Mac by `.github/workflows/ios-build.yml`
(on pushes to `main`, `feat/ios-ci` and `feat/ios-live`, on every `v*` tag, on
pull requests that touch the iOS or Dart code, and by hand). The result is the
**unsigned** file `Structura-ios-unsigned.ipa`, offered as a workflow artifact
for 14 days. **From the first tag built with the workflow of 2026-12-11 onwards,
the build also attaches `Structura-ios-unsigned.ipa` and `app.json` to the
GitHub release of that tag**, beside the Android APK. `app.json` describes the
release in machine-readable form: version, build number, commit, tag, the file
names, and the SHA-256 of the iPhone file. It lists the Android file by name
only; its checksum is not included. Releases up to and including v0.15.0 have
no `.ipa` on their release page; take it from the workflow run for the tag.

GitHub sometimes has no free Mac available; such a run ends with "The job was
not acquired by Runner" without building. Start it again with "Re-run jobs".

### Installing on the iPhone (no paid developer account)
The iPhone only runs apps signed with an Apple account. The free Apple ID is
enough; the signature then lasts 7 days and is renewed the same way.

With Sideloadly (Windows or macOS):
1. Install Sideloadly from https://sideloadly.io and start it.
2. Connect the iPhone by USB cable and trust the computer on the phone.
3. Drag `Structura-ios-unsigned.ipa` (downloaded from the release or a workflow run) into Sideloadly.
4. Enter an Apple ID and its password (an app-specific password is needed when
   two-factor authentication is on).
5. Click Start. Sideloadly signs the app with the account and installs it.
6. On the iPhone open Settings → General → VPN & Device Management and trust
   the developer entry for the Apple ID. Then start Structura.

With AltStore: install AltServer on the computer, install AltStore on the
phone, then open the `.ipa` with AltStore. AltStore renews the signature in the
background while the phone is on the same Wi-Fi as the computer.

Limits of the free account: up to three apps signed at once, and a weekly limit
on new signatures. After 7 days the app stops starting until it is signed again.
A jailbreak is not needed.

### Status of the iPhone app
The iOS code compiled for the first time on 2026-12-04. It has **not been run on
an iPhone**. Version 0.14.0 adds the camera view in the scan screen, live
fitting, the plane overlays and the scanned-surface preview for the iPhone.
Still open: memory grows with the length of a scan, and a checkpoint processes
the whole scan on the main thread.
