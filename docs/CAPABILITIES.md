# Structura — capability map + deep-tech build

> What Polycam (and the best scanners) can do, mapped to what Structura will do —
> open-source, on-device, honest. Ordered roughly by build depth. This is the
> north-star surface; `ROADMAP.md` sequences it, `IOS-CAPTURE-SPEC.md` details the
> native capture, this file is the **full menu** including the deep-tech frontier.
>
> Legend: ✅ built · 🟡 partial/stub · ⬜ planned · 🔬 deep-tech (research-grade)
>
> **Validation** states the evidence behind each row — a status alone says
> nothing about testing. Values: *phone-tested* (the build that ran on a
> device, per `docs/HANDOVER.md`), *desktop only* (compiled and tested on the
> desktop, not run on a phone), or *unverified* (planned, or never exercised).
> Phone-tested builds: iPhone 15 Pro, owner reports up to **v0.15.7**
> (2026-12-12); v0.15.8–v0.15.9 are NOT phone-confirmed. Pixel 7a: nothing
> since **v0.11.0** has run on it. There is no measured real-room accuracy.

## A. Capture (get the data)
| Capability | Structura | Notes | Validation |
|---|---|---|---|
| LiDAR mesh (rooms/objects) | 🟡 | Runs on an iPhone 15 Pro (owner, 2026-12-12): tracking without loss, plane fitting and export work; the owner last reported on v0.15.7 (camera image hidden, switch works); the features of v0.15.6 and the fixes of v0.15.8 and v0.15.9 (colours, thinning) are not phone-confirmed. Per-face classes are read since v0.16.0 and written per fused point (the row "Per-face semantic class" below; not phone-confirmed); open: ceiling often under-scanned; weak planes doubtful (marked since v0.15.6) | phone-tested (iPhone 15 Pro, v0.15.7) |
| Depth point cloud + confidence | 🟡 | Since v0.16.0 iOS = fused on the phone: every valid depth sample of every fused frame unprojected with the frame's floor-corrected pose and averaged per voxel — per-point sample count, mean confidence, mean colour (#56). Android = fused TSDF surface (no confidence section) plus the per-voxel sample count in STC1 flag `0x4` (#58, #60) — the count is one observation = one depth sample's update of one voxel in the truncation band, not a count of distinct depth samples. The SAVED cloud of a `fused-voxels` scan IS that fused cloud, and states its origin in scan.json (`pointCloudOrigin: "fused-voxels"`), the report and the exports (#57) | the v0.16.0 fusion, writer and origin behaviour is compiled and tested by CI and on one Linux machine, NOT run on a phone; the phone reports on record are those of older builds (`docs/HANDOVER.md` section 5), none of v0.16.0; the origin statement is desktop only (tests) |
| **Photo mode (photogrammetry)** | ⬜ | RealityKit `PhotogrammetrySession` → textured USDZ; far more detail than LiDAR for objects. On-device iPhone support not verified | unverified (planned) |
| **Face/bust mode (front TrueDepth)** | ⬜ | structured-light depth, close range | unverified (planned) |
| Whole-space vertex colour | 🟡 | Whole-mesh colouring exists; neutrality, live/saved agreement and keyframe loss remain validation items (≤ 144 stored views and a corrected, depth-gated, blended colour read since v0.15.13 — compiled by CI only, not run on a phone; a warm cast was observed) | phone-tested (v0.15.7; the v0.15.8 colour fix is unverified) |
| Live coverage / quality feedback | 🟡 | Absolute cell coverage and tracking guidance; green denotes observations, not accuracy. Today's bars (v0.15.6) are relative to the best-covered direction and can say "enough" too early | desktop only (v0.15.6 bars); compass guidance is unverified (in the v0.11.0 Android build, never reported) |
| **Guided capture** | 🟡 | ceiling missing, gap direction, stall hint and live-fit verdict exist. Open: "dark corner" needs a brightness value the native sides do not send | phone-tested (Room_2 captured with live fitting on, iPhone 15 Pro); v0.15.6 hints desktop only |

## B. Reconstruct (turn frames into a model)
| Capability | Structura | Notes | Validation |
|---|---|---|---|
| Anchor mesh fusion | ✅ | consolidate `ARMeshAnchor`s | phone-tested (iPhone 15 Pro, v0.15.7) |
| TSDF fusion + mesh extraction (Android) | ✅ | Kotlin TSDF + Surface-Nets (not marching cubes), replay harness, recordings. Limits measured on three Pixel recordings (DECISIONS.md). Not run on a phone since v0.11.0 | phone-tested (Pixel 7a, v0.11.0) |
| **De-drift / de-duplicate** | 🟡 | analysis on every scan, manual merge from the viewer; automatic merge stays OFF until a measured improvement exists. Pose correction queued (HANDOVER §6 item 4) | desktop only (replay-measured) |
| **Hole fill / gap repair** | 🟡 | since v0.15.6: viewer-only "planar completion (inferred)" over fitted planes; never saved or exported (owner decision). No real hole detection yet | desktop only (v0.15.6) |
| Large-scan limits | ⬜ | no tested envelope: all iPhone mesh anchors are retained, the checkpoint runs on the main thread and can freeze, replay does not exist on iPhone. Publish only the tested envelope, never "unlimited" | unverified |
| **🔬 Gaussian Splatting** | 🔬 | untrained seed PLY exportable since v0.15.6; posed colour frames exist in recordings. Training and rendering on a phone are not built (see SPLATTING-SPEC.md) | desktop only (seed export, v0.15.6) |
| **🔬 NeRF / neural surface** | 🔬 | alternative photoreal reconstruction; heavier, on-device is frontier | unverified (not built) |

## C. Understand (make it smart, not just a shape)
| Capability | Structura | Notes | Validation |
|---|---|---|---|
| Per-face semantic class | 🟡 | Since v0.16.0 iOS reads ARKit's per-face class and writes the contract code per fused point (the class codes of DECISIONS.md R34, aligned with LAS 1.4 where LAS has the same meaning: 0 none, 2 floor, 32 wall, 33 ceiling, 34 door, 35 window, 38 furniture (iOS: table, seat); nearest face centroid within 0.10 m, else 0) — #56, with its review fixes (Apple's raw 6 = window, raw 7 = door; 34 is door, 35 is window) — and the code reaches the LAS, E57, PLY and PTS exports (#57); Android's points get classes only from the export-time fitted-plane claim (#59). A floor plan from the classes stays planned | NOT MEASURED on a device: the raw ARKit class values and their byte layout were read from the SDK header and Apple's documentation; compiled by CI and on one Linux machine |
| Fitted structural planes | 🟡 | real scans expose duplicates, weak support and convex-outline loss (Room_2: three floor heights, a duplicate wall, a 162-point ceiling, 30% of points unclaimed); "firm/doubtful" is display-time only and doubtful planes still enter every export | phone-tested (Room_2, iPhone 15 Pro, 2026-12) |
| **Room segmentation** | ⬜ | split a multi-room scan into named rooms (from classes + connectivity) | unverified (planned) |
| **Object detection / labels** | ⬜ | Vision + the class data → "bunk bed", "sink"; feeds the tinyLLM naming | unverified (planned) |
| **Auto floor-plan** | ⬜ | project walls → a clean 2D architectural plan with door/window openings + dimensions | unverified (planned) |
| On-device scan naming/描述 | ✅ | `scan_summary` (deterministic) + `llm_namer` (tinyLLM, phrasing only) | unverified (no phone report) |

## D. Interact (view + use it)
| Capability | Structura | Notes | Validation |
|---|---|---|---|
| 3D viewport (orbit/solid/wire/points) | ✅ | projection and depth sort on the CPU, triangles drawn by the graphics processor (up to 400k); web reference viewer built | phone-tested (Android v0.11.0; iPhone v0.15.7) |
| Control/check distances | 🟡 | multiple independent checks planned; one manual rescale exists (reference distance, scales mesh + cloud + planes) | phone-tested (Android v0.11.0 build) |
| Loop measurement | 🟡 | Android only (seam offset of a 360° scan, shipped with the scan); iPhone planned | phone-tested (Android); iPhone unverified |
| Measure (tap-two-points, area, bbox) | 🟡 | distance + bbox built; area planned | phone-tested (Android v0.11.0 build) |
| Edit (crop, delete region, re-orient) | ⬜ | clean up a scan by hand | unverified (planned) |
| Annotations | ⬜ | planned | unverified (planned) |
| **AR mode — view the house in your room** | ⬜ | **you asked for this.** Place the scan at real scale via ARKit + AR Quick Look (USDZ), or a live `ARView`: walk around your captured condo as a hologram, or drop a scanned object onto your real desk | unverified (planned) |
| **AR mode — walk-through / first person** | ⬜ | stand inside the scanned space in AR/VR, doll-house ↔ life-size | unverified (planned) |
| **Web share (three.js / <model-viewer>)** | 🟡 | the web viewer is the seed; sharing stays an offline file/bundle — a shareable web link would conflict with the no-network policy | desktop only |

## E. Export + share (get it out)
| Capability | Structura | Notes | Validation |
|---|---|---|---|
| OBJ · glTF/GLB · PLY · STL | ✅ | all done; no Draco/meshopt support exists | phone-tested (iPhone 15 Pro exports, ≤ v0.15.7) |
| LAS/E57 | ✅ | built (LAS 1.4 uncompressed; E57 ASTM E2807, validated with libE57Format on the desktop); phone export validation pending | desktop only |
| LAZ/PTS | 🟡 | LAZ planned; PTS point-cloud export built (`lib/export/pts_exporter.dart`, before this release), since v0.16.0 with a sample-count and a class column when the scan carries them (#57, #59) | PTS: desktop only; LAZ: unverified (planned) |
| DXF · IFC · PDF report | ✅ | DXF planes as 3DFACE, IFC 4x3 structural planes, PDF scan report. Doubtful planes enter every export today; firm-by-default gating is decided, not built | desktop only (phone export not reported) |
| **USDZ** (AR Quick Look) | ⬜ | native Model I/O; the key AR + Apple-ecosystem format. No native handler on either platform | unverified (planned) |
| Save render to Photos | ✅ | image renders only (`renderScanToPng`) | unverified (not reported from a phone) |
| Save model | ✅ | files go through the share sheet | phone-tested (iPhone 15 Pro, ≤ v0.15.7) |
| Point-cloud export (PLY) | ✅ | mesh + cloud; since v0.16.0 the saved cloud of a `fused-voxels` scan is the fused cloud itself (sample count, confidence, colour and class where the platform writes them); any other scan keeps the processed mesh's confidence-free vertex set (#57, #60) | the mesh-and-cloud export is phone-tested (iPhone review bundles, ≤ v0.15.7); the v0.16.0 change is desktop only |
| Splat export (`.ply`/`.splat`) | 🟡 | the untrained seed PLY exists as a labelled export row (v0.15.6); a trained splat does not | desktop only (v0.15.6) |

## The deep-tech spine (what makes Structura more than a wrapper)
1. **Guided + heatmap capture** — the app shows gaps live, so scans stop coming out
   with "a lot missing". (Highest ROI: fixes the root cause.)
2. **De-drift + hole-repair** — turn a messy handheld scan into a clean model
   (the two-toilets / doubled-table / missing-window problems).
3. **Gaussian Splatting on-device** — photoreal capture that looks like the real
   room, the current frontier; the biggest "wow" and a real research build.
4. **Semantics → floor-plan + AR** — classes → rooms → a clean plan, and view the
   whole thing in AR at real scale.

All on-device, private, open-source, honest (missing/inferred data always labelled).
