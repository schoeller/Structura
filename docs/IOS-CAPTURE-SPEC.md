# Structura — iOS capture spec (using the platform's best)

> Goal: not just replicate Polycam, but build on the **best of what iOS uniquely
> offers**. This is the blueprint for the native capture project — deliberately
> detailed, because ARKit LiDAR capture is the deep, high-value part of Structura.
>
> Contract it must satisfy: emit `STM1` mesh / `STC1` cloud blobs (see
> `lib/capture/capture_channel.dart`) over the method channel to the Dart core,
> which already does optimize + export + view. On-device, private, offline.

## 1. The iOS capabilities worth building on (ranked)

| Apple tech | What it gives Structura | Use it for |
|---|---|---|
| **ARKit `sceneReconstruction` + `ARMeshAnchor`** | Live, fused LiDAR mesh with per-face **classification** (wall/floor/ceiling/table/window/door/seat) | The core room/space scan — geometry **already semantically labelled** |
| **`ARFrame.sceneDepth` (+ `smoothedSceneDepth`)** | Per-pixel LiDAR depth + **confidence** map | Point-cloud fusion, confidence-weighted cleaning |
| **`ARFrame.capturedImage`** (YCbCr) + camera intrinsics/transform | The RGB the sensor saw, posed | **Vertex colouring** (feeds `VertexColorizer`) — the fix for grey scans |
| **RealityKit `PhotogrammetrySession`** (Object Capture) | Photo → high-detail **textured USDZ** on-device | A second "Object / detail" mode: small objects at far higher fidelity than LiDAR |
| **TrueDepth (front camera)** | Structured-light depth, ~25–50 cm | A **face / bust** scan mode (rear LiDAR can't do close faces well) |
| **Model I/O (`MDLAsset`)** | Native **USDZ** read/write, AR Quick Look | USDZ export + "view in your room" via Quick Look |
| **Vision (`VNClassify`, `VNRecognizeText`)** | On-device object + text labels from the RGB frames | Room/object labelling, capture a sign/label into scan metadata |
| **Metal** | GPU point-cloud + mesh preview, TSDF | Fast live capture preview, heavy fusion off the CPU |
| **Foundation Models (on-device LLM, iOS 18+)** | Tiny on-device language model | See §4 — naming/describing only, never the geometry |

**The standout advantage over Polycam:** ARKit's `ARMeshAnchor` returns **face
classification for free** — every triangle already tagged wall/floor/window/door/
seat/table. That's the "well-defined, labelled" scan the raw export lacked, and
it's a platform gift we should surface, not throw away.

## 2. Capture modes (what the user picks)

1. **Room / Space** — `sceneReconstruction: .meshWithClassification`, rear LiDAR.
   Live coverage feedback; fuse `ARMeshAnchor`s; colour verts from `capturedImage`;
   carry the per-face class through to export as vertex groups / named submeshes.
2. **Object** — RealityKit `PhotogrammetrySession`: capture a ring of stills →
   on-device photogrammetry → textured USDZ. Far more detail than LiDAR for a
   sculpture, a machine part, a product.
3. **Face / Bust** — front **TrueDepth**; short range; for a head/face capture.

All three emit the same `STM1`/`STC1` contract, so the Dart side is mode-agnostic.

## 3. The capture flow (Room mode, the primary)

```
ARSession (worldTracking + .sceneDepth + .meshWithClassification)
  every frame:
    - accumulate ARMeshAnchors  → geometry + per-face classification
    - keep a sparse ring of posed keyframes (capturedImage + intrinsics + transform)
      throttled (e.g. 1 / 0.5 m of travel) so colouring has views without bloat
  live UI:
    - Metal preview of the growing mesh, coverage heat (confidence)
  on finish():
    - consolidate anchors → one MeshData (positions, normals, indices)
    - project keyframes → COLOR_0 (native, or hand geometry-only to VertexColorizer)
    - pack STM1 (+ STC1 cloud) → method channel → Dart
```

`StructuraCapturePlugin.swift` (now a real ARKit implementation, compiled by
CI, not run on a device) holds: the AR views, `ARSessionDelegate`
accumulation, the keyframe ring, the STM1/STC1 encoders (symmetric with
`MeshCodec`), and `finish()`.

## 4. tinyLLM — optional, phrasing only (Ankur's rule)

The deterministic core does all the real work (geometry, classification, measures).
An **on-device tiny LLM** (Apple Foundation Models on iOS 18+, else skip) is
**opt-in and only phrases**:
- **Name a scan** — "Sunlit corner studio, 5.9 × 8.4 m" from the real dims + the
  dominant `ARMeshAnchor` classes (never invents rooms it can't see).
- **Describe / label** — turn the *measured* class histogram ("62% wall, a window,
  a table, two seats") into a sentence for the scan card.
- **Q&A over a scan** — "how big is the kitchen area?" answered from real measured
  numbers the core computes; the LLM only words the answer.
Fed data at runtime, not trained. No LLM → the app is fully functional (templated
strings). Same doctrine as the rest of Ankur's stack: **model-free by default,
LLM = a nicety on top.**

## 5. Honesty + privacy (non-negotiable)
- Label the capture quality truthfully (`CaptureQuality.lidar` vs `depthFromMotion`)
  — never present depth-from-motion as LiDAR-clean.
- A vertex/region no sensor saw is left honest (grey / unlabelled), never invented.
- Everything on-device; nothing uploaded; `PRIVACY.md` already states this.

## 6. Build order (native)
1. ARSession + Metal live preview (see the mesh grow).
2. `ARMeshAnchor` consolidation → STM1 → Dart (real scan end-to-end).
3. Keyframe ring → vertex colour (kills the grey-scan problem).
4. Carry face classification → named submeshes on export.
5. USDZ via Model I/O + AR Quick Look ("view in your room").
6. Object mode (`PhotogrammetrySession`) and Face mode (TrueDepth).
7. Optional tinyLLM naming/description (Foundation Models), opt-in.

## 7. Feature parity status (iOS capture plugin vs Android)

Status on 2026-12-05 (branch `review-fixes-2026-12`). **Honesty rule: every
iOS cell below says "compiled, not run on a device".** The Xcode project is
tracked (`ios/Runner.xcodeproj`, iOS deployment target 14.0) and
`.github/workflows/ios-build.yml` compiles the app on a GitHub-hosted Mac, so
the Swift code has been through a compiler since v0.14.0. It has never been
run on an iPhone. Each row still needs device validation before it can be
called done; only the Android column is device-validated.

| Feature | Android | iOS | Needs Xcode/device validation |
|---|---|---|---|
| Keep screen on during capture | Activity `FLAG_KEEP_SCREEN_ON` | `UIApplication.shared.isIdleTimerDisabled = true` at start; restored in `tearDownSession` (finish + cancel); stays on through checkpoint | Compiled, not run on a device — verify timer restores on every exit path |
| Start presets (mode/voxel/depth) | `CaptureSettings.forMode` (room/object/outdoor → voxel + depth window) | `start(arguments:)`: mode → applied depth window (object 0.15–2.5 m, room 0.2–8 m, outdoor 0.5–8 m) + keyframe cadence; voxel size echoed but NOT applied (ARKit scene-reconstruction resolution is OS-fixed; `voxelApplied:false` in diagnostics) | Compiled, not run on a device — verify depth window on device |
| `startInfo`/`appliedConfig` HUD event | Yes (actually-applied values) | Yes (actually-applied values, honest "not applied" notes) | Compiled, not run on a device |
| Checkpoint (result without teardown) | Yes — grid/session/recording stay alive | Yes — `buildResult()` reused, session + mesh/plane anchors + keyframes kept; idle timer stays on | Compiled, not run on a device — verify continuation accumulates into the same scan |
| `resume()` gate ("Continue scanning") | `CheckpointLiveness` + GL acks: true only for a live, running checkpoint session | `checkpointLive && sessionRunning && !lifecyclePaused && session != nil`; the ARSession is re-run only when the call carries `unpause: true` (the explicit Resume button) — a probe never restarts a session the user paused | Compiled, not run on a device — verify after background/interrupt |
| Finish/cancel typed failures | `no-frames`, `finish-in-progress`, … | `no-frames` FlutterError when no session (build is synchronous on the platform thread, so single-flight is inherent); `cancel` closes without a result | Compiled, not run on a device |
| Session stats in diagnostics | `sessionStats {durationMs, trackingMs, trackingLostTransitions, depthMs, freshDepthFrames}` (FusionCore `SessionStats`) | `SessionStats.swift` — same keys/order; depthMs arms after first LiDAR depth frame; freshDepthFrames = tracked frames with LiDAR depth | Compiled, not run on a device — verify values are sane on device |
| Finish `diagnostics` JSON | settings/counters/depthStats/voxels/… + sessionStats | JSON string with `settings` (mode, voxelMeters requested+`voxelApplied:false`, min/maxDepthMeters, depthSource), `counters` {acquired, integrated} (only counters iOS actually measures — no fabricated Android counters), `sessionStats` | Compiled, not run on a device |
| `planes` JSON | ARCore planes (type/centre/normal/extent/polygon) | ARPlaneAnchors → same key shape (`type` from alignment+normal sign, centre, normal from the anchor's +Y axis — ARKit orients plane anchors with local +Y as the plane normal, like ARCore, `planeExtent` → extentX/extentZ, boundary polygon in world coords); omitted when no planes tracked | Compiled, not run on a device — verify ARKit plane-anchor Y-axis-is-normal assumption on device |
| Live spatial coverage event keys | `sectorCoverage` (8), `floorCoverage`, `ceilingCoverage`, `cameraYawDeg` every progress event (SpatialCoverageMath over voxel band, every 36th integrated frame) | Ported maths (`SpatialCoverage.swift`: bearing `atan2(dx,−dz)`, median-origin, median-relative sector scores, ±30° floor/ceiling bands, 0.2 m dead zone) over ≤20 000 accumulated mesh-vertex samples, every 36th frame; yaw from camera −Z each throttled event | Compiled, not run on a device — verify performance + bearings on device |
| Legacy `coverage` key | Fusion coverage value | Unchanged budget-style value (anchor-count/40), Dart still reads it | Compiled, not run on a device |
| Review bundle `appInfo` | appName/appVersion/appBuild/manufacturer/model/androidRelease/androidSdk/arcoreVersion/supportedDepthApi | appName/appVersion/appBuild/deviceManufacturer="Apple"/deviceModel (uname machine)/`androidRelease`="iOS <ver>" (so the manifest never shows an empty row)/osVersion/iosVersion/arcoreVersion="ARKit <ver>"/supportedDepthApi ("lidar" via `supportsSceneReconstruction(.mesh)`, else "unknown") | Compiled, not run on a device |
| Review bundle `exportReviewBundle` | SAF folder pick → write zip → {folderName, fileName} / null / `exportFailed` | Temp-stage zip under suggestedName → `UIDocumentPickerViewController(forExporting:asCopy:)` (iOS 14+) → delegate resolves {folderName, fileName} / nil on cancel / `exportFailed` | Compiled, not run on a device — verify picker UX + security-scoped URL naming on device |
| Frame recording (STR1) + replay | Yes | Frame recording since v0.15.4 (`FrameRecorder.swift`, a byte-exact mirror of the Android writer): `record` is honoured when the recording opens, and a finish that closes a healthy recording sends `recordingPath`. Version 6 — header JSON, light, second depth, pose correction — from v0.16.0 on. No replay on the phone | The version-6 writer never ran on an iPhone: the committed sample is the CI harness's synthetic recording (section 8) |
| Live fitting (`live*` event keys) | Decimated voxel snapshot + ARCore planes every N integrated frames | Tracked feature points (`rawFeaturePoints`) + ARKit plane anchors, sent only while tracking is normal; same Dart fitter and verdict | Compiled, not run on a device — verify point density is enough for the fitter |
| Live overlays + scanned-surface preview | GL renderer draws `setLiveOverlay` payloads; surface drawn across the camera view | AR views draw the same payloads; feature points drawn across the camera view | Compiled, not run on a device |
| Loop-closure measurement | `LoopClosureTracker`: walked path + seam offset, sent with the scan | Not sent on iPhone | Not built |
| Point cloud at finish | Vertex set of the whole fused scan; STC1 flags `0x1 \| 0x4` — after the colours one little-endian `u32` per point, the sample count: the rounded mean of that vertex's Surface Nets cell's eight corner voxels' observation counts (one observation = one update of one voxel in the truncation band, by whichever depth sample), at least 1 — a count of OBSERVATIONS, not of distinct depth samples: in the default `RAY_BAND` mode one depth sample can update the same voxel more than once (its ray marches in steps of half a voxel and integrates at every step); only `VOXEL_CENTER` counts one per voxel, pixel and frame. No factor between the two counts is stated: none is measured; the result map carries `pointCloudOrigin: 'fused-voxels'` (only for a non-empty cloud) and the finish diagnostics prepend `cloudPoints` | Last camera frame only (`sceneDepth` of `lastFrame`) | Known limitation, not a bug to fix by device testing; the Android sample count is compiled + JVM-tested only — never produced by a phone |
| `structura/export` USDZ channel | NOT implemented (no native handler on either platform — grep-verified) | NOT implemented | Report only: Dart `ExportService` degrades to a typed `ExportException` on `MissingPluginException`; Model I/O port is future work |

Validation checklist for the first session on a LiDAR iPhone: checkpoint →
continue → finish round-trip, resume-gate truth after pause/background,
planes/polygon output, coverage keys in the event stream, a review-bundle
export through the Files picker, live fitting and overlays during a scan,
and memory use over a long scan.

## 8. Recording format (STR1) — version 6

Status 2026-12-17: the version 6 layout below is implemented and covered by
JVM unit tests (`RecordingV6Test`, `ReplayOverridesV6Test`, the fixture
suite). **Nothing ran on a phone**. The light and second-depth sections are
written with section data by the JVM tests and by the committed iOS sample:
the sample is the version-6 recording the iOS pipeline of `main` writes
(pull request #56, head `c370076`) — three synthetic frames, 96,489 bytes,
sha256 `3ca0d328…4f1b0` — written by the frame recorder harness's own two
lines (the iOS workflow's harness step): first on Linux (Ubuntu 24.04,
Swift 6.4.4), then byte for byte the same on GitHub's macOS runner (the
workflow's runs 50233578941 and 50235159091 upload it as
`ios-recording-sample`); never on an iPhone. The fixture exporter
still writes the three flag bytes as 0 (sections absent; the exported
fixture's +640 bytes over v5 are exactly the 4-byte JSON length + 615 bytes
of header JSON + 7 × 3 flag bytes).

A recording is: `i32` magic `STR1` (0x53545231), `i32` version, then a
length-prefixed binary settings block (version 5 appended the four
distance-weight fields, +13 bytes; a distance weight that is OFF may carry
any band, and Android's reader uses today's defaults when that band is not
valid), then — **version 6 only** — an `i32`
byte length and that many bytes of UTF-8 **header JSON**, then frame blocks
(`i32` block length, `i32` reserved 0, block bytes, 8-byte CRC64), then the
`i32` footer magic. The reader accepts versions 1–6; older files read
exactly as before. Android writes version 6 from this branch on; the iPhone
writer writes version 6 from v0.16.0 on (version 4 before).

The header JSON is the capture's effective settings (the same keys as the
diagnostics `settings` object). A replay reads `voxelCap` (int),
`confidenceMode` (`"HARD"`/`"SOFT"`) and `poseCorrection` (bool) back out of
it as the DEFAULTS; an explicit replay argument wins; unknown keys and
unparsable values are ignored.

Each frame block ends, after the depth-to-camera uv table, with three
optional sections — version 6 only, each behind its own one-byte presence
flag (`hasLight`, `hasPoseFix`, `hasDepth2`, in that order):

- **Light**, 52 bytes: `lightMode` i32 (1 iOS ambient intensity +
  colour temperature, 2 ARCore `AMBIENT_INTENSITY` pixel intensity + RGB
  correction, 3 environmental HDR), `ambientIntensity` f32,
  `colorTemperature` f32 (0 when the platform has none), `rgbCorrection`
  3×f32 (linear RGB), `exposureNanos` i64, `exposureOffset` f32 (iOS-only;
  0 on Android), `sensitivityIso` i32, `awbMode` i32, `neutralColorPoint`
  2×f32. A field the platform cannot measure records the absent value (0,
  or −1 for `awbMode`), never a guess.
- **Pose correction**, 52 bytes: `correctedPose` 7×f32 (tx ty tz qx
  qy qz qw — the pose the fusion actually used), `floorNormal` 3×f32,
  `floorOffset` f32, `source` i32 (1 the frame's own depth, 2 the platform's
  horizontal plane, 0 carried over), `inliers` i32.
- **Second depth**, 32-byte header + data: `width`, `height`,
  `rowStrideBytes`, `usedBytes` i32×4, `fx fy cx cy` f32×4, then `usedBytes`
  of u16 millimetres (0 invalid).

What Android writes in this round: live capture enables
`Config.LightEstimationMode.AMBIENT_INTENSITY` and records the **light**
section on every frame whose estimate is valid (mode 2; the ARCore
**gamma-space RGB correction factors** (red, green = always 1.0, blue) each
raised to the power 2.2 into linear RGB — ARCore's correction is not an XYZ
tristimulus, and `getColorCorrection` writes a four-component array;
exposure, ISO, AWB mode and neutral colour point from `imageMetadata` when
available); the **second depth** section only when the start argument
`recordFullDepth` is set (default false) — the full depth image, copied like
the fused one; the **pose-correction** section is never written (`hasPoseFix
= 0` — Android has no per-frame floor estimate yet), but the reader consumes
it and the replay can apply it.

Replay overrides (the replay call's arguments): `voxelCap` (integer above 0;
replaces the recording's cap), `confidenceMode` (`HARD`/`SOFT`),
`poseCorrection` (bool, default false). With `poseCorrection` true a frame
carrying the pose-correction section integrates with the recorded corrected
pose, others keep their own; the report counts them in
`poseCorrectedFrames`. Invalid values are refused with typed errors, never
guessed.


