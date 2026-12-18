# Structura — Architecture

One Flutter app, two native capture plugins. Processing, viewing, storage and
export are shared Dart; capture itself is NOT identical: on iOS the mesh is
ARKit's own consolidation and only Android runs Structura's TSDF fusion.

## Data flow

```
                 ┌──────────────────────────────────────────────┐
   depth sensor  │  NATIVE plugin  (per platform)               │
   ────────────► │  iOS:    ARKit ARMeshAnchor + sceneDepth      │
                 │          (ARKit consolidates the mesh; no     │
                 │          Structura TSDF on iOS)               │
                 │  Android: ARCore Depth API (16-bit depth)     │
                 │          → Structura TSDF fuses frames → mesh │
                 │  → pack as STM1 / STC1 binary blob            │
                 └───────────────┬──────────────────────────────┘
                                 │  MethodChannel "structura/capture"
                                 │  EventChannel  "structura/capture/events"
                 ┌───────────────▼──────────────────────────────┐
                 │  DART  (shared)                               │
                 │  MeshCodec.decode → MeshData / PointCloud     │
                 │  ScanProcessor   (raw→clean, on an isolate)   │
                 │    └ MeshOptimizer (weld/islands/decimate/norm)│
                 │  GL viewer       (orbit / shade)              │
                 │  Exporters       (OBJ/glTF/GLB/PLY/STL/DXF,  │
                 │                    LAS/E57/IFC, PDF report)  │
                 │  ExportService   (share sheet + save Photos) │
                 │  USDZ ── MethodChannel "structura/export" ──►│
                 │         no native handler on either platform │
                 └──────────────────────────────────────────────┘
```

## The capture contract

`lib/capture/capture_channel.dart` is the entire boundary. Methods:

| Method | Direction | Purpose |
|--------|-----------|---------|
| `querySupport` | Dart → native | Can this device capture depth, and at what quality? |
| `start` | Dart → native | Begin a session (`voxelSize` arg). |
| `pause` / `resume` | Dart → native | Hold / continue without discarding geometry. |
| `finish` | Dart → native | Fuse + return the completed scan (STM1 mesh + STC1 cloud). |
| `cancel` | Dart → native | Discard. |
| events stream | native → Dart | `{ coverage, frameCount, vertexCount, preview? }` ~6×/s. |

**Why one binary blob, not per-vertex calls:** a room scan is 100k–1M vertices.
Crossing the platform channel with typed-data blobs (see `MeshCodec`) is O(1)
calls; method-per-vertex would be unusable.

### Connecting the plugin (bring-up)

The channel only works if the native plugin is **registered**. That happens in:
- **iOS** — `ios/Runner/AppDelegate.swift` calls
  `StructuraCapturePlugin.register(with: registrar(...))`.
- **Android** — `android/.../MainActivity.kt`'s `configureFlutterEngine` calls
  `StructuraCapturePlugin(this).register(engine.dartExecutor.binaryMessenger)`
  and registers the `structura/ar_view` platform view through the plugin
  binding.

### iOS capture pipeline and platform differences

iOS does not run the Kotlin fusion. The Swift plugin
(`StructuraCapturePlugin.swift`) consolidates ARKit's `ARMeshAnchor`s into
STM1 at finish and emits the same `live*` keys from tracked feature points.

| | iOS (ARKit) | Android (ARCore) |
|---|---|---|
| Mesh | ARKit mesh consolidation | Structura TSDF + Surface-Nets |
| Native point cloud | since v0.16.0 the voxel-mean of every valid depth sample of every fused frame — sample count, mean confidence, mean colour and a class per point (before: last camera frame only) | Surface Nets vertices of the whole fused scan, since v0.16.0 with a sample count per vertex |
| Vertex colour | keyframe ring (≤ 144, the least useful view evicted), landscape pinhole projection with a depth-consistency gate, best 4 views blended (v0.15.13, compiled by CI only), BT.601 | YUV sampled per point in fusion |
| Live fitting | tracked feature points | decimated snapshot |
| Loop seam | not measured | `LoopClosureTracker` |
| Frame recording | STR1 since v0.15.4, ≤ 10 frames/s, not replayable on the phone | STR1, replay in the Android engine |
| Checkpoint | whole scan on the main thread — can freeze | worker thread |

The iPhone live fit has run on a device (Room_2, owner iPhone 15 Pro);
overlays and the v0.15.6–v0.15.9 fixes remain unverified on a phone.

### Android capture pipeline (shipped, v0.3 correctness milestone)

The capture screen embeds `structura/ar_view` — a `GLSurfaceView` platform
view (hybrid composition; SurfaceView-class views need it) whose renderer owns
**all** ARCore session calls on the GL thread (channel calls hand off via
volatile flags; `finish` is single-flight through finalization with a 60 s
watchdog):

