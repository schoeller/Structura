# Structura — Engineering Handover

Date: 2026-12-01 · Main: `64efcd7` · Latest release: **v0.2.2**
Test device: Pixel 7a, Android 17 (ARCore depth-from-motion; no ToF/LiDAR)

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
                                 dedrift (not yet wired), splat/coverage/summary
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
flutter analyze   # 0 errors; issue count at baseline parity (127)
flutter test      # 99 passing (invariants, store, native→Dart fixture contract, dedrift opt-in)
cd android && ./gradlew :app:testDebugUnitTest   # 40 passing: back-projection (5 mm +
#   30 mm-class scenes), projective integration, TSDF convergence, Surface-Nets
#   topology, packet ownership, recording health, replay determinism
flutter build apk --release
dart run tool/calibration/main.dart --selftest   # harness maths check
# Regenerate the native→Dart test fixtures after engine changes (scene.json
# carries the SHA-256 digests the Dart contract test verifies):
STRUCTURA_FIXTURES_DIR=$PWD/test/fixtures \
  ./gradlew :app:testDebugUnitTest --tests '*ReplayDeterminismTest*'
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

## 6. Open work (priority order)

1. **Real-session evaluation (top)** — the recording/replay tooling is
   complete and usable from Diagnostics (list, replay, baseline-vs-variant,
   share, delete). What remains: record the real capture sessions listed in
   `docs/EVALUATION-PLAN.md` on a Pixel 7a, replay them, and report the
   measured metrics. **Recordings are explicitly requested — no quality
   verdict (good or bad) exists until they run**, and synthetic passes prove
   only ideal-input correctness.
2. **Measured ablations on real recordings** — Diagnostics supports baseline
   vs one changed setting; `CaptureSettings`/`ReplayOverrides` expose
   `integrationMode` (ray-band vs projective voxel-center),
   `minConfidence`, `minIncidenceCos`, `edgePolicy`/`edgeWeight`, depth range
   and voxel size. Defaults change only from the numbers
   (`docs/EVALUATION-PLAN.md` §4 decision record).
3. **Loop closure** — 360° scans drift; `DeDrift.merge` is now OFF by default
   (analysis always reported, viewer banner is the explicit path); re-enable
   automatically only when a measured registration improvement is shown.
   Anchor re-localization + `dedrift.dart` remains the real fix.
4. **Marker/reference calibration** — image-tracked targets or known
   distances → provable scale (done as manual §6.3 flow; automation next).
5. **Plane geometry CAD export** — shipped as real DXF polylines (§6.4).
6. **On-device element recognition** — MediaPipe/TFLite detector
   (pipes/beams/columns) anchored to planes. Note: ARCore Scene Semantics is
   **outdoor-only** — indoor recognition needs the detector.
7. **Geospatial/VPS outdoor module** — Streetscape building meshes + terrain
   (LOD1/LOD2), opt-in network. Design settled, not started.
8. **Minors** — viewer/home `TextEditingController` disposal; temp export
   filename collisions; `provider` dep unused; ARCore `required` meta-data vs
   "simulated scan everywhere" story.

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
