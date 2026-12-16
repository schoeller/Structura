# Compute acceleration — NPU feasibility review

*2026-12-01 · device reference: Pixel 7a (Tensor G2) · review trigger: "can the
NPU do the math?"*

## Verdict

**Not implemented at app level, and not feasible in a useful way for the
current math.** The workloads are the wrong shape for an NPU; the platform
access path doesn't fit; and the heaviest math in the system is already
accelerated inside ARCore. The NPU's natural entry point is the future
on-device element recognition (ROADMAP §6.5), which is a genuine neural
workload. For the fusion/meshing math, the feasible acceleration ladder is
GPU compute shaders first, data-layout + NEON second.

Verified 2026-12-01: no TFLite / NNAPI / LiteRT / EdgeTPU / MediaPipe /
Vulkan / compute-shader / NEON usage anywhere in the repo; the only native
dependency is `com.google.ar:core:1.57.0`.

## What the hot math actually is

| Workload | Where | Shape |
|---|---|---|
| TSDF fusion (`ScanFusion.process`) | Kotlin worker | per-pixel ray march; **sparse `HashMap<Long, Voxel>`** (hard cap 1.5 M voxels); data-dependent branches (confidence gate, grazing-angle drops, depth-edge checks) |
| Surface-Nets extraction (`extract`) | Kotlin, at `finish()` | branchy meshing over sparse voxels; the multi-second step |
| Weld / islands / decimate / normals | Dart isolate | union-find, spatial hashing, clustering — branchy, irregular |
| Rendering, camera background, depth copy | GL shaders | already GPU |

## Why the NPU doesn't fit

1. **Workload shape.** NPUs execute dense, fixed-shape neural graphs with
   regular memory access. The fusion/meshing math is scalar float arithmetic
   with sparse dynamic indexing and data-dependent branches — no matmul/conv
   structure to feed it.
2. **Access path.** The Tensor G2 NPU (Edge TPU) is not directly programmable;
   apps reach it only through LiteRT/TFLite delegates running an actual model.
   You cannot hand it "integrate these voxels".
3. **Platform drift.** NNAPI is deprecated (Android 15+); the supported route
   is LiteRT with vendor delegates — which again means "run a neural net".
4. **Transfer economics.** Per-frame fusion for 320×240 depth (stride-2,
   ~19 k pixels, ~8 band samples each) is small; host↔NPU IPC and model
   overhead would likely exceed the compute itself. The worker drops frames
   only when ≥ 2 behind — the CPU path broadly keeps up.
5. **Already accelerated where it matters most.** Depth-from-motion estimation
   and plane detection run inside ARCore on Google's optimized silicon; the
   app consumes their output. Cleanup runs on a background isolate.

## Feasible acceleration ladder (in order, if measurements demand it)

0. **Measure first.** Per-frame fusion time (`ScanFusion.avgFrameMs` /
   `maxFrameMs`, surfaced through the progress events as `frameMsAvg` /
   `frameMsMax`) and extraction time (`lastExtractMs`, logged at finish).
   Frame budget is ~33 ms; the fusion worker drops frames when it falls ≥ 2
   behind. Act only if `avgFrameMs` approaches budget on slow devices.
1. **Dense/SoA voxel store + NEON.** Replace the `HashMap<Long, Voxel>` with
   a staged dense grid so the inner loops vectorize; moderate effort, no
   platform risk, helps fusion *and* extraction.
2. **GPU compute shaders for TSDF integration** (the existing EGL context in
   `ArDepthRenderer`): the canonical KinectFusion-style design — per-pixel
   integrate pass into a dense 3D texture, extraction readback. Big win, big
   rewrite (grid leaves the CPU), only on measured need.
3. **LiteRT on the Tensor NPU — for §6.5 only.** The pipe/beam/column
   detector is a genuine NN inference and the right home for the Edge TPU.
4. Non-options: RenderScript (removed from Android), direct NPU programming
   (not permitted), CUDA-like runtimes (no).

## Decision procedure

- Re-check `frameMsAvg` from capture events on the slowest supported device.
- If `frameMsAvg` stays under ~20 ms: do nothing.
- If it creeps toward budget: step 1 (SoA + NEON), re-measure.
- Only if still short: step 2 (GPU compute), keeping the CPU path as fallback
  for devices where the GPU is busy with rendering.

## GPU review — 2026-12-05

*Can the graphics processor speed Structura up? Code read plus desktop
measurements; no new phone run. Numbers are marked **[phone]** (Pixel 7a
review bundles, app 0.11/0.12, VOXEL_CENTER integration, not the RAY_BAND
default), **[desktop]** (JVM or Flutter test VM on an Intel Core Ultra 7 265H) or
**[estimate]**.*

### Where the time goes