1. **Camera background** — ARCore camera texture drawn full-screen
   (`transformCoordinates2d` keeps UVs display-correct). Plane finding runs
   `HORIZONTAL_AND_VERTICAL` (walls are the structural product).
2. **Acquisition → immutable packets** (every 2nd frame) — `acquireRawDepthImage16Bits()`,
   `acquireRawDepthConfidenceImage()` and the CPU camera image are copied into
   buffers from an **owned pool** (`FrameBufferPool`) and sealed into an
   **immutable `RawFramePacket`**: packet ID, frame/depth/camera timestamps,
   tracking state, physical pose (plain quaternion), texture AND CPU
   intrinsics, dimensions/strides, the ARCore-built depth→CPU-image pixel map
   (`Frame.transformCoordinates2d(TEXTURE_NORMALIZED → IMAGE_PIXELS)` — crop,
   rotation and aspect handled by ARCore), and the exact `CaptureSettings` the
   user chose. If the pool is exhausted the frame is dropped **before** any
   copy; the worker returns buffers exactly once (double-release is rejected
   atomically), so a delayed worker can never observe mutated data. Freshness
   is gated on OUR last-seen depth timestamp (stale reprojections add nothing).
   Room vs Object is an EXPLICIT pre-capture choice; the applied values are
   logged (Logcat + `startInfo`/`appliedConfig` HUD event). Opt-in STR1 frame
   recording (`frames.str1`, per-frame CRC32) is appended on the worker BEFORE
   integration, so a replay fuses exactly what was fused.
3. **Fusion (pure Kotlin, JVM-testable)** — `TsdfGrid` back-projects each
   depth pixel with the camera's **texture intrinsics** scaled to the depth
   image and the corrected convention — image rows are top-origin, the ARCore
   camera frame is +Y up with −Z forward: `dy = (cy − v − 0.5)/fy` (the
   shipped `(v − cy)` mirrored the world). Pixels march a ±2-voxel TSDF band
   (`sdf = t − z`: negative = free space); confidence/incidence gates and the
   capped incremental weighted average (clamped growth, bounded EMA at the
   cap; colour carries its own weight) run as measured, configurable
   ablations (`CaptureSettings`: `minConfidence`, `minIncidenceCos`,
   `edgePolicy`/`edgeWeight`, `integrationMode` RAY_BAND | VOXEL_CENTER).
   The two models share the cleaned semantics: no 0.5 weight floor, the cap
   gates only NEW allocations (existing voxels keep refining at the cap),
   edge pixels weigh `edgeWeight` (0.5) instead of the maximum, the
   forward/backward depth-neighbour fallback uses the ACTUAL neighbour
   coordinates, and missing-confidence frames are counted explicitly.
   `VOXEL_CENTER` walks the truncation region with a 3D DDA (Amanatides–Woo —
   off-axis rays cannot skip voxels), evaluates sdf AT THE TRUE VOXEL CENTRE
   by world→camera reprojection (depth AND confidence sampled at the
   projected pixel), rejects invalid/outside/over-truncated observations with
   NO t−z fallback, and updates each voxel at most once per packet.
4. **Finalization (ONE coherent result)** — `SurfaceExtractor.extractAll`
   returns the mesh AND its cloud, and the cloud IS the mesh's vertex set
   (interpolated zero crossings with fused colours) — never a second
   voxel-centre layer. Sparse: candidate cells and sign-changing primal edges
   come from OCCUPIED voxels (work scales with geometry, not the bounding
   volume; `visitedCells`/`visitedEdges` instrumented). Quads emit only for
   sign-changing SHARED primal edges (no interior sheets); winding derives
   deterministically from each edge's axis + endpoint sdf signs; outward
   normals (−∇sdf) with a deterministic crossing-edge fallback — unit and
   finite always; χ = 2 and positive signed volume pinned by tests.
   `snapshotSurface` remains a clearly-labelled lightweight live-preview
   pass, never the production result.
5. **Finish** — single-flight with a 60 s watchdog and TYPED failures
   (`no-frames`, `extract-empty`, `extract-failed`, `finish-timeout`,
   `cancelled`, `finish-in-progress`) that the Dart side maps to
   `CaptureFailure`; a failed finish ENDS the session and the capture UI
   performs a clean restart. `finish` returns the raw wire blobs too;
   ScanStore archives them as `raw_mesh.stm1`/`raw_cloud.stc1` next to the
   processed geometry, and reference-distance calibration scales mesh, cloud
   AND plane polygons together.
