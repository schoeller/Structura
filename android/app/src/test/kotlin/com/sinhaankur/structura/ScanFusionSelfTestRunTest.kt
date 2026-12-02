package com.sinhaankur.structura

import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * End-to-end JVM run of the FULL staged fusion self-test ([ScanFusionSelfTest.run])
 * — the same code path the on-device diagnostics screen executes (Diagnostics →
 * Run fusion self test), ARCore-free by construction.
 *
 * Pins three things:
 *  1. the staged round trip (back-projection → fusion → extraction → pack →
 *     replay) COMPLETES and passes on ideal synthetic input;
 *  2. the reported RMS values are sane against the analytic ground truth
 *     (DEPTH16 quantization noise for back-projection; ≤ 2 voxels for the
 *     Surface-Nets mesh);
 *  3. the fused grid stays inside the documented [ScanFusionSelfTest.SELF_TEST_VOXEL_CAP]
 *     bound — the memory budget that keeps the self-test comfortably inside a
 *     typical 256 MB app heap (see the memory table at the top of
 *     ScanFusionSelfTest.kt; the on-device OOM this guards against is
 *     regression-tested here by running the test's real grid stages).
 */
class ScanFusionSelfTestRunTest {

    @Test
    fun fullSelfTestCompletesPassesWithSaneRmsAndBoundedGrid() {
        val report = ScanFusionSelfTest.run()

        assertTrue("self-test failed: ${report.toJson()}", report.passed)
        // Every stage must pass — no silently skipped stage.
        for (s in report.stages) {
            assertTrue("stage ${s.name} failed: ${s.detail}", s.pass)
        }
        // The typed-OOM guard must never fire on the JVM.
        assertTrue(
            "unexpected oom stage: ${report.stages.map { it.name }}",
            report.stages.none { it.name.startsWith("oom-") })

        // ── sane RMS against the analytic scene, independent of the gates ──
        val backProjection = report.stages.first { it.name == "back-projection" }
        // DEPTH16 millimetre rounding gives rms ≈ 0.29 mm; anything above
        // half a millimetre means the intrinsics/pose maths regressed.
        assertTrue(
            "back-projection rms ${backProjection.rmsMm} mm > 0.5 mm",
            backProjection.rmsMm in 0.0..0.5)
        val fusion = report.stages.first { it.name == "fusion-integration" }
        assertTrue(
            "fusion-integration rms ${fusion.rmsMm} mm > 8 mm",
            fusion.rmsMm in 0.0..8.0)
        val mesh = report.stages.first { it.name == "mesh-extraction" }
        assertTrue(
            "mesh-extraction rms ${mesh.rmsMm} mm > 2 voxels (${2 * report.voxelMm} mm)",
            mesh.rmsMm in 0.0..(2.0 * report.voxelMm))

        // ── documented grid bound (the OOM guard) ────────────────────────────
        assertTrue(
            "fused ${report.voxels} voxels, above the documented cap " +
                ScanFusionSelfTest.SELF_TEST_VOXEL_CAP,
            report.voxels in 501..ScanFusionSelfTest.SELF_TEST_VOXEL_CAP)
        assertTrue("no mesh extracted", report.vertices > 0 && report.triangles > 0)
    }
}
