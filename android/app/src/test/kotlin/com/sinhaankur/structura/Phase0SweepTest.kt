package com.sinhaankur.structura

import org.junit.Test
import java.io.File
import java.util.Locale

/**
 * PHASE 0 — the replay sweep (plan section 6, D-7): 3 takes × voxel size
 * {0.01, 0.02} × confidence variant {gate off, SOFT} = 12 replays of the
 * recorded corridor/base/ceiling takes, read IN PLACE (never copied), each
 * with pixel step 1, incidence off (switch AND cosine floor), voxelCap
 * 12,000,000 through the replay override (the voxel count is the true
 * count), poseCorrection false; every other setting as the file's settings
 * block holds it.
 *
 * Returns at once unless STRUCTURA_SWEEP_DIR is set (the directory holding
 * the three take folders). Writes phase0.json and phase0.md to
 * STRUCTURA_SWEEP_OUT (default: the module build directory
 * `android/app/build/structura-sweep` — F-7: the table belongs to the
 * build, never next to the recordings). Optional cell filters for a
 * partial run: STRUCTURA_SWEEP_TAKES (comma list, default all three) and
 * STRUCTURA_SWEEP_CELLS (comma list of `take:voxel:variant`, default all).
 *
 * Per cell the table records: the engine's effective settings JSON, frames
 * integrated, voxels, whether the count reaches today's cap (1,500,000) and
 * the sweep cap (12,000,000), observations, valid depth pixels, the share
 * observations/validDepthPixels (DEFINITIONS differ — see below), wall
 * seconds, ms/frame, heap in use after `System.gc()`, mesh vertices, cloud
 * points.
 *
 * "SOFT" in the table head: under [ConfidenceMode.SOFT] the HARD cutoff is
 * REPLACED by weighting — no pixel is rejected for confidence; every
 * observation's weight is scaled by max(softFloor, (c/255)^exponent)
 * (FusionCore integrate path). "gate off" is HARD mode with minimum
 * confidence 0. The soft parameters are the class defaults (exponent 1.0,
 * floor 0.05): NO preset carries SOFT parameters — `CaptureSettings.forMode`
 * sets none — so every SOFT cell ran with those defaults.
 *
 * Fused share: `observations` counts VOXEL-level updates applied (new +
 * refined, [IntegrationStats]); `validDepthPixels` counts per-pixel
 * observations that passed the gates ([DepthStats]). One pixel ray can hit
 * SEVERAL band voxels, so observations ≥ pixels is expected; both numbers
 * are recorded and the share uses observations/validDepthPixels as the
 * brief specifies.
 *
 * Every number below is MEASURED on this workstation's JVM replay —
 * NOT MEASURED on a phone.
 */
class Phase0SweepTest {

    private val takes = listOf("1_Corridor", "2_Base", "3_Ceiling")
    private val voxelSizes = floatArrayOf(0.01f, 0.02f)
    private val variants = listOf("gate-off", "soft")
    private val sweepCap = 12_000_000
    private val todayCap = 1_500_000