6. **Recording + replay** — opt-in STR1 recording (per-frame CRC32) streams
   to `.str1.partial` and atomically renames only on full success; the
   `.meta.json` sidecar carries health/linkage; cancel ABORTS to flagged
   salvage. Replay goes through the SHARED `FusionReplay` path (same
   integration + finalization as live), streams one packet at a time (memory
   bounded by grid + frame), applies ablation overrides to the grid AND every
   packet while keeping the recording's settings as provenance, and reports
   SHA-256 mesh/cloud digests. Deterministic sequential replay is the named
   mode. ARCore MP4 recording can supplement acquisition debugging but is NOT
   a deterministic geometry golden. Recordings persistently store full-colour
   frames, depth and poses — opt-in, deletable from Diagnostics, and deleted
   with their linked scan.
7. **Progress + status** — events carry the acquisition counters
   (acquired/fresh/stale/submitted/integrated/dropped/failed), queue latency
   and per-stage timings; the diagnostics screen states plainly that a
   synthetic self-test pass proves the pipeline on ideal input — never that
   real ARCore input is good or bad.

`ScanProcessor` preserves loop/geo/calibration/planes through processing,
measures weld/island/decimate before→after (`ProcessMetrics`, persisted), is
non-destructive (input buffers never written — pinned), and automatic
`DeDrift.merge` is **off by default** — the doubling analysis is always
reported; merging is an explicit opt-in or a viewer action until a measured
registration improvement is demonstrated. Real-room evaluation follows
`docs/EVALUATION-PLAN.md`.

### Device-free testing (simulate mode)

Real capture needs a depth sensor. To run/test the **whole** pipeline anywhere —
simulator, a plain machine, or `flutter test` — `CaptureChannel.simulate = true`
routes `finish()` to `SyntheticScan.room()` (`lib/capture/synthetic_scan.dart`): a
realistic noisy raw room-scan (seam-duplicated verts + speckle islands, no
normals) that flows through the *real* `ScanProcessor` → viewer → exporters. The
home screen shows a **“Try a simulated scan”** button when no sensor is present,
honestly labelled *Simulated*. `test/pipeline_test.dart` runs this end to end.

## Binary blob layouts

`MeshCodec` (Dart) ⇄ `encodeStm1` (Swift/Kotlin). Little-endian.

**STM1 (mesh):** `magic u32 | vCount u32 | iCount u32 | flags u32 | positions
vCount·3 f32 | [normals vCount·3 f32] | [colors vCount·4 u8] | indices iCount
u32`. flags bit0 = normals, bit1 = colors.

**STC1 (cloud):** `magic u32 | pCount u32 | flags u32 | positions pCount·3 f32 |
[colors pCount·4 u8] | [confidence pCount f32] | [sampleCount pCount u32] |
[class pCount u8]`. flags bit0 = colors, bit1 = confidence, bit2 = sample
count, bit3 = class (the last two since v0.16.0, DECISIONS.md R34).

## STR1 recordings and provenance

