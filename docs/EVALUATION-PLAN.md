# Real-room evaluation plan — Pixel 7a (ARCore Depth, depth-from-motion)

Status: **correctness/replay primitives verified locally; R0 device smoke and
real-room measurements requested.** Current gates: 74 JVM + 104 Flutter tests,
native fixture repeatability/drift, and Android release build pass. Synthetic
passes prove ideal-input correctness only. Diagnostics currently provide
replay counts, timings and digests; the reference/metric calculations below
still need implementation. Defaults stay unchanged until measurements justify
them. **No quality verdict — good or bad — may be quoted before real recordings
exist.**

## 1. R0 smoke gate, then recordings (opt-in "Record frames" on)

Before the scene matrix, record one short Pixel 7a session with confidence and
YUV present. Require nonzero recorded frames, no append/close failures, a valid
recording link, `pool.inFlight == 0` after finish/cancel, strict replay success,
and matching live/replay mesh and cloud digests through production finish. If
R0 fails, stop and fix acquisition/finalization before judging scene quality.


Record on the Pixel 7a, one folder per capture (the app names and stores them
under `recordings/<session>/`); keep the raw `.str1` + `.meta.json` pairs:

| # | Capture | Purpose |
|---|---------|---------|
| R1 | Stationary asymmetric coloured target (two vertically separated colours) | colour-mapping contract (depth→CPU Y direction), per-frame plane residual |
| R2 | Textured known-size box (measured W×H×D) | known-span error, completeness |
| R3 | Flat textured wall, slow pan | fused wall RMS/p95/thickness |
| R4 | Blank wall, slow pan | confidence/incidence behaviour on featureless surfaces |
| R5 | Measured room corner with two known distances | right-angle + span error |
| R6 | 5 s / 30 s / 120 s stationary wall | stationary depth repeatability, pose drift vs time |
| R7 | Slow vs fast motion, same path | motion-sensitivity of confidence + drops |
| R8 | Partial orbit, then full orbit of the box | boundary behaviour, loop seam without de-drift |

## 2. Ablation matrix (run per recording via Diagnostics → Recordings)

- **A. RAY_BAND baseline** — shipped integration, as recorded.
- **B. true VOXEL_CENTER** — projective integration (override
  `integrationMode`).
- **C. filtering ablations** — `minConfidence` 0/128/200;
  `incidenceEnabled` off/on; `edgePolicy` KEEP vs DROP.
- **D. depth range** — room 0.2–12 m vs conservative ≈0.5–5 m.
- **E. cleanup, one stage at a time** — raw → weld → islands → decimate
  (from the saved raw artifacts + process metrics).

Rule: a variant ships only if it measurably improves accuracy/completeness;
otherwise the simpler baseline stays and the result is recorded here.

## 3. Metrics to report

- raw single-frame plane residual/thickness (R1/R3, before fusion);
- stationary depth repeatability (R6) and camera-pose drift;
- fused wall RMS, p95, thickness (R3/R4);
- known-span error and right-angle error (R2/R5);
- per-region completeness, connected components, boundary/non-manifold counts;
- raw→weld→islands→decimate stage deltas (process metrics are persisted in
  `scan.json`);
- mesh/cloud/measurement/export consistency (all four derive from the same
  processed mesh; cloud = mesh vertices);
- acquired/fresh/submitted/integrated/dropped/failed counts, queue and
  recording latency, cap hits, extraction time, peak memory (finish
  diagnostics + counters);
- capture throughput (same finish diagnostics + live HUD): the ARCore
  `cameraConfig` actually applied (camera id, facing, CPU image size, GPU
  texture size, depth usage, fps range) and per-frame EMAs for `acquireMs`
  (ARCore image acquisition, GL thread), `copyMs` (plane copies, GL thread),
  `recordMs` (recording append, worker), `integrateMsLast`, and
  `depthIntervalMsAvg/Max` — the interval between genuinely fresh depth
  timestamps, i.e. the device's real depth update rate.

### 3.1 R0b — capture throughput (why scanning needs slow movement)

Run two short Pixel 7a captures of the same wall, one with frame recording on
and one off, moving at a normal walking pace, and compare:

| Reading | Interpretation |
|--------|----------------|
| `depthIntervalMsAvg` large (e.g. ≥ 100 ms) | ARCore delivers depth rarely on this device; slow movement is a depth-from-motion limit, not our processing |
| `acquireMs + copyMs` approaching `depthIntervalMsAvg` | the GL thread is the bottleneck (CPU image size is the lever) |
| `recordMs` large, `droppedQueueFull` > 0 only when recording | the recording disk write starves fusion |
| `droppedQueueFull` > 0 in both runs, `integrateMsLast` large | fusion is the bottleneck (compute ladder, not camera) |

The HUD shows the same numbers live (`depth every N ms · acquire · copy · fuse
· record`). `640×480` is the CPU image size, not the depth resolution; the
depth image size is reported separately in the same diagnostics.

## 4. Decision record

| Setting | Default today | Evidence needed to change |
|---------|---------------|---------------------------|
| camera config | largest CPU image among depth-capable (`REQUIRE_AND_USE`) configs | R0b on the Pixel 7a showing a different supported config gives equal or better wall RMS/completeness at higher sustained integration rate |
| integrationMode | RAY_BAND | B beating A on wall RMS + completeness across R3–R5 |
| depth range | 0.2–12 m (room) | D variant reducing residuals without losing completeness |
| minConfidence | 128 | C sweep showing a better accuracy/completeness trade |
| incidence | on, cos ≥ 0.15 | C sweep |
| edge policy | KEEP @ weight 0.5 | C sweep vs DROP |
| auto de-drift | OFF | measured registration improvement on R8's loop seam |
| voxel presets | 30 mm room / 5 mm object | span-error + completeness across R2/R5 |

## 5. Environment

- Device: Pixel 7a, ARCore Depth (depth-from-motion; no ToF).
- Replay: Diagnostics → Frame recordings (streaming, memory bounded by grid +
  one frame), STR1 frames carry depth + confidence + YUV + per-frame CRC.
- Fresh-process/ART comparison: install the signed release and replay the
  same recordings on-device; digests must match the JVM replay.
