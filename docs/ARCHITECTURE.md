# Structura — Architecture

One Flutter app, two native capture plugins. Everything after capture is shared
Dart so iOS and Android behave identically.

## Data flow

```
                 ┌──────────────────────────────────────────────┐
   depth sensor  │  NATIVE plugin  (per platform)               │
   ────────────► │  iOS:    ARKit ARMeshAnchor + sceneDepth      │
                 │  Android: ARCore Depth API (16-bit depth)     │
                 │  → fuse frames → mesh + point cloud           │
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
                 │  Exporters       (OBJ/glTF/GLB/PLY/STL)       │
                 │  ExportService   (share sheet + save Photos)  │
                 │  USDZ ─── MethodChannel "structura/export" ──►│ native USDZ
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

### Android capture pipeline (shipped, v0.1.2)

The capture screen embeds `structura/ar_view` — a `GLSurfaceView` platform
view (hybrid composition; SurfaceView-class views need it) whose renderer owns
**all** ARCore session calls on the GL thread (channel calls hand off via
volatile flags; `finish` synchronizes on a latch):

1. **Camera background** — ARCore camera texture drawn full-screen
   (`transformCoordinates2d` keeps UVs display-correct).
2. **Depth acquisition** (every 2nd frame) — `acquireDepthImage16Bits()` is
   copied (plane buffers hold `rowStride*(h-1)+pixelStride*w` bytes — clamp!)
   together with the CPU camera image (`YUV_420_888` planes) and handed to
   `ScanFusion` on a worker thread. Frames are dropped when the worker is
   behind — real-time coverage beats completeness.
3. **Fusion** — each valid pixel is back-projected through the camera
   intrinsics (scaled to the depth image) and the camera pose into world
   space, then voxel-hashed (default 3 cm). First-write-wins per voxel; the
   colour comes from projecting the point back into the camera image and
   converting YUV→RGB. v1 has no TSDF weighting yet.
4. **Preview** — the renderer draws the fused coloured cloud in a bottom-left
   inset with an auto-orbit camera, so scan coverage is directly visible.
5. **Progress + status** — `ScanFusion` reports coverage/vertex counts over
   the events channel; the renderer publishes state transitions (session
   starting / tracking / depth acquired / failures) that the capture HUD
   displays verbatim. Exceptions on the GL thread are contained (they would
   otherwise kill the process).

`finish()` packs the fused cloud (positions + RGBA) into an **STC1** blob plus
an **empty STM1** mesh — triangulation (marching cubes over the voxel grid) is
the next capture milestone. `ScanProcessor` passes empty meshes through
untouched, and the viewer renders the cloud in points mode with real colours.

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
[colors pCount·4 u8] | [confidence pCount f32]`. flags bit0 = colors, bit1 = conf.

## Storage + georeferencing (`lib/storage/scan_store.dart`)

Finished scans **auto-save** (simulated scans don't) to one directory per scan
under `<documents>/scans/<id>/`:

```
scan.json    metadata v1: id, name, createdAt, quality, counts, bbox, geo?
mesh.stm1    MeshCodec.encodeMesh — same codec as the capture channel
cloud.stc1   MeshCodec.encodeCloud — positions + RGBA colours
thumb.png    renderScanToPng at save time (best effort)
scan.geojson sidecar for geotagged scans (RFC 7946 point, lon/lat/alt order)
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

## Processing (`lib/mesh/scan_processor.dart` + `optimize.dart`)

**`ScanProcessor` is the stage that turns a RAW capture into a usable scan** — the
piece that was missing when the app "took something but didn't know what to
process." Capture used to hand the dense, noisy, seam-duplicated ARKit/ARCore mesh
straight to the viewer. Now:

- `capture_screen._finish()` calls **`ScanProcessor.process(rawScan)`** right after
  the native fuse, before the viewer ever mounts.
- The viewer's manual "Optimize" button calls **`ScanProcessor.reclean(mesh)`** —
  the same code path, so behaviour can't drift between the two entry points.

`ScanProcessor` **runs off the UI thread** via `compute()` (a background isolate),
so a 500k-triangle scan never janks, and it **chooses parameters from the capture
quality** (LiDAR welds tight + keeps detail; depth-from-motion welds loose + culls
harder). It reports `ProcessStage` progress for the capture spinner. Covered by
`test/scan_processor_test.dart` (welds seams, drops speckle, unit normals,
in-range indices, budget, metadata preserved).

`MeshOptimizer` (`optimize.dart`) holds the pure ops the processor runs, in order:

1. **weld** — spatial-hash merge of near-duplicate verts (chunk seams). 1–4mm.
2. **removeSmallIslands** — union-find; drop components under N triangles (noise).
3. **decimate** — vertex-clustering to a triangle budget. Fast + robust on
   non-manifold scan meshes (QEM is a later hero-export option).
4. **recomputeNormals** — area-weighted smooth normals.

The ops are pure + isolate-safe (no Flutter deps); `ScanProcessor` is the only
thing that should call them, and it does so on the isolate.

### Vertex color + point cloud (native side)

`finish()` in the iOS plugin now also gives the processor the data it's designed
for: it **samples per-vertex colors** by projecting each mesh vertex into the
captured camera image (`ColorSampler`, BT.601 YCbCr→RGB), and **fuses a colored,
confidence-weighted point cloud** from `sceneDepth` (unproject depth pixels →
world). So STM1 now carries colors (flags bit1) and STC1 is populated — the
confidence heatmap view and point-cloud export finally have real data.

## 3D viewport (`lib/ui/mesh_view.dart` + `camera_math.dart`)

A **software renderer** — deliberately no GL plugin / platform texture, so it runs
identically on iOS, Android, and the simulator, and an off-screen render for
"Save to Photos" is free (`ui.PictureRecorder → toImage`).

- Projects verts through an orbit camera, **depth-sorts triangles** (painter's
  algorithm), back-face culls in screen space, shades with a headlight lambert.
- Modes: **solid · wireframe · points · confidence**. Above 60k triangles it
  auto-drops to points so the UI stays smooth (the export is unaffected).
- **Framing** fits the model's bounding sphere to the FOV (`CameraMath.fitDistance`
  uses `radius / tan(fov/2)`), so any scan is framed regardless of size; `distance`
  is a zoom factor around that fit.
- Camera math is factored into `camera_math.dart` and unit-tested
  (`test/camera_math_test.dart`) — the perspective matrix's w/z term placement is
  load-bearing (swapping them blows the projection up ~16×), so it's pinned.

`renderScanToPng(scan)` runs the same painter with a fixed 3/4 camera → PNG bytes
for `ExportService.saveRenderToPhotos`.

## Export (`lib/export/`)

- `exporters.dart` — OBJ (+ vertex colors), binary STL, binary PLY (mesh + cloud).
- `gltf_exporter.dart` — glTF 2.0 JSON + a packed GLB (POSITION/NORMAL/COLOR_0).
- `export_service.dart` — format → temp file → **share sheet** (`share_plus`) or
  **Photos** (`gal`, image renders only). USDZ round-trips to the native plugin.

## Native wiring checklist (post-scaffold)

- iOS: register `StructuraCapturePlugin` in `AppDelegate`; add the AR camera
  platform view; implement the USDZ exporter via Model I/O (`MDLAsset`).
- Android: register `StructuraCapturePlugin` from `MainActivity`; add the GLSurface
  render loop that acquires depth + fuses; USDZ via a bundled converter.