Frame recordings are STR1 **version 6** on both platforms from v0.16.0 on
(DECISIONS.md R34: a settings block, a header JSON, and three optional
per-frame sections — light, pose correction, second depth — behind their
flag bytes). Before that, **version 5** on Android from the distance-weight
work onward (per-frame CRC32; v4 appended the seven fusion gate settings; v5
appends the four distance-weight settings, +13 settings bytes; v2/v3/legacy
layouts still read, with pre-v5 recordings replaying at the full weight they
captured). The `.meta.json`
sidecar carries health and linkage; `scan.json` stores `recordingPath` once
the recording is linked after Done, and deleting the scan deletes a linked
recording. iPhone recordings use the same format — version 6 from v0.16.0 on
(version 4 before) — at up to 10 frames/s (`test/fixtures/ios_sample.str1` is
the iOS pipeline's version-6 recording, read by an Android test); replay exists
only in the Android engine. Geometry provenance is recorded:
`Scan.pointCloudOrigin` (`last-frame-depth`, `fused-depth`, `processed-mesh`,
and since v0.16.0 `fused-voxels`, DECISIONS.md R34) is persisted in
`scan.json` and carried through the report and the exports; raw STC1 stays
diagnostic-only; absent confidence is represented as absent, never as zero.

## Storage + georeferencing (`lib/storage/scan_store.dart`)

Finished scans **auto-save** (simulated scans don't) to one directory per scan
under `<documents>/scans/<id>/`:

```
scan.json        metadata v1: id, name, createdAt, quality, counts, bbox, geo?,
                 loop, calibration, diagnostics, and `recordingPath` once a
                 frame recording is linked to the scan (after Done)
mesh.stm1        MeshCodec.encodeMesh — same codec as the capture channel
cloud.stc1       MeshCodec.encodeCloud of the scan's saved cloud — a
                 fused-voxels scan keeps its fused cloud with the arrays
                 (v0.16.0, DECISIONS.md R34); any other scan: the PROCESSED
                 mesh's vertex set (+ RGBA); no confidence
raw_mesh.stm1    native finish blobs archived as delivered, when the native
raw_cloud.stc1   side returns them (Android); diagnostic only
primitives.json  fitted plane objects (Vectorize Phase 1 sidecar, versioned)
thumb.png        renderScanToPng at save time (best effort)
scan.geojson     sidecar for geotagged scans (RFC 7946 point, lon/lat/alt order)
```

`list()` reads only `scan.json` (fast home grid); `load()` rebuilds the `Scan`
via the codecs. The home screen lists recent scans (tap to open, long-press to
rename/delete); the viewer's title tap renames.

**Georeferencing, no VPS:** when the user opts in ("Geotagging" toggle on the
home screen), the scan start records GPS position and the compass heading once.
ARCore's world frame is gravity-aligned with `-Z` along the device's initial
facing direction, so the heading alone gives the full **ARCore-world →
East-North-Up** yaw alignment: `worldYawOffsetDegrees` (bearing of ARCore `+X`
clockwise from East) is stored with the position as `ScanGeo`, plus the
GeoJSON sidecar for map placement. Sensor-only — no network, no Geospatial
API, accuracy reported honestly (phone GPS ±3–5 m).

## Coordinate frames and georeferencing limits

Scan coordinates live in the platform's AR world frame: gravity-aligned, origin
at session start. On Android the documented alignment is ARCore-world →
East-North-Up from the single start heading (`worldYawOffsetDegrees`). The same
shared Dart geotag records GPS and heading on iPhone, but the ARKit-world yaw
alignment has not been verified on a device. Limits: one heading sample
(magnetometer ±3–8° outdoors, worse indoors), GPS ±3–5 m, and nothing
re-localises during a scan. Positions are honest site context for map
placement — not a georeferenced coordinate reference and not an accuracy claim.

## Processing (`lib/mesh/scan_processor.dart` + `optimize.dart`)

**`ScanProcessor` is the stage that turns a RAW capture into a usable scan** — the
piece that was missing when the app "took something but didn't know what to
process." Capture used to hand the dense, noisy, seam-duplicated ARKit/ARCore mesh
straight to the viewer. Now:

- `capture_screen._finish()` calls **`ScanProcessor.process(rawScan)`** right after
  the native fuse, before the viewer ever mounts.
- The viewer's manual "Optimize" button calls **`ScanProcessor.reclean(mesh)`** —
  the same code path, so behaviour can't drift between the two entry points.

`ScanProcessor` **runs off the UI thread** via `compute()` (a background
isolate), and it **chooses parameters from the capture quality**
(LiDAR welds tight + keeps detail; depth-from-motion welds loose + culls
harder). Published timings are desktop timings (the v0.15.9 thinning step
takes about one second on a desktop replay mesh); no phone timing exists.
Exception: the iPhone checkpoint processes the whole scan on the main thread
and can freeze the screen. It reports `ProcessStage` progress for the capture
spinner. Covered by `test/scan_processor_test.dart` (welds seams, drops
speckle, unit normals, in-range indices, budget, metadata preserved).

`MeshOptimizer` (`optimize.dart`) holds the pure ops the processor runs, in order:

1. **weld** — spatial-hash merge of near-duplicate verts (chunk seams). 1–4mm.
2. **removeSmallIslands** — union-find; drop components under N triangles (noise).
3. **decimate** — vertex-clustering to a triangle budget. Fast + robust on
   non-manifold scan meshes (QEM is a later hero-export option).
4. **recomputeNormals** — area-weighted smooth normals.

The ops are pure + isolate-safe (no Flutter deps); `ScanProcessor` is the only
thing that should call them, and it does so on the isolate.

## Accuracy and error model

No real-room accuracy is known: Room_2's room was never independently
measured. Absolute checks use independent room controls; Dot3D/ARKit
comparisons are labelled relative comparisons. What exists today: one manual
reference-distance rescale (viewer; scales mesh, cloud and plane polygons
together), an Android-only loop-seam measurement, and support measures in the
report (plane fit residual RMS, wall flatness, tilt). A user-entered span
checks scale locally; neither it nor a small seam proves scene accuracy, and
residuals are support measures, not surveyed accuracy. Planned (review
2026-12-13): multiple control/check spans with at least two withheld from
calibration, and the seam measurement ported to iPhone poses — measurement
only, no geometry correction. Plane RMS, self-consistency, coverage or
agreement with another app must never be reported as real-world accuracy.

### Vertex color + point cloud (native side)

`finish()` in the iOS plugin now also gives the processor the data it's designed
for: it **samples per-vertex colors** by projecting each mesh vertex into the
captured camera image (`ColorSampler`, BT.601 YCbCr→RGB), and **fuses a colored,
confidence-weighted point cloud** from `sceneDepth` (unproject depth pixels →
world). So STM1 now carries colors (flags bit1) and STC1 is populated — the
confidence heatmap view and point-cloud export finally have real data.

**Raw versus saved cloud (I06).** Since v0.16.0 a scan whose native cloud is
`fused-voxels` keeps it as the saved cloud (DECISIONS.md R34):
`ScanProcessor.process` returns the same cloud instance — positions, colours,
confidence, sample count and class stay as the platform wrote them — the
viewer's Optimize, merge and undo paths leave it alone (they would otherwise
rebuild it from the mesh), and a straighten moves the points with the mesh.
On the iPhone that cloud is the voxel-mean of every valid depth sample of
every fused frame, each unprojected with the frame's floor-corrected pose —
sample count, mean confidence, mean colour, and the class of ARKit's nearest
mesh face per point; on Android it is the Surface Nets vertex set of the whole
fused scan with a sample count per vertex (no confidence). Any other scan is
processed as before: the saved cloud is whole-mesh-derived and
confidence-free — `ScanProcessor.process` replaces it with the processed
mesh's own vertex set (`cloudFromMesh`), likewise the viewer's Optimize,
merge, straighten and undo paths — and on the iPhone such a cloud was the
**last camera frame only** (per-point confidence kept), so it covered only
what the camera saw at the end of the scan. The native capture cloud of such
a scan is archived only as the `raw_cloud.stc1` diagnostic. Mesh vertices are
not independent LiDAR returns, and an absent confidence value must not be
read as a zero. Each scan records where its saved cloud comes from —
`Scan.pointCloudOrigin` (`last-frame-depth` / `fused-depth` /
`processed-mesh` / `fused-voxels`), persisted in scan.json and stated in the
report and the point-cloud exports; scans saved before this was recorded
stay "unknown" and nothing is guessed. The `fused-voxels` path is compiled
and tested by CI and on desktop machines; it has not run on a phone.


## 3D viewport (`lib/ui/mesh_view.dart` + `camera_math.dart`)

Projection, back-face culling and the depth sort run on the CPU in Dart; the
triangles are then handed to Flutter's canvas (`drawVertices`), which the
graphics processor draws in one call (DECISIONS.md D15). There is no GL plugin
or platform texture of our own, so the view runs identically on iOS, Android
and the simulator, and an off-screen render for "Save to Photos" is free
(`ui.PictureRecorder → toImage`).

- Projects verts through an orbit camera, **depth-sorts triangles** (painter's
  algorithm), back-face culls in screen space, shades with a headlight lambert.
- Modes: **solid · wireframe · points · confidence**. Full surfaces are drawn up
  to 400k triangles (`MeshViewState.maxTrianglesForSolid`, v0.13.0; the limit
  was 60k). Above that it auto-drops to points so the UI stays smooth (the
  export is unaffected).
- **Framing** fits the model's bounding sphere to the FOV (`CameraMath.fitDistance`
  uses `radius / tan(fov/2)`), so any scan is framed regardless of size; `distance`
  is a zoom factor around that fit.
