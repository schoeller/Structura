# Scanning-process quality review — findings and verdict

Date: 2026-11-30. Context: three successive build iterations scanned a
40×20 cm pumpkin and a room corner on a Pixel 7a (ARCore Depth, software
depth-from-motion; no ToF/LiDAR). All three results were judged unusable.

## 1. What the pipeline actually does today

```
ARCore Depth API (full → raw after Tier 1) + confidence image
  → per-pixel back-projection through camera intrinsics
  → TSDF voxel grid (3 cm / 5 mm presets), confidence-gated,
    normal-angle-weighted, weighted SDF averaging
  → Surface-Nets extraction at finish()
  → ScanProcessor cleanup → viewer/export
```

## 2. Measured quality (calibration harness, synthetic 40 cm cube, 8 orbits)

- **RMS 5.2 mm** — equal to the 5 mm voxel quantization floor
- **Mean 4.8 mm, p95 7.5 mm**
- **Completeness@1cm 70.6%** — gaps concentrate at cube edges/corners, where
  cells with unobserved corners are skipped (honest boundaries)
- Harness: `tool/calibration/main.dart --selftest` (validated end-to-end: the
  renderer/replica Z-depth mismatch and grid-key collisions were found and
  fixed by it)

**Interpretation (revised by the 2026-12 correctness milestone):** the
synthetic harness proves the extraction maths reach their information limit
**on ideal input only**. It does NOT prove that real ARCore input is the
remaining problem — and a synthetic pass must never be quoted that way. The
milestone found real pipeline defects the symmetric self-consistency test
could not see (a vertically mirrored back-projection convention, TSDF
averaging that never converged at the weight cap, Surface Nets stitching
interior sheets, buffer reuse that let a delayed worker read overwritten
frames, TSDF-band clouds exported as the "surface"). Those were fixed and are
now pinned by JVM + Dart contract tests (see the milestone report).
Real-input quality is measured with opt-in STR1 frame recordings replayed
through the production pipeline, plus a known-size textured box and a
measured room corner; that on-device evaluation is the next step and its
absence is an explicit open limitation, not a verdict about the hardware.

## 3. Why on-device results still fail the bar

Verified evidence, not opinion:

1. **ARCore Depth is occlusion-grade, not scanner-grade.** Google: best
   accuracy 0.5–5 m; imprecise on featureless surfaces. It exists for
   realism/hit-testing.
2. **Independent 2026 study**: on ARCore, enabling depth did **not** reduce
   anchor drift in any of twelve tested conditions; depth delivery is gated by
   scene texture; post-excursion anchor errors reached 0.16–1.19 m.
3. **dot3d's own product tiers**: Pro requires **LiDAR iPhone/iPad Pro**; the
   Android tier requires external **RealSense** cameras. No shipping product
   achieves metrology from ARCore depth-from-motion alone.

**On a smooth, curved, feature-limited object (pumpkin), depth-from-motion
produces exactly the noise our fusion receives.** Tier-1 gating and weighting
remove the worst of it, but cannot manufacture information the sensor never
captured. Three scan iterations confirm the ceiling.

## 4. Verdict

- The **fusion/extract pipeline was validated** at its quantization floor by
  that harness **on synthetic input** — that statement covers ideal-input
  correctness ONLY (see the revised interpretation above): it does not
  establish real-capture accuracy, and real recordings are still required
  (`docs/EVALUATION-PLAN.md`). It is retained as an explicitly
  **"approximate mesh"** mode.
- **Precision scanning on this hardware is not achievable by further tuning.**
- The app's viable, ARCore-aligned future is the **recognition +
  registration** architecture (see `structura-precision-architecture.md` in
  the plan directory): planes for structural geometry, Scene Semantics +
  Streetscape Geometry outdoors (opt-in), markers/known distances for scale,
  on-device detection for element recognition, and the calibration harness
  scoring everything against public ground truth.

## 5. Signed builds (uninstall note)

CI now signs every APK with a **stable CI key** (repo secret), so from the
next build onward, installs **update in place**. One final uninstall of the
old debug-signed build is required to switch signatures; after that, no more
uninstalls.
