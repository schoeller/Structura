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