- Camera math is factored into `camera_math.dart` and unit-tested
  (`test/camera_math_test.dart`) — the perspective matrix's w/z term placement is
  load-bearing (swapping them blows the projection up ~16×), so it's pinned.

`renderScanToPng(scan)` runs the same painter with a fixed 3/4 camera → PNG bytes
for `ExportService.saveRenderToPhotos`.

## Export (`lib/export/`)

- `exporters.dart` — OBJ (+ vertex colors), binary STL, binary PLY (mesh + cloud),
  DXF (planes as 3DFACE).
- `gltf_exporter.dart` — glTF 2.0 JSON + a packed GLB (POSITION/NORMAL/COLOR_0).
- `las_exporter.dart` — LAS 1.4 point cloud.
- `e57_exporter.dart` — E57 point cloud (ASTM E2807).
- `ifc_exporter.dart` — IFC 4x3 (`IFC4X3_ADD2`) structural planes.
- `report_pdf.dart` — the PDF scan report.
- `export_service.dart` — format → temp file → **share sheet** (`share_plus`) or
  **Photos** (`gal`, image renders only). USDZ does **not** round-trip to a
  native plugin: the `structura/export` channel has no handler on Android or
  iOS, so the Dart side raises a typed `ExportException` and "View in AR"
  (which would hand the scan to the system AR viewer as USDZ) is unavailable
  on both platforms.