    @Test
    fun phase0Sweep() {
        val sweepDir = System.getenv("STRUCTURA_SWEEP_DIR") ?: return
        // F-7: the sweep's table belongs to the BUILD, never next to the
        // recordings — the default is the module's build directory
        // (android/app/build/structura-sweep; the Gradle test worker's
        // working directory is the module dir android/app).
        val outDir = File(System.getenv("STRUCTURA_SWEEP_OUT") ?: "build/structura-sweep")
        outDir.mkdirs()
        val takesFilter = System.getenv("STRUCTURA_SWEEP_TAKES")?.split(',')?.map { it.trim() }
        val cellsFilter = System.getenv("STRUCTURA_SWEEP_CELLS")?.split(',')?.map { it.trim() }

        val rows = StringBuilder()
        val json = StringBuilder("[")
        var firstRow = true
        for (take in takes) {
            if (takesFilter != null && take !in takesFilter) continue
            val path = File(sweepDir, "$take/frames.str1")
            if (!path.exists()) {
                rows.append("| $take | — | — | MISSING: ${path.absolutePath} |\n")
                // F-7: the JSON says so too — a reader of phase0.json ALONE
                // must see that this run produced no data for the take.
                if (!firstRow) json.append(',')
                firstRow = false
                json.append("{\"take\":\"$take\",\"status\":\"missing\"}")
                continue
            }
            for (voxel in voxelSizes) {
                for (variant in variants) {
                    val cell = "$take:${"%.2f".format(Locale.US, voxel)}:$variant"
                    if (cellsFilter != null && cell !in cellsFilter) continue

                    // Heap BEFORE the replay is not what the table wants:
                    // measure AFTER the replay + System.gc() (the brief).
                    val started = System.nanoTime()
                    val outcome = RecordingReader.open(path.absolutePath).use { src ->
                        val file = src.settings
                        // The soft parameters come from the preset's fields —
                        // forMode sets none, so the class defaults (exponent
                        // 1.0, floor 0.05) apply; a label outside the three
                        // presets falls back to the file's own recorded
                        // soft values.
                        val preset = try {
                            CaptureSettings.forMode(file.modeLabel)
                        } catch (_: IllegalArgumentException) {
                            file
                        }
                        val soft = variant == "soft"
                        val overrides = ReplayOverrides(
                            voxelSizeMeters = voxel,
                            depthStepPixels = 1,
                            incidenceEnabled = false,
                            minIncidenceCos = 0f,
                            voxelCap = sweepCap,
                            poseCorrection = false,
                            minConfidence = 0,
                            confidenceMode = if (soft) ConfidenceMode.SOFT
                            else ConfidenceMode.HARD,
                            confidenceSoftExponent = if (soft) preset.confidenceSoftExponent else null,
                            confidenceSoftFloor = if (soft) preset.confidenceSoftFloor else null,
                        )
                        FusionReplay.replaySequential(src, overrides)
                    }
                    val wallS = (System.nanoTime() - started) / 1e9
                    System.gc()
                    val heapBytes = Runtime.getRuntime().totalMemory() -
                        Runtime.getRuntime().freeMemory()

                    val r = outcome
                    val fr = r.result
                    val voxels = r.voxels
                    val share = if (r.validDepthPixels > 0)
                        r.observations.toDouble() / r.validDepthPixels else 0.0
                    val msPerFrame = if (r.frames > 0) wallS * 1000 / r.frames else 0.0
                    rows.append(
                        "| $take | ${"%.2f".format(Locale.US, voxel)} | $variant | " +
                            "${r.integrated}/${r.frames} | $voxels | " +
                            "${if (voxels >= todayCap) "YES" else "no"} | " +
                            "${if (voxels >= sweepCap) "YES" else "no"} | " +
                            "${r.observations} | ${r.validDepthPixels} | " +
                            "${"%.2f".format(Locale.US, share)} | " +
                            "${"%.1f".format(Locale.US, wallS)} | " +
                            "${"%.1f".format(Locale.US, msPerFrame)} | " +
                            "${heapBytes / (1024 * 1024)} | " +
                            "${fr?.vertexCount ?: 0} | ${fr?.cloudCount ?: 0} | " +
                            "${r.failureCode ?: "ok"} |\n")
                    if (!firstRow) json.append(',')
                    firstRow = false
                    json.append("{\"take\":\"$take\",\"voxelSizeMeters\":$voxel,\"variant\":\"$variant\",")
                    json.append("\"failureCode\":${r.failureCode?.let { "\"$it\"" } ?: "null"},")
                    json.append("\"frames\":${r.frames},\"integrated\":${r.integrated},")
                    json.append("\"voxels\":$voxels,\"capTodayHit\":${voxels >= todayCap},")
                    json.append("\"capSweepHit\":${voxels >= sweepCap},")
                    json.append("\"observations\":${r.observations},")
                    json.append("\"validDepthPixels\":${r.validDepthPixels},")
                    json.append("\"fusedShareObservationsPerValidPixel\":$share,")
                    json.append("\"wallSeconds\":$wallS,\"msPerFrame\":$msPerFrame,")
                    json.append("\"heapInUseAfterGcBytes\":$heapBytes,")
                    json.append("\"meshVertices\":${fr?.vertexCount ?: 0},")
                    json.append("\"cloudPoints\":${fr?.cloudCount ?: 0},")
                    json.append("\"appliedSettings\":${r.appliedSettings.toJson()}}")
                }
            }
        }
        json.append("]")

        val head = """
            |## Phase 0 — the replay sweep (MEASURED on this workstation's JVM; NOT MEASURED on a phone)
            |
            |Grid: ${takes.joinToString(" × ")} × voxel {0.01, 0.02} m × {gate off, SOFT} — 12 replays.
            |Fixed per cell: pixel step 1, incidence off (switch AND cosine floor 0),
            |voxelCap $sweepCap through the replay override, poseCorrection false;
            |everything else as the file's settings block holds it.
            |
            |"gate off" = HARD mode, minimum confidence 0. "SOFT" = SOFT mode with the
            |class-default soft parameters (exponent 1.0, floor 0.05 — no preset
            |carries SOFT parameters), minimum confidence 0 — under SOFT the HARD
            |cutoff is REPLACED by weighting: no pixel is rejected for confidence, every
            |observation's weight is scaled by max(softFloor, (c/255)^exponent).
            |
            |Fused share = observations / validDepthPixels. `observations` counts VOXEL
            |updates applied (new + refined — one pixel ray can observe several band
            |voxels, so the value is expected to EXCEED the pixel count);
            |`validDepthPixels` counts per-pixel observations that passed the gates.
            |Both are recorded per cell.
            |
            |take | voxel | variant | frames int/total | voxels | ≥1.5M | ≥12M | observations | valid pixels | fused share | wall s | ms/frame | heap MB | mesh vertices | cloud points | note
            |---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---
        """.trimMargin()
        File(outDir, "phase0.md").writeText(head + "\n" + rows)
        File(outDir, "phase0.json").writeText(json.toString())
    }
}