| Stage | Kind of work | Cost | Share of the 33 ms frame budget |
|---|---|---|---|
| Acquire depth, confidence and camera image (GL thread) | ARCore calls | 0.28–1.08 ms [phone] | 1–3 % |
| Copy 773 KB per frame (camera image 614 KB, 79 %; depth 29 KB; confidence 14 KB; colour map 115 KB) | memory copy | 0.10–0.21 ms [phone] | under 1 % |
| Depth to points, gates, colour lookup, voxel update (worker) | arithmetic over 3,600 pixels × up to 8 samples, in a boxed hash map | 1.3–1.7 ms for the last frame of two scans, 32 ms on the third [phone]; median 0.5–0.9 ms [desktop, recordings replayed] | 0.2–0.7 %: fresh depth arrives 4–12 times a second [phone] |
| Recording one frame (worker) | serialise, CRC, write | 13–15 ms per frame before D10 [phone]; 4 ms median without the per-frame sync [desktop] | [estimate] under 1 % now |
| Live surface snapshot, every 30 fused frames (worker) | hash lookups, two passes | median 10–37 ms, max 65 ms [desktop] | [estimate] 0.3–1.5 % |
| Surface Nets at checkpoint and finish | branchy passes over the sparse voxels | 0.65 s, 0.81 s, 2.54 s for 84 k, 112 k, 212 k voxels [phone]; 0.14–0.23 s [desktop] | once per scan; delays the result, not the camera |
| Encode (STM1/STC1, SHA-256), transfer 1.2–2.8 MB, Dart decode | byte passes and copies | 0.5–3 ms per stage [desktop]; transfer [estimate] a few ms | once |
| Clean-up in an isolate; plane fit | union-find; region growing | 0.16–0.23 s; 0.20–0.41 s [desktop, the three saved meshes] | once; the longest Dart step |
| Live fit about once a second (isolate); aim preview | region growing over up to 20 k points; one linear pass | 18–41 ms per fit on the two real fixtures (4.8 k and 5.6 k points); 0.6 ms [desktop] | off the UI thread; the "under 2 ms" in D15 was not reproduced |
| 3D view, CPU work per paint at 1200² | sort 30 %, recording the draw call 20 %, shade and fill 14 %, projection under 2 % | 21.6 ms at 60 k triangles, 80.9 ms at 200 k [desktop]; 9–27 ms for the three saved meshes | viewer only |

`flutter test test/mesh_render_bench_test.dart` printed on this desktop (paint
recording only, no rasterising): 60 k triangles 103.9 ms with per-triangle
paths, 19.1 ms batched (5.4×), wire 20.5 ms; 200 k triangles 368.2 ms, 73.1 ms
(5.0×), wire 61.4 ms.

iPhone: nothing measured; the app has never run there. From the code
[estimate]: the mesh copy is a per-vertex strided copy plus one block copy on
the main thread (memory copies); colouring at finish makes one pinhole
projection per vertex and per stored view, up to 144 since v0.15.13 (plain
arithmetic; v0.15.12 made one ARKit `projectPoint` call each, up to 24); every
0.35 m of travel copies a 640-wide colour grid and the depth map, about
0.66 MB, on the main thread.

Findings on the way:

- The context is requested as OpenGL ES **2** (`ArDepthView.kt`), not 3.1.
  Compute shaders need a version-3 context, untested here.
- Timing counters store hundredths of a millisecond, so `recordMsAvg`
  1341–1494 means 13–15 ms per frame and "about 1.5 s per frame" in D10 is
  probably a misreading. No stage measured here explains the Base scan's
  675 ms average queue latency [phone].
- Painting a smaller mesh after a larger one in the 3D view threw
  `RangeError`: `_sortedOrder` in `lib/ui/mesh_render.dart` sorted the whole
  reused buffer, stale indices included. Reproduced with 80 k then 20 k
  triangles [desktop]. Fixed on the review-fixes branch: only the live prefix
  is sorted now, pinned by a test in `test/mesh_render_bench_test.dart`.

### Options

| Option | What moves, and how | Expected saving | Cost and risks | Verdict |
|---|---|---|---|---|
| Depth to points and voxel update on the GPU (fragment or compute pass; the camera image is already a texture there) | all per-frame arithmetic | at most 1.3–1.7 ms per fresh-depth frame [phone], under 1 % of the budget | the GPU already runs ARCore tracking and the 1080p background; parallel sums break the byte-identical live and replay digests; replay and JVM tests cannot run a GPU path | Do not do |
| Voxel grid kept in a GPU texture, read back at checkpoint | grid storage and update | as above, plus a read-back stall per checkpoint | the corridor bounds hold about 28 million voxels, roughly 0.5 GB [estimate], so it needs block paging; fusion, extraction, recording and replay all change | Do not do |
| Surface Nets on the GPU | extraction at finish | up to 0.65–2.5 s per finish [phone] | only on top of the previous row; one step per scan, off the UI thread | Do not do |
| Live snapshot decimation on the GPU | the snapshot pass | 10–37 ms once a second [desktop] | hash lookups in the CPU grid; caching the surface set is cheaper | Do not do |
| 3D view: GPU vertex transform and a depth buffer instead of sorting | the painter's sort | about 6 ms at 60 k and 25 ms at 200 k triangles per paint [desktop] | Flutter's canvas has no depth buffer, so this needs a native view on both platforms and loses `RepaintBoundary` → `toImage`; a faster CPU sort comes first | Do not do |
| Colour sampling at finish (iPhone, Metal) | per-vertex projection and texture sampling | unknown, never measured | one matrix multiply per keyframe replaces the per-vertex `projectPoint` call first | Do after measurements on an iPhone |
| iPhone mesh copy | vertex and face copies | a few ms at most [estimate] | memory copies; one block copy where the stride allows is cheaper | Do not do |

### Measure on the Pixel 7a before any GPU work

1. Per-frame worker timings with the v0.14 defaults and recording on:
   `frameMsAvg`, `frameMsMax`, `acquireMs`, `copyMs`, `recordMs`, queue
   latency, dropped frames, and the cause of the Base scan's 675 ms queue
   latency.
2. The finish delay: `extractMsLast` against voxel count at checkpoint and
   finish, and the time from Finish to the result on screen.
3. The live path per second of scanning: snapshot time, live-fit time on the
   phone, frame drops while it runs, and the GL thread's spare frame time.

### Recommended order

Run the three measurements. After that, if the numbers call for it, come
CPU steps that need no new technology: a cached surface set for the snapshot,
a faster sort in the viewer, a matrix multiply for iPhone colour. Scan-engine maths stays on the CPU unless a phone
measurement shows a need, as the 2026-12-01 review concluded.