- E57, IFC and the PDF report of a geotagged scan ask per export whether to
  include the position (default off), like the review bundle.
- Point-cloud formats: PLY, LAS 1.4 and E57 are built; phone export validation
  is pending. LAZ and PTS are planned; **no Draco/meshopt and no compressed-LAS
  support exists** (the LAS writer emits uncompressed LAS 1.4 only).
- Planned export gating (owner decision, review 2026-12-13): DXF/IFC default
  to firm planes; doubtful planes only on explicit request and on a separate
  DXF layer / IFC property. Current behaviour: the firm/doubtful standing is
  display-time only, and doubtful objects enter every export unchanged.

## Resource limits and checkpoints

No tested large-scan envelope exists — publish only measured limits, never
"unlimited". Known: at the 1.5-million-voxel cap the Android fusion grid alone
holds about 148 MB of heap (desktop JVM probe), before extraction. The iPhone
app retains all mesh anchors, memory grows with scan length, and the
checkpoint processes the whole scan on the main thread and can freeze the
screen. iPhone replay does not exist, so long-scan behaviour cannot be
replayed on the phone. Planned (review 2026-12-13): profile anchor/keyframe/
encode peaks, move checkpoint snapshots and processing off the main thread,
avoid duplicate full-mesh buffers, and bound peak memory and checkpoint stalls
with measured numbers before Append.

## Native wiring checklist (post-scaffold)

Still open: the USDZ exporter — iOS via Model I/O (`MDLAsset`), Android via a
bundled converter. Neither exists; see "Export" above.
Done: iOS registers `StructuraCapturePlugin` in `AppDelegate` and hosts the AR
camera view; Android registers `StructuraCapturePlugin` from `MainActivity`
and runs the GLSurface loop that acquires depth and fuses.

## Vectorize Phase 1 — plane objects

The first vectorize phase: recognized civil-engineering surfaces become
parametric plane objects (the "vector" form every later phase builds on).
Default OFF; when the flag is off every existing product is byte-identical
(pinned by `test/vectorize_flagoff_golden_test.dart`: processing bytes, DXF,
IFC).

```
processed mesh + detected planes (ScanPlaneInfo)
        │  ScanProcessor.process(vectorizePlanes: true)   ← flag, default OFF
        ▼
lib/vectorize/plane_fit.dart   fitPlanes(...)  →  PlaneFitResult
        │        seeds: detected planes first, dominant-normal histogram
        │        fallback (decision D1); WLS refinement; rule-based classing
        ▼
Scan.primitives  (in memory)  ──save──►  primitives.json  (versioned sidecar
        │                        beside the scan — never inside scan.json)
        │        {formatVersion, fittedMesh, voxelSizeMeters, pointCount,
        │         unclaimedPointCount, objects[]}   (lib/vectorize/persistence.dart)
        │        tolerance: missing/corrupt/unknown-or-newer formatVersion →
        │        "no objects", never throws; unknown enum names degrade
        ├─► Report Accuracy rows (Review tab AND PDF, same CaptureReport
        │   values): class · provisional/final · inliers · extent covered ·
        │   "fit residual (RMS mm)" as scanned, re-measured on the
        │   straightened mesh when the scan was straightened — honest
        │   wording, never "accuracy"
        ├─► DXF: one closed POLYLINE outline per object on layer
        │   STRUCTURAVECTOR_<CLASS> (GROUND/ROAD/WALL/SHEETPILE/UNCLASSIFIED)
        ├─► IFC 4x3: ground→IfcSlab(.FLOOR.), wall→IfcWall(.STANDARD.),
        │   sheet pile→IfcPile(.USERDEFINED., ObjectType 'Sheet pile' — the
        │   enum has no sheet-pile value), road→IfcRoad(.USERDEFINED. —
        │   IfcRoad exists in IFC4X3_ADD2 and RelatedElements accepts
        │   IfcProduct there), unclassified→IfcBuildingElementProxy
        │   (ObjectType 'Structura unclassified plane'); each object an
        │   IfcFacetedBrep slab of 0.02 m from its outline (validated with
        │   IfcOpenShell)
        └─► "Straighten walls" (owner decision D4: fitting IS straightening)
            snaps to these same fitted planes when the scan carries them
            (regularizeRoom's fittedObjects — converted internally to the
            ScanPlaneInfo shape: normal + outline as the polygon, centre =
            the outline's area centroid); the recorded detected planes drive
            the pass otherwise, unchanged. Which source drove a straighten
            is recorded in processMetricsJson (straightenedPlaneSource).
```

