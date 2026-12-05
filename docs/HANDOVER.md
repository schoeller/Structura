# Structura — Engineering Handover

Date: 2026-12-05 · Release: **v0.14.0** (iPhone camera view, live fitting and overlays; not run on an iPhone).
Development happens on feature branches; releases are tagged (`v*`).
Test device: Pixel 7a (ARCore depth-from-motion; no ToF/LiDAR)

---

## 1. What Structura is

A Flutter + ARCore 3D-scanning app for civil-engineering use: indoor
structural-plane recognition with metric dimensions, outdoor georeferenced
site context (opt-in VPS), measurement, DXF/PLY/OBJ/STL/GLB export. A
depth-fusion "approximate mesh" mode is retained but explicitly labeled —
it is **not** metrology (see §7).

**Two quality paths by design** (decision log in `docs/QUALITY-REVIEW.md`):
1. **Recognition/registration path** (precision) — ARCore planes, markers,
   semantics (outdoor), VPS (opt-in). This is the product direction.
2. **Depth-fusion path** (approximate) — TSDF + Surface-Nets meshing of
   ARCore raw depth. Validated to ~voxel-size accuracy by the calibration
   harness; limited by depth-from-motion physics on this hardware.

## 2. Repository map

```
lib/
  capture/capture_channel.dart   MethodChannel contract (start/pause/finish,
                                 planes, presets) + MeshCodec (STM1/STC1)
  model/scan.dart                Scan, MeshData, PointCloud, ScanGeo, ScanPlaneInfo
  storage/scan_store.dart        persistence (scan.json + stm1/stc1 + thumb + geojson),
                                 geotag settings, root injectable for tests
  mesh/                          ScanProcessor (cleanup pipeline), MeshOptimizer,
                                 dedrift (wired into ScanProcessor; auto-merge
                                 OFF by default, analysis always reported),
                                 splat/coverage/summary
  ui/                            home (scan grid, geotag toggle), capture
                                 (presets, HUD, status line), viewer (shade modes,
                                 measure tool, planes list, export sheet)
  export/                        OBJ/PLY/STL/GLB/DXF encoders + share sheet
  ar/ar_service.dart             AR Quick Look / Scene Viewer launch
android/.../structura/
  ScanFusion.kt                  TSDF voxel fusion + Surface-Nets extraction
                                 (worker thread; grid + codec state)
  ArDepthRenderer.kt             GL loop: camera bg, raw-depth/confidence/camera-
                                 image copies, fusion feed, plane collection at
                                 finish, lifecycle state machine (GL-thread-only
                                 ARCore calls)
  ArDepthView.kt                 platform view (RGBA8+depth16 EGL, hybrid comp)
  StructuraCapturePlugin.kt      channel methods, async finish handshake,
                                 STM1/STC1 encoders (companion), geotag plane JSON
  ScanFusionSelfTest.kt          staged synthetic roundtrip self-test (engine —
                                 see §6: UI wiring is open)
tool/calibration/                Dart calibration harness (TUM/ETH3D PNG16 +
                                 PLY-GT loaders, fusion replica, NN metrics,
                                 --selftest)
.github/workflows/android-apk.yml  CI: analyze/test/build/sign/release on tags
.github/workflows/ios-build.yml    CI: unsigned iPhone .ipa on main, feature branches and tags
DECISIONS.md                      every decision and threshold with the evidence behind it
docs/                            ARCHITECTURE, QUALITY-REVIEW, ROADMAP, PRIVACY
```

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
  artifact; `v*` tags additionally publish a GitHub Release.
  Release: bump `pubspec.yaml` version → push tag `vX.Y.Z`.

## 4. Verification commands

```bash
flutter analyze   # 0 errors; issue count at baseline parity (58)
flutter test --concurrency=2   # 671 test cases (invariants, store, capture UX, vectorize, native→Dart fixtures, recordings); lower concurrency avoids memory kills
# Gradle needs the toolchain env vars from §3:
export JAVA_HOME=$PWD/.toolchains/jdk17 ANDROID_HOME=$PWD/.toolchains/android-sdk
(cd android && ./gradlew :app:testDebugUnitTest)  # 224 tests: geometry/DDA/projective,
#   convergence, Surface-Nets/compaction, packet ownership, recording/replay/finish
flutter build apk --release
dart run tool/calibration/main.dart --selftest   # harness maths check
# Regenerate native→Dart fixtures after engine changes (run from repository root;
# scene.json carries SHA-256 digests checked by the Dart contract tests):
(cd android && STRUCTURA_FIXTURES_DIR="$PWD/../test/fixtures" \
  ./gradlew :app:testDebugUnitTest --tests '*ReplayDeterminismTest*')
```

Both suites are HARD GATES in `.github/workflows/android-apk.yml` (Dart tests
and the JVM suite run before the APK build on every push/PR/tag).

## 5. Release history

| Tag | Content |
|-----|---------|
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

### State on 2026-12-05 (start here)
- `main` = tag `v0.14.0`; clean tree; all listed checks pass (58 analyzer issues,
  671 Flutter tests, 224 JVM tests, both CI builds green for the tag).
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

1. **Real-session R0 smoke gate (top)** — install v0.14.0 on the Pixel 7a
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
4. **Loop closure** — 360° scans drift; `DeDrift.merge` is now OFF by default
   (analysis always reported, viewer banner is the explicit path); re-enable
   automatically only when a measured registration improvement is shown.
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

- **Large scans can run out of memory during meshing.** At the voxel cap the
  fusion grid + extraction transiently allocate about 96 MB; low-RAM devices
  may not survive the peak.
- **The four newest scan settings are not stored in recordings**
  (`edgeThresholdRelative`, `edgeThresholdMinMeters`,
  `missingConfidenceWeight`, `rejectStalePoseDepthPairs` — absent from the
  STR1 settings block in `Recording.kt`), so replays of such sessions run
  with the defaults, not the values the live capture used.
- **iOS cannot be built from this repository** — there is no
  `ios/Runner.xcodeproj` / `project.pbxproj`, so all Swift code is
  uncompiled until an Xcode project is restored or regenerated.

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
  `app/build.gradle`'s `ndkVersion`).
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
(on pushes to `main`, on every `v*` tag, and by hand). The result is the
**unsigned** file `Structura-ios-unsigned.ipa`, offered as a workflow artifact
for 14 days. It is not attached to the GitHub release page: download it from the
"iOS unsigned app" workflow run for the tag.

GitHub sometimes has no free Mac available; such a run ends with "The job was
not acquired by Runner" without building. Start it again with "Re-run jobs".

### Installing on the iPhone (no paid developer account)
The iPhone only runs apps signed with an Apple account. The free Apple ID is
enough; the signature then lasts 7 days and is renewed the same way.

With Sideloadly (Windows or macOS):
1. Install Sideloadly from https://sideloadly.io and start it.
2. Connect the iPhone by USB cable and trust the computer on the phone.
3. Drag `Structura-ios-unsigned.ipa` into Sideloadly.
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
