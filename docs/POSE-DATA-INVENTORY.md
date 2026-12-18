# Pose & Depth Data Inventory — Structura (pre loop-closure feature)

> Written on 2026-12-12 by reading the code of v0.15.4; file:line references refer
> to that version. Statements compiled by a worker and spot-checked, not every
> line read twice. Start here before any change to poses, recordings or drift
> correction (see `docs/HANDOVER.md`, section 6, item 4).
>
> **Superseded in part on 2026-12-18 (v0.16.0).** The iOS table below describes
> v0.15.4 and is history where it differs from `docs/IOS-CAPTURE-SPEC.md` and
> DECISIONS.md R34: since v0.16.0 the iPhone fuses its depth frames on the device
> and saves the fused cloud with the scan (rows 2 and 3, column "with saved
> scan"), records STR1 version 6 including each frame's floor-corrected pose
> (row 1, column "in recording"), and writes a class per point. The Android
> table was not re-read for v0.16.0; what the round changed there — the
> version-6 writer and reader, the replay overrides, the per-voxel sample count
> — is in R34.

All paths relative to repo root. "(seen)" = line read directly; "(inferred)" = derived from read code. "n/a" = question does not apply.

## iOS (ARKit, `ios/Runner/`)

| data | in memory during scan | in recording | with saved scan | evidence (file:line) | how sure |
|---|---|---|---|---|---|
| 1. Camera pose | Only keyframe ring (camera position + projection closure) and transient `lastFrame` (every 10th frame); no pose history | Yes — 7 floats per recorded frame; ≤10 fps, only `.normal` tracking | No — result map has world-space mesh/cloud only; `recordingPath` links the STR1 | StructuraCapturePlugin.swift:546-548, 583-584, 1000-1015, 1103-1115; FrameRecorder.swift:339-345; :1312-1314 | seen |
| 2. Depth frames | Transient only (`lastFrame` reused at finish for point cloud) | Yes — full sceneDepth map, Float32 m → DEPTH16 mm, every pixel, every recorded frame (≤10 fps) | No (recording only) | StructuraCapturePlugin.swift:1021-1051, 1284; FrameRecorder.swift:364-372 | seen |
| 3. Confidence image | Only last frame's, read at finish for STC1 confidence | No — recording always writes "absent" (`confidence: nil`) | Per-point confidence floats in the STC1 cloud blob | StructuraCapturePlugin.swift:1580, 1623-1635, 1169; FrameRecorder.swift:228-231 | seen |
| 4. Tracked feature points (`rawFeaturePoints`) | Yes, but only when `liveVectorize` flag ON: ≤100 FIFO samples/id, ≤8192 exported | No | No — only throttled event keys `liveFeaturePoints`; reset at teardown | StructuraCapturePlugin.swift:536-538, 917-925, 1340; FeaturePoints.swift:46-58 | seen |
| 5. Camera image (YUV) | Keyframes keep a 640-wide colour grid + depth map, ≤144 × ~0.66 MB (v0.15.12: full-res Y+CbCr planes, ≤24 × ~4 MB) | Yes — nearest-neighbour subsample, luma ~640 wide, tight planes | No | StructuraCapturePlugin.swift:179-182, 1053-1101 | seen |
| 6. Mesh | `ARMeshAnchor` dict kept whole scan | No | Yes — fused to STM1 at finish | StructuraCapturePlugin.swift:28, 690-708, 1460-1521 | seen |
| 7. Replay of recording | — | Writer only; no on-device reader | **not found** (searched all ios/Runner/*.swift for `replay`/`RecordingReader`; header names the Kotlin JVM reader) | FrameRecorder.swift:5-15; ios/Runner/frame_recorder_harness/main.swift:13 | seen |
| 8. Loop-closure measurement | **not found** | **not found** | **not found** (searched ios/Runner for `loop`/`Loop`/`drift`) | — | seen (absence) |
| 9. Keyframe-like storage | Yes — distance-sampled ring: ≥0.35/0.2/0.5 m (mode), max 144 since v0.15.13 (24 before), 640-wide color + depth map + pose | No | Colors baked into STM1 mesh at finish | StructuraCapturePlugin.swift:172-185, 675-688, 1460-1488 | seen |

## Android (ARCore, `android/.../structura/`)

| data | in memory during scan | in recording | with saved scan | evidence (file:line) | how sure |
|---|---|---|---|---|---|
| 1. Camera pose | Per-frame transient (fed to loop tracker, then packet); no history after integration; loop tracker keeps start/last position | Yes — 7 floats per accepted packet | No — result has no pose history; only loop JSON | ArDepthRenderer.kt:1471-1476, 1680-1687; Recording.kt:423-424; StructuraCapturePlugin.kt:1299-1313 | seen |
| 2. Depth frames (raw) | Pooled buffer per packet, released after TSDF integration; grid holds fused state | Yes — full raw-depth bytes every accepted packet; every 2nd rendered frame, gated on fresh timestamps | No (grid → mesh at finish) | ArDepthRenderer.kt:458, 1484-1504, 1630; ScanFusion.kt:438-447; Recording.kt:436-440 | seen |
| 3. Confidence image | Same pooled packet as depth | Yes — one byte per depth pixel, same cadence | No | ArDepthRenderer.kt:1559-1571, 1631-1632, 1694; Recording.kt:441-448 | seen |
| 4. Tracked feature points (`acquirePointCloud`) | Yes — `FeaturePointCloud` accumulator every tracking frame; ≤100 samples/id, ≤8192 exported | No | Yes — `featurePointCount`/`featurePoints` blob in finish/checkpoint result | ArDepthRenderer.kt:483, 502-544, 552-562; StructuraCapturePlugin.kt:1310-1313; FusionCore.kt:1786+ | seen |
| 5. Camera image (YUV) | Pooled per packet, released after integration | Yes — full-res YUV_420_888 planes as-is, no subsampling | No | ArDepthRenderer.kt:1553-1554, 1614-1638; Recording.kt:449-464 | seen |
| 6. Mesh | TSDF voxel grid (`TsdfGrid`) fused from raw depth | No | Yes — Surface-Nets extraction at finish → STM1 | FusionCore.kt:1083-1170; SurfaceExtractor.kt:104-111; ScanFusion.kt:319-331 | seen |
| 7. Replay | Yes — worker thread re-runs production fusion | n/a | Result map with report + mesh/cloud SHA-256 | StructuraCapturePlugin.kt:1027-1105 (`replayRecording`); :1065 `RecordingReader.open`; :1070 `FusionReplay.replaySequential` | seen |
| 8. Loop-closure measurement | `LoopClosureTracker`: integrated path length + start↔current distance at return (≥3 m path, ≤0.5 m radius) | No | Yes — live `loopClosed` event; finish/checkpoint ships `{"closed","driftMeters","pathMeters"}` as result key `loop` | LoopClosureTracker.kt:24-68; ArDepthRenderer.kt:1476-1480, 611-614; StructuraCapturePlugin.kt:1603-1616, 1307 | seen |
| 9. Keyframe-like storage | No keyframe concept. Distance-based state: loop tracker's start position only. Live snapshots every 30 integrated frames (cadence, not distance) | No | No | searched all *.kt for `keyframe` — no matches; FusionCore.kt:395; ScanFusion.kt:543 | seen |

## Differences between the platforms

- Recording cadence: iOS throttles to ≤10 fps and skips non-normal tracking; Android records every accepted packet at ½ render rate with freshness/stale-pair gates.
- Confidence: Android records a per-pixel confidence image; iOS never records one (ARKit has none for the recording; sceneDepth confidence is used only for the finish point cloud).
- Camera image: iOS subsamples to ~640-wide luma; Android stores full-resolution YUV_420_888.
- Depth processing: Android fuses raw depth into its own TSDF (mesh extracted at finish); iOS has no depth fusion — the mesh is ARKit's `ARMeshAnchor` output.
- Feature points: both accumulate a robust tracked-point cloud, but Android ships it with the saved scan; iOS sends it only in live events.
- Replay: Android re-processes STR1 on-device; iOS only writes STR1 (decoded by the Android JVM reader).
- Loop closure: measured only on Android (path length + start↔current drift at return, shipped in the result); nothing on iOS.
- Keyframes: iOS keeps a distance-sampled color-keyframe ring in memory; Android has no keyframe mechanism.

Not determined from native code: runtime image dimensions (LiDAR/ARCore depth and camera resolutions are device values, not constants); whether the Dart layer persists the `loop`/`featurePoints` result keys to scan.json on disk (lib/ not inventoried).