- Road is NEVER a geometry class (decision D2): the viewer's vector-object
  list offers "Tag as road" for ground/unclassified planes; the tag lives in
  the object's class, persists through the sidecar, and flows into the
  report and exports.
- `Scan` gains one field: `List<PrimitiveObject>? primitives`. The sidecar's
  header facts are re-derived at save time from the scan's own state
  (fittedMesh from the straighten record, voxel size from the diagnostics'
  capture setting, point counts from the mesh) — see
  lib/vectorize/persistence.dart.
- The review bundle carries `primitives.json` when the scan has fitted
  objects and lists the omission honestly when it does not.
- Every threshold is a named constant documented "unvalidated until
  device-tested" and logged in DECISIONS.md (D1, D2, D4 + the full
  PlaneFitOptions table).
- Planned export gating (owner decision, review 2026-12-13): DXF/IFC export
  defaults to firm planes; doubtful objects only on explicit request, on a
  separate DXF layer / IFC property. Today the standing is display-time only
  and doubtful objects enter every export (lib/vectorize/persistence.dart).

## Vectorize Phase 2 — live fit

The second vectorize phase: objects are fitted DURING the scan so the user
can judge while scanning whether more scanning is needed. It ran on Android
first and, since v0.14.0, on the iPhone too (`ios/Runner/
StructuraCapturePlugin.swift` reads the `liveVectorize` start argument and
emits the same `live*` keys). The iPhone live fit has run on a device — the
owner's Room_2 scan was captured with live fitting on (iPhone 15 Pro,
v0.15.5–v0.15.7 era); the overlays and the latest fixes remain separately
unverified on a phone. Default OFF
via `CapturePreset.liveVectorize` (the setup-sheet switch "Live object
fitting (experimental)", Room scans). Flag OFF (and every
event without the `live*` keys) is byte-identical to before.

```
native capture (Android or iPhone, liveVectorize: true in `start`)
        │  progress events ~1 Hz carry: liveSeq (monotonic),
        │  livePointCount + livePoints (float32 XYZ triples),
        │  livePlaneCount + livePlanes ({nx,ny,nz,cx,cy,cz})
        ▼
CaptureEvent (lib/capture/capture_channel.dart)   LiveSeqGate drops any
        │        event whose liveSeq is not greater than the last accepted
        ▼
lib/vectorize/live_fit.dart   fitLivePlanes(LiveFitInput)   — PURE DART,
        │        no Flutter imports; positions-only MeshData (no
        │        indices/normals); seeds: previous objects' planes FIRST
        │        (warm start: centre = normal·d), then the detected live
        │        planes (ARCore on Android, ARKit on iPhone) not already
        │        represented (±15° / ±0.30 m), capped at 8;
        │        malformed input → empty list, never throws
        │  lib/vectorize/live_fit_isolate.dart — the `compute` wrapper
        │        (the ONLY Flutter-importing file of the pair); the caller
        │        keeps at most ONE queued snapshot (drop, never queue)
        ▼
provisional objects (sourcePass: live)  ──discarded at finish──
        │        (the post-capture Phase 1 fit is authoritative)
        ├─► lib/vectorize/coverage_verdict.dart   verdict(objects, sectors,
        │   yaw, floor/ceiling coverage, preset) → keepScanning | enough +
        │   ONE sentence; rules per DECISIONS.md D5 (extent ≥ 0.6 AND
        │   confidence ≥ 0.4 ⇒ wall captured; floor + ceiling + ≥3 walls +
        │   every sector ≥ 0.3 ⇒ enough; directions named left/right/
        │   ahead/behind from the centroid bearing vs cameraYawDeg)
        ├─► HUD (lib/ui/capture_screen.dart): the verdict's reason IS the
        │   single guidance line while recording (priority: voxel-grid
        │   warning > verdict > coverage guidance, through the same
        │   GuidanceStabilizer hysteresis); Details lists the provisional
        │   objects ("N planes fitted live: G ground, W walls, U other")
        │   and the last fit's moment
        └─► the FIRST "enough" moment (elapsed seconds) is recorded into
            processMetricsJson (`liveVectorize`, `liveFitEnoughSeconds`)
            and surfaces as the report's Accuracy row "Live fit": "Live fit
            judged the scan complete after m:ss." — or the honest "Live fit
            never judged the scan complete." (Report tab AND PDF, same
            CaptureReport value). A continued checkpoint session resumes
            live fitting; the warm start and the enough-moment survive.
```

- The live stream REUSES the existing decimated snapshot path; the native
  side adds the `live*` keys to ordinary progress events when the flag was
  set at start, so there is no second channel and no second worker.
- Tests: `test/live_fit_test.dart` (warm start, live seeding, cap,
  malformed → empty, determinism), `test/coverage_verdict_test.dart` (every
  rule, the priority order, direction naming, the no-percentage/
  no-"accuracy" contract), `test/capture_live_vectorize_test.dart` (start
  wire contract, event decoding incl. malformed `livePoints`, stale-seq
  gate), plus the capture-screen HUD tests (flag on → verdict line + Details;
  flag off → nothing) and the setup-sheet switch tests.

## Vectorize Phase 3 — live overlay drawing + drift handling

The third vectorize phase: the Phase 2 provisional objects are DRAWN in the
capture view as translucent overlays (per-class colours, opacity following
confidence), on Android since this phase and on the iPhone since v0.14.0
(compiled; the iPhone overlays are not yet confirmed on a device), and drift
is handled
per the brief's accepted behaviours: detected + disclosed during the scan,
corrected at finish. Decision D3 (DECISIONS.md) records the shipped variant.
Flag OFF / older builds stay byte-identical: nothing is sent, nothing
changes.

```
Phase 2 worker output (lib/vectorize/live_fit.dart, immutable list)
        │  ONE payload per fit + one per staleness transition (dim changes)
        ▼
lib/vectorize/live_overlay.dart   buildLiveOverlay(objects, staleIds)
        │   — PURE DART: outlines concatenated per object in the scan world
        │   frame (Float32List XYZ), Int32List counts, Int32List classCodes
        │   (0 ground, 1 road, 2 wall, 3 sheetPile, 4 unclassifiedPlane,
        │   5 ceiling),
        │   alphas = the raw fit confidence, ×
        │   kLiveOverlayStaleAlphaFactor (0.35) when the object's id is in
        │   staleIds; the ONE global dimmer is the native renderer's
        │   LiveOverlayCodec.OVERLAY_ALPHA (0.45, FusionCore.kt), applied at
        │   draw time; non-provisional / <3-vertex / non-finite objects are
        │   skipped; empty payload = CLEAR the overlay; deterministic
        ▼
CaptureChannel.setLiveOverlay (method `setLiveOverlay` on
        │   `structura/capture`, lib/capture/capture_channel.dart) — a no-op
        │   in simulate mode; MissingPluginException (old builds) is
        │   silent, PlatformException (e.g. 'invalid-overlay') is logged
        │   ONCE per process then swallowed — the HUD never breaks
        ▼
native capture view renderer (the overlay drawing itself): Android's
        GLSurfaceView renderer, and the iPhone's AR view
```

Drift handling (all thresholds named constants in live_overlay.dart, logged
in DECISIONS.md D3, unvalidated until device-tested):

- Tracking lost (`trackingLost`, or ARKit's `limitedTracking`, from the
  typed event `state`): ALL live objects go stale — dimmed via
  `_overlayStaleIds`, Details shows "provisional — tracking lost,
  refitting". On return, the next snapshot re-fits WITHOUT the warm start
  (`_refitWithoutWarmStart`); staleness clears when that fit lands.
- Region change: an object whose inlierCount moved between consecutive fits
  by more than `kLiveOverlayUpdatedRelativeChange` (0.25, relative) is
  labelled "updated" in Details ("N of M updated since the last fit") —
  kept, not dimmed.
- Loop seam: a `loopClosed` event with driftMeters above
  `kLiveOverlayLoopSeamDriftMeters` (0.10 m) marks everything stale, forces
  one bounded clean re-fit, and shows the one-shot guidance line
  "Loop closed: the scan’s ends are X cm apart — objects near the seam are
  being refitted." (priority: voxel-grid warning > seam line > stabilized
  guidance). Detect + disclose only (D3): no live duplication check; the
  correction is the existing DeDrift path at finish. Closures at or below
  the threshold change nothing live.
- Finish: `ScanProcessor.process(..., vectorizePlanes: liveVectorize)` runs
  the authoritative post-capture fit; live objects are discarded; the
  report's Accuracy section carries `liveProvisionalSummary`
  ("Objects shown live during capture were provisional — the vector rows
  above are the final re-fit."), rendered by the Report tab AND the PDF.
- The overlay is cleared (empty payload) on finish, cancel, pause, error
  and dispose.

- Tests: `test/live_overlay_test.dart` (payload building: concatenation,
  class codes, alpha factors, skip rules, empty/clear, determinism,
  toChannelArgs keys, the updated-ids rule), `test/capture_live_overlay_test.dart`
  (overlay sent once per fit via the injectable sender; cleared on
  pause/finish/dispose; tracking loss → dim + Details note + clean re-fit;
  large seam → dim + line + clean re-fit; small seam → nothing; finish →
  overlay cleared and the post-capture fit persisted as the authoritative
  final objects), plus the Phase 3 report row in
  `test/capture_report_test.dart`.
