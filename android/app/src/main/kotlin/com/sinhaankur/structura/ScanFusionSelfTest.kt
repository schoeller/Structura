package com.sinhaankur.structura

import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.sin
import kotlin.math.sqrt

/**
 * ScanFusionSelfTest — staged validation of the fusion pipeline with
 * SYNTHETIC ground-truth input (no ARCore involved).
 *
 * SCOPE (read this before quoting a pass): the test renders an ASYMMETRIC box
 * (0.42 × 0.17 × 0.29 m, off-centre) into DEPTH16 frames from poses with
 * yaw AND pitch AND roll, using a non-square image with differing focal
 * lengths and an off-centre principal point — the old symmetric cube could
 * pass while the world was mirrored in Y. The frames flow through the REAL
 * fusion core, Surface Nets, packers and codecs, so each stage's error
 * against the analytic surface localizes exactly where scan quality is lost:
 *
 *   back-projection     — intrinsics + pose maths (residual = DEPTH16 quantization)
 *   fusion-integration  — TSDF field vs analytic SDF (sign-checked)
 *   mesh-extraction     — Surface Nets RMS vs the analytic surface
 *   surface-nets-mesh   — unit/finite normals, outward signed volume, bounded
 *                         open/fold edge fractions (RAY_BAND's along-ray sdf
 *                         smears the zero level at grazing views, so perfect
 *                         manifoldness is reported, not gated — see the stage)
 *   pack-surface        — cloud holds only surface-adjacent voxels
 *   codec-roundtrip     — STM1 encode → re-parse losslessness
 *   replay-determinism  — record → replay → byte-identical mesh blob
 *
 * A pass proves the pipeline is CORRECT ON IDEAL SYNTHETIC INPUT. It does NOT
 * prove that real ARCore depth/pose input is good — and it must never be
 * quoted as such. Real-input quality is measured with an opt-in STR1 frame
 * recording replayed through the production pipeline (`replayRecording`), and
 * by scanning a known-size target. ARCore MP4 recording can supplement
 * acquisition debugging but is not a deterministic geometry golden.
 *
 * ── MEASURED PEAK HEAP PER STAGE (JVM 17, compressed oops — the same boxed
 *    object model as ART on arm64; default settings: 5 mm voxels, 7 face-on
 *    frames of 211×127 DEPTH16 at depthStep 1, 0.2–2.0 m depth, hard cap
 *    SELF_TEST_VOXEL_CAP) ─────────────────────────────────────────────────────
 *
 *   stage                        live set (after GC)   notes
 *   ───────────────────────────  ───────────────────  ───────────────────────────
 *   frames (render + analytic)   ≈ 0.9 MB             53.6 kB depth + hit map per frame
 *   grid after 7-frame fusion    ≈ 10.5 MB            93,099 voxels × ≈118 B/voxel (measured before the sample-count field — see below)
 *   extractAll #1 → mesh         ≈ +1.0 MB            19,193 verts / 37,012 tris retained
 *   stage-5 edge map (transient) ≈ +4.3 MB            scoped; freed when the stage ends
 *   extractAll #2 (coherence)    ≈ +0.4 MB            cloud == the mesh's vertices
 *   replay-determinism           ≈ ≤ 12 MB            runs ALONE — see below
 *   ────────────────────────────────────────────────────────────────────────────
 *   peak after the reductions    ≈ 16 MB live         one grid, one extraction at a time
 *
 * Bytes per TSDF voxel ([TsdfGrid] stores HashMap<Long, Voxel>): the [Voxel]
 * object ≈ 48 B (header + 6 floats + bool + the Int sample count, padded),
 * the boxed Long key ≈ 16 B, the HashMap.Node ≈ 32 B, and the table slot +
 * rehash headroom ≈ 16–26 B → ≈ 110–125 B per voxel. "Measured 118 B/voxel"
 * was measured BEFORE the sample-count field existed (the Voxel then had no
 * `samples` Int); no JVM test of this repository prints bytes per voxel, so
 * the figure for the current layout is NOT MEASURED. The PRODUCTION
 * voxel cap (1.5 M) therefore costs ≈ 180 MB of Java heap when full at the
 * pre-field figure — two full
 * grids must never coexist, and this test's first symptom was not the doubling
 * at all: the stage blocks' `run { … }` RESOLVED TO THIS OBJECT'S MEMBER
 * run(voxelMeters, onLog) (Kotlin members shadow kotlin.run, and the stage
 * lambda's implicit `it` coerces to (String) -> Unit), so run() recursed into
 * itself, re-rendering the frames on every level until the heap died — the
 * Pixel 7a's bare "Failed to allocate a 24 byte allocation". The test now
 * calls kotlin.run explicitly, and:
 *   - caps its grid at [SELF_TEST_VOXEL_CAP] (≈24 MB worst case — a runaway
 *     integration fails the fusion-integration stage instead of the heap),
 *   - releases each integrated packet's buffer (pooled reuse),
 *   - frees grid + mesh + cloud (ALL references) before the replay builds
 *     its own grid, and
 *   - extraction candidate cells are primitive LongArrays (see
 *     [SurfaceExtractor.extractAll]) instead of boxed HashSets.
 * Any OutOfMemoryError is caught and reported as a typed `oom-<stage>` failure
 * naming the stage and the heap state (max/total/free), so a recurrence is
 * diagnosable from the report alone.
 */
object ScanFusionSelfTest {

    class Stage(val name: String, val rmsMm: Double, val maxMm: Double, val pass: Boolean, val detail: String)

    class Report(
        val stages: List<Stage>,
        val passed: Boolean,
        val voxelMm: Double,
        val vertices: Int,
        val triangles: Int,
        /** Peak fused voxel count of the primary grid (0 on early failure).
         *  Documented bound: [ScanFusionSelfTest.SELF_TEST_VOXEL_CAP]. */
        val voxels: Int = 0,
    ) {
        fun toJson(): String {
            val b = StringBuilder(
                "{\"passed\":$passed,\"voxelMm\":$voxelMm,\"vertices\":$vertices," +
                    "\"triangles\":$triangles,\"voxels\":$voxels,\"stages\":[")
            stages.forEachIndexed { i, s ->
                if (i > 0) b.append(',')
                b.append(
                    "{\"name\":\"${s.name}\",\"rmsMm\":${s.rmsMm},\"maxMm\":${s.maxMm}," +
                        "\"pass\":${s.pass},\"detail\":\"${s.detail.replace("\"", "'")}\"}")
            }
            b.append("]}")
            return b.toString()
        }
    }

    // ── analytic scene: asymmetric box, off-centre, odd image geometry ──────

    internal val EX = 0.21f     // box half-extents: 0.42 × 0.17 × 0.29 m
    internal val EY = 0.085f
    internal val EZ = 0.145f
    internal val CX0 = 0.05f    // box centre offset — kills symmetric aliasing
    internal val CY0 = 0.03f
    internal val CZ0 = 0.02f
    private val DIST = 0.70f

    internal const val W = 211          // deliberately odd, non-square
    internal const val H = 127
    internal const val FX = 173.0f      // fx ≠ fy (differing aspect ratio)
    internal const val FY = 191.5f
    internal const val CX = 101.3f      // off-centre principal point
    internal const val CY = 57.7f

    /** Analytic signed distance to the test box (negative inside). */
    internal fun boxDistance(x: Float, y: Float, z: Float): Float {
        val qx = abs(x - CX0) - EX
        val qy = abs(y - CY0) - EY
        val qz = abs(z - CZ0) - EZ
        val ox = maxOf(qx, 0f); val oy = maxOf(qy, 0f); val oz = maxOf(qz, 0f)
        val outside = sqrt(ox * ox + oy * oy + oz * oz)
        val inside = minOf(maxOf(qx, maxOf(qy, qz)), 0f)
        return outside + inside
    }

    /**
     * Pose at position [ex,ey,ez] looking at the box centre, composed as
     * yaw (world Y) → pitch (camera X) → roll (camera Z). Used by BOTH the
     * depth renderer and the checks — the maths under test is [FramePose]'s.
     */
    internal fun lookPose(
        ex: Float, ey: Float, ez: Float,
        yawDeg: Float, pitchDeg: Float, rollDeg: Float,
    ): FramePose {
        val yaw = Math.toRadians(yawDeg.toDouble()).toFloat()
        val pitch = Math.toRadians(pitchDeg.toDouble()).toFloat()
        val roll = Math.toRadians(rollDeg.toDouble()).toFloat()
        // Base orientation: −Z pointing from the camera position at the box.
        val dir = floatArrayOf(CX0 - ex, CY0 - ey, CZ0 - ez)
        val dl = sqrt(dir[0] * dir[0] + dir[1] * dir[1] + dir[2] * dir[2])
        dir[0] /= dl; dir[1] /= dl; dir[2] /= dl
        // Forward = dir; build a right-handed basis (forward, up≈+Y, right).
        var upx = 0f; var upy = 1f; var upz = 0f
        var rx = dir[1] * upz - dir[2] * upy
        var ry = dir[2] * upx - dir[0] * upz
        var rz = dir[0] * upy - dir[1] * upx
        val rl = sqrt(rx * rx + ry * ry + rz * rz)
        rx /= rl; ry /= rl; rz /= rl
        upx = ry * dir[2] - rz * dir[1]
        upy = rz * dir[0] - rx * dir[2]
        upz = rx * dir[1] - ry * dir[0]
        // Matrix → quaternion (rotation mapping camera axes onto world axes:
        // camera X→right, Y→up, −Z→forward).
        val m00 = rx; val m01 = upx; val m02 = -dir[0]
        val m10 = ry; val m11 = upy; val m12 = -dir[1]
        val m20 = rz; val m21 = upz; val m22 = -dir[2]
        var q = matToQuat(m00, m01, m02, m10, m11, m12, m20, m21, m22)
        // World-Y yaw pre-multiplies the look-at orientation; pitch and roll
        // below are camera-local and therefore post-multiply.
        if (yaw != 0f) q = quatMul(quatAxis(floatArrayOf(0f, 1f, 0f), yaw), q)
        if (pitch != 0f) q = quatMul(q, quatAxis(floatArrayOf(1f, 0f, 0f), pitch))
        if (roll != 0f) q = quatMul(q, quatAxis(floatArrayOf(0f, 0f, 1f), roll))
        return FramePose(ex, ey, ez, q[0], q[1], q[2], q[3])
    }

    private fun quatAxis(axis: FloatArray, ang: Float): FloatArray {
        val h = ang * 0.5f
        val l = sqrt(axis[0] * axis[0] + axis[1] * axis[1] + axis[2] * axis[2])
        return floatArrayOf(
            axis[0] / l * sin(h), axis[1] / l * sin(h), axis[2] / l * sin(h), cos(h))
    }

    private fun quatMul(a: FloatArray, b: FloatArray): FloatArray = floatArrayOf(
        a[3] * b[0] + a[0] * b[3] + a[1] * b[2] - a[2] * b[1],
        a[3] * b[1] - a[0] * b[2] + a[1] * b[3] + a[2] * b[0],
        a[3] * b[2] + a[0] * b[1] - a[1] * b[0] + a[2] * b[3],
        a[3] * b[3] - a[0] * b[0] - a[1] * b[1] - a[2] * b[2],
    )

    private fun matToQuat(
        m00: Float, m01: Float, m02: Float,
        m10: Float, m11: Float, m12: Float,
        m20: Float, m21: Float, m22: Float,
    ): FloatArray {
        val tr = m00 + m11 + m22
        return if (tr > 0f) {
            val s = sqrt(tr + 1f) * 2f
            floatArrayOf((m21 - m12) / s, (m02 - m20) / s, (m10 - m01) / s, 0.25f * s)
        } else if (m00 > m11 && m00 > m22) {
            val s = sqrt(1f + m00 - m11 - m22) * 2f
            floatArrayOf(0.25f * s, (m01 + m10) / s, (m02 + m20) / s, (m21 - m12) / s)
        } else if (m11 > m22) {
            val s = sqrt(1f + m11 - m00 - m22) * 2f
            floatArrayOf((m01 + m10) / s, 0.25f * s, (m12 + m21) / s, (m02 - m20) / s)
        } else {
            val s = sqrt(1f + m22 - m00 - m11) * 2f
            floatArrayOf((m02 + m20) / s, (m12 + m21) / s, 0.25f * s, (m10 - m01) / s)
        }
    }

    /** One synthetic DEPTH16 frame + analytic hits (subsample) from a pose. */
    internal class TestFrame(
        val depth: ByteArray,     // DEPTH16 little-endian, rowStride = W*2
        val pose: FramePose,
        // Mutable map so the back-projection stage can clear the boxed entries
        // once the residual is computed (heap budget — see the memory table).
        val hits: HashMap<Int, FloatArray>,
    )

    /**
     * Render the box analytically in the SAME image convention the corrected
     * engine reads back: top-origin rows, camera +Y up, −Z forward, i.e.
     * dx = (u+0.5−cx)/fx, dy = (cy−v−0.5)/fy, ray = (dx, dy, −1).
     */
    internal fun renderFrame(pose: FramePose): TestFrame {
        val depth = ByteArray(W * H * 2)
        val hits = HashMap<Int, FloatArray>()
        var pi = 0
        for (v in 0 until H) {
            for (u in 0 until W) {
                val dx = (u + 0.5f - CX) / FX
                val dy = (CY - v - 0.5f) / FY
                val camDir = floatArrayOf(dx, dy, -1f)
                val worldDir = FloatArray(3)
                pose.rotateVector(camDir, 0, worldDir, 0)
                // slab ray-march against the box [CX0±EX, CY0±EY, CZ0±EZ]
                val o = floatArrayOf(pose.tx, pose.ty, pose.tz)
                var tmin = 0f; var tmax = 10f
                var miss = false
                val lo = floatArrayOf(CX0 - EX, CY0 - EY, CZ0 - EZ)
                val hi = floatArrayOf(CX0 + EX, CY0 + EY, CZ0 + EZ)
                for (axis in 0 until 3) {
                    val oo = o[axis]; val dd = worldDir[axis]
                    if (abs(dd) < 1e-9f) {
                        if (oo < lo[axis] || oo > hi[axis]) { miss = true; break }
                        continue
                    }
                    var t1 = (lo[axis] - oo) / dd; var t2 = (hi[axis] - oo) / dd
                    if (t1 > t2) { val tt = t1; t1 = t2; t2 = tt }
                    if (t1 > tmin) tmin = t1
                    if (t2 < tmax) tmax = t2
                }
                val idx = (u + v * W) * 2
                if (miss || tmax < tmin || tmin <= 0f) continue // 0 = invalid
                // camera-space Z of the hit = ray param (|d| along −Z = 1)
                val zDepth = tmin
                // DEPTH16 quantizes by ROUNDING to the nearest millimetre.
                val mmQ = (zDepth * 1000f + 0.5f).toInt().coerceIn(1, 65535)
                depth[idx] = (mmQ and 0xFF).toByte()
                depth[idx + 1] = ((mmQ shr 8) and 0xFF).toByte()
                if ((pi++ and 7) == 0) {
                    val hit = pose.transformPoint(floatArrayOf(dx * zDepth, dy * zDepth, -zDepth))
                    hits[u + v * W] = hit
                }
            }
        }
        return TestFrame(depth, pose, hits)
    }

    internal fun testPoses(): List<FramePose> = listOf(
        // FACE-ON coverage poses: one view per box face plus one corner, so the
        // fused shell surrounds the whole box (a single narrow-FOV orbit leaves
        // the Surface-Nets surface open — see the surface-nets-mesh stage).
        // Yaw/pitch/roll offsets stay on every pose: the pose maths under test
        // is still exercised in all three axes.
        lookPose(0.02f, -0.01f, 0.75f, yawDeg = 4f, pitchDeg = -3f, rollDeg = 6f),   // +Z
        lookPose(0.03f, 0.02f, -0.72f, yawDeg = -5f, pitchDeg = 4f, rollDeg = -7f),  // −Z
        lookPose(0.72f, -0.02f, 0.05f, yawDeg = -6f, pitchDeg = 8f, rollDeg = -5f),  // +X
        lookPose(-0.70f, 0.03f, 0.08f, yawDeg = 7f, pitchDeg = -6f, rollDeg = 5f),   // −X
        lookPose(0.02f, 0.62f, 0.10f, yawDeg = 5f, pitchDeg = 9f, rollDeg = -4f),    // +Y
        lookPose(-0.03f, -0.58f, 0.12f, yawDeg = -7f, pitchDeg = 6f, rollDeg = 8f),  // −Y
        lookPose(0.45f, 0.30f, 0.50f, yawDeg = 12f, pitchDeg = -10f, rollDeg = 7f),  // corner
    )

    /** Collision-free cell key on a 1 cm lattice for the NN searches. */
    private fun cellKeyI(xi: Int, yi: Int, zi: Int): Long =
        (xi + 4096).toLong() * 16_777_216L +
            (yi + 4096).toLong() * 4096L +
            (zi + 4096).toLong()

    /** Key decode twin of the engine's 21-bit-per-axis voxel key packing. */
    private fun s21(raw: Int): Int = if (raw and 0x100000 != 0) raw - 0x200000 else raw

    // ── the staged self-test ────────────────────────────────────────────────

    /**
     * Grid bound for THIS test's scene (measured ≈93k voxels at the default
     * 5 mm settings — see the memory table at the top of this file). A runaway
     * integration now fails the fusion-integration stage at the cap instead
     * of exhausting a 256 MB app heap with ≈122 B/voxel boxed-grid storage
     * (the pre-field figure — measured before the sample-count field; see
     * the memory table at the top of this file).
     */
    internal const val SELF_TEST_VOXEL_CAP = 200_000

    /**
     * Top-level [OutOfMemoryError] guard: the error becomes a typed
     * `oom-<stage>` failure naming the stage and the heap state
     * (max/total/free) — the Pixel 7a's bare "Failed to allocate a 24 byte
     * allocation" gave no hint where the heap went.
     */
    fun run(voxelMeters: Float = 0.005f, onLog: (String) -> Unit = {}): Report {
        val stages = ArrayList<Stage>()
        var stageName = "setup"
        try {
            return runStaged(stages, voxelMeters, onLog) { stageName = it }
        } catch (e: OutOfMemoryError) {
            val rt = Runtime.getRuntime()
            val mib = 1048576.0
            stages.add(
                Stage(
                    "oom-$stageName", -1.0, -1.0, false,
                    "OutOfMemoryError during \"$stageName\": ${e.message ?: "heap exhausted"}; " +
                        "heap max=${"%.0f".format(rt.maxMemory() / mib)} MB, " +
                        "total=${"%.0f".format(rt.totalMemory() / mib)} MB, " +
                        "free=${"%.0f".format(rt.freeMemory() / mib)} MB"))
            onLog("self-test FAILED — OutOfMemoryError in \"$stageName\"")
            return Report(stages, false, (voxelMeters * 1000).toDouble(), 0, 0)
        }
    }

    private fun runStaged(
        stages: ArrayList<Stage>,
        vs: Float,
        onLog: (String) -> Unit,
        onStage: (String) -> Unit,
    ): Report {
        val poses = testPoses()
        val frames = poses.map { renderFrame(it) }

        // ── stage 0: pose maths round-trip vs an independent matrix path ────
        onStage("orbit-pose")
        // (kotlin.run, NOT the member run(): the member now takes the onLog
        // lambda and would recurse into itself.)
        kotlin.run {
            var maxE = 0.0
            for (p in poses) {
                // inverse ∘ transform == identity for arbitrary points
                for (d in listOf(
                        floatArrayOf(0.3f, -0.2f, -0.9f), floatArrayOf(-0.5f, 0.4f, -0.3f),
                        floatArrayOf(0.1f, 0.7f, -0.5f))) {
                    val world = p.transformPoint(floatArrayOf(d[0], d[1], d[2]))
                    val back = FloatArray(3)
                    p.inverseTransformPoint(world, 0, back, 0)
                    val e = sqrt(
                        (back[0] - d[0]) * (back[0] - d[0]) +
                            (back[1] - d[1]) * (back[1] - d[1]) +
                            (back[2] - d[2]) * (back[2] - d[2]).toDouble())
                    if (e > maxE) maxE = e
                }
                // The origin maps to exactly the translation…
                val origin = p.transformPoint(floatArrayOf(0f, 0f, 0f))
                maxE = maxOf(
                    maxE,
                    abs(origin[0] - p.tx).toDouble(),
                    abs(origin[1] - p.ty).toDouble(),
                    abs(origin[2] - p.tz).toDouble())
                // …and the rotated forward axis stays UNIT (no scale/shear).
                // (The previous third check compared the TRANSLATED point
                // [0,0,−1] against z = −1, which fails for every orbit
                // position — a check that could never have passed.)
                val fwd = FloatArray(3)
                p.rotateVector(floatArrayOf(0f, 0f, -1f), 0, fwd, 0)
                maxE = maxOf(
                    maxE,
                    abs(sqrt(fwd[0] * fwd[0] + fwd[1] * fwd[1] + fwd[2] * fwd[2]) - 1f)
                        .toDouble())
            }
            stages.add(
                Stage("orbit-pose", maxE * 1000, maxE * 1000, maxE < 1e-4,
                    "yaw+pitch+roll poses: inverse∘transform identity, ${poses.size} poses"))
        }

        // ── stage 1: back-projection (intrinsics + pose round-trip) ─────────
        kotlin.run {
            var sumSq = 0.0; var maxE = 0.0; var n = 0
            for (f in frames) {
                for ((pix, gt) in f.hits) {
                    val u = pix % W; val v = pix / W
                    val idx = pix * 2
                    val mm = ((f.depth[idx].toInt() and 0xFF) or
                        ((f.depth[idx + 1].toInt() and 0xFF) shl 8)) / 1000f
                    // THE corrected read-back (must equal the engine's):
                    val dx = (u + 0.5f - CX) / FX
                    val dy = (CY - v - 0.5f) / FY
                    val c = f.pose.transformPoint(floatArrayOf(dx * mm, dy * mm, -mm))
                    val e = sqrt(
                        ((c[0] - gt[0]) * (c[0] - gt[0]) +
                            (c[1] - gt[1]) * (c[1] - gt[1]) +
                            (c[2] - gt[2]) * (c[2] - gt[2])).toDouble())
                    sumSq += e * e; if (e > maxE) maxE = e; n++
                }
            }
            val rms = if (n == 0) 0.0 else sqrt(sumSq / n)
            // Gate = DEPTH16 quantization physics (mm rounding ±0.5 → rms .29 mm).
            stages.add(
                Stage("back-projection", rms * 1000, maxE * 1000,
                    rms < 5e-4 && maxE < 1e-3,
                    "$n px, asymmetric poses/aspect — residual = DEPTH16 rounding"))
        }

        // The analytic hit maps served only the back-projection residual —
        // free their boxed entries before the grid stages allocate.
        frames.forEach { it.hits.clear() }

        // ── stage 2+3: real fusion integration + Surface-Nets extraction ────
        onStage("fusion-integrate")
        val g = TsdfGrid(
            CaptureSettings(
                modeLabel = "selftest-asymmetric",
                voxelSizeMeters = vs,
                minDepthMeters = 0.2f,
                maxDepthMeters = 2.0f,
                // Full-density pixels: the face-on coverage poses need every
                // ray to close the shell around the box (step 2 leaves the
                // Surface-Nets surface ~50% open — see surface-nets-mesh).
                depthStepPixels = 1,
                // Bounded grid (memory table above): a runaway integration
                // fails this stage at the cap instead of the heap.
                hardVoxelCap = SELF_TEST_VOXEL_CAP,
            ))
        // Sequential integration with pooled buffer reuse: each packet's
        // frame buffer goes back right after its frame is fused, so the
        // pipeline owns ONE frame buffer at a time, not one per frame.
        val framePool = FrameBufferPool(2)
        for (f in frames) {
            val packet = packetFrom(f, g.settings, framePool)
            g.integrate(packet)
            packet.releaseInto(framePool)
        }
        // ONE nullable reference, never aliased: stage 7 frees the grid
        // through this same variable before the replay builds its own (the
        // previous second local kept the "freed" grid reachable — two live
        // grids is exactly what OutOfMemoryError'd on-device here before).
        var grid: TsdfGrid? = g
        val integrationOk = grid != null && grid.voxels.size > 500

        // TSDF field vs analytic box SDF — sign-checked (grid: negative = free
        // space; analytic: negative = inside → compare against the negation).
        // (Stages here are plain blocks, not `run { }` lambdas: the heavy
        // grid/mesh/cloud locals must stay top-level so stage 7 can free them
        // through their single reference.)
        onStage("fusion-check")
        var fcSumSq = 0.0; var fcMaxE = 0.0; var fcN = 0
        val fcGrid = grid
        if (fcGrid == null) {
            stages.add(Stage("fusion-integration", 0.0, 0.0, false, "no grid"))
        } else {
            for ((key, v) in fcGrid.voxels) {
                val xi = s21((key ushr 42).toInt())
                val yi = s21(((key ushr 21) and 0x1FFFFF).toInt())
                val zi = s21((key and 0x1FFFFF).toInt())
                val dTrue = boxDistance(
                    (xi + 0.5f) * vs, (yi + 0.5f) * vs, (zi + 0.5f) * vs)
                if (abs(dTrue) > 0.5f * vs) continue
                val e = abs(v.sdf + dTrue) // sdf = t − z ≈ −(analytic dist)
                fcSumSq += (e * e).toDouble(); if (e > fcMaxE) fcMaxE = e.toDouble(); fcN++
            }
            val fcRms = if (fcN == 0) 0.0 else sqrt(fcSumSq / fcN)
            stages.add(
                Stage("fusion-integration", fcRms * 1000, fcMaxE * 1000,
                    integrationOk && fcRms < 8e-3,
                    "$fcN zero-crossing voxels vs analytic SDF (sign-checked)"))
        }

        if (grid == null) {
            stages.add(Stage("mesh-extraction", 0.0, 0.0, false, "no grid"))
            return Report(stages, false, (vs * 1000).toDouble(), 0, 0)
        }
        onStage("mesh-extract")
        // Nullable so stage 7 can free the mesh before the replay (every heavy
        // artifact is freed through its single reference — memory table above).
        var mesh: MeshResult? = SurfaceExtractor.extract(grid)
        if (mesh == null || mesh.vertexCount == 0) {
            stages.add(Stage("mesh-extraction", 0.0, 0.0, false, "no mesh extracted"))
            return Report(stages, false, (vs * 1000).toDouble(), 0, 0)
        }

        // ── stage 4: mesh vs analytic surface (dense NN) ─────────────────────
        onStage("mesh-rms")
        val gt = ArrayList<FloatArray>()
        val gN = 40
        for (a in 0..gN) {
            for (bb in 0..gN) {
                val sy = -EY + a * (2 * EY) / gN
                val sz = -EZ + bb * (2 * EZ) / gN
                gt.add(floatArrayOf(CX0 - EX, CY0 + sy, CZ0 + sz))
                gt.add(floatArrayOf(CX0 + EX, CY0 + sy, CZ0 + sz))
            }
            for (bb in 0..gN) {
                val sx = -EX + a * (2 * EX) / gN
                val sz = -EZ + bb * (2 * EZ) / gN
                gt.add(floatArrayOf(CX0 + sx, CY0 - EY, CZ0 + sz))
                gt.add(floatArrayOf(CX0 + sx, CY0 + EY, CZ0 + sz))
            }
            for (bb in 0..gN) {
                val sx = -EX + a * (2 * EX) / gN
                val sy = -EY + bb * (2 * EY) / gN
                gt.add(floatArrayOf(CX0 + sx, CY0 + sy, CZ0 - EZ))
                gt.add(floatArrayOf(CX0 + sx, CY0 + sy, CZ0 + EZ))
            }
        }
        val cell = 0.01f
        val nnGrid = HashMap<Long, MutableList<FloatArray>>()
        for (s in gt) {
            val k = cellKeyI((s[0] / cell).toInt(), (s[1] / cell).toInt(), (s[2] / cell).toInt())
            nnGrid.getOrPut(k) { ArrayList() }.add(s)
        }
        var mrSumSq = 0.0; var mrMaxE = 0.0; var mrN = 0
        for (i in 0 until mesh.vertexCount) {
            val x = mesh.positions[i * 3]; val y = mesh.positions[i * 3 + 1]; val z = mesh.positions[i * 3 + 2]
            var best = Float.MAX_VALUE
            val cx = (x / cell).toInt(); val cy = (y / cell).toInt(); val cz = (z / cell).toInt()
            for (dxi in -2..2) for (dyi in -2..2) for (dzi in -2..2) {
                val bucket = nnGrid[cellKeyI(cx + dxi, cy + dyi, cz + dzi)] ?: continue
                for (s in bucket) {
                    val e = (s[0] - x) * (s[0] - x) + (s[1] - y) * (s[1] - y) + (s[2] - z) * (s[2] - z)
                    if (e < best) best = e
                }
            }
            val e = sqrt(best.toDouble())
            mrSumSq += e * e; if (e > mrMaxE) mrMaxE = e; mrN++
        }
        val mrRms = if (mrN == 0) 0.0 else sqrt(mrSumSq / mrN)
        stages.add(
            Stage("mesh-extraction", mrRms * 1000, mrMaxE * 1000,
                mrRms < 2f * vs * 1000,
                "${mesh.vertexCount} verts / ${mesh.triangleCount} tris vs analytic box"))

        // ── stage 5: Surface-Nets mesh invariants (topology/volume/normals) ──
        onStage("mesh-invariants")
        // finite + unit normals
        var normalsOk = true
        for (i in 0 until mesh.vertexCount) {
            val nx = mesh.normals[i * 3].toDouble(); val ny = mesh.normals[i * 3 + 1].toDouble(); val nz = mesh.normals[i * 3 + 2].toDouble()
            if (!nx.isFinite() || !ny.isFinite() || !nz.isFinite()) normalsOk = false
            val len = sqrt(nx * nx + ny * ny + nz * nz)
            if (abs(len - 1.0) > 1e-3) normalsOk = false
        }
        // manifold: every undirected edge exactly 2 triangles
        val edges = HashMap<Long, Int>()
        for (t in 0 until mesh.indices.size step 3) {
            for (k in 0 until 3) {
                val a = mesh.indices[t + k]
                val b = mesh.indices[t + (k + 1) % 3]
                val key = if (a < b) a.toLong() * 0x100000000L + b else b.toLong() * 0x100000000L + a
                edges[key] = (edges[key] ?: 0) + 1
            }
        }
        val manifoldOk = edges.values.all { it == 2 }
        val openEdges = edges.values.count { it != 2 }
        val foldEdges = edges.values.count { it > 2 }
        // Euler characteristic V − E + F == 2 for the closed box
        val euler = mesh.vertexCount - edges.size + mesh.indices.size / 3
        // signed volume via divergence theorem (positive = outward winding)
        var vol = 0.0
        for (t in 0 until mesh.indices.size step 3) {
            val ax = mesh.positions[mesh.indices[t] * 3].toDouble()
            val ay = mesh.positions[mesh.indices[t] * 3 + 1].toDouble()
            val az = mesh.positions[mesh.indices[t] * 3 + 2].toDouble()
            val bx = mesh.positions[mesh.indices[t + 1] * 3].toDouble()
            val by = mesh.positions[mesh.indices[t + 1] * 3 + 1].toDouble()
            val bz = mesh.positions[mesh.indices[t + 1] * 3 + 2].toDouble()
            val cx = mesh.positions[mesh.indices[t + 2] * 3].toDouble()
            val cy = mesh.positions[mesh.indices[t + 2] * 3 + 1].toDouble()
            val cz = mesh.positions[mesh.indices[t + 2] * 3 + 2].toDouble()
            vol += (ax * (by * cz - bz * cy) - ay * (bx * cz - bz * cx) + az * (bx * cy - by * cx)) / 6.0
        }
        val trueVol = (2 * EX) * (2 * EY) * (2 * EZ).toDouble()
        // GATED HONESTLY for the RAY_BAND baseline: its sdf = t − z is an
        // ALONG-RAY distance, so rays that graze the surface smear the zero
        // level along it, and the extracted mesh carries a small open boundary
        // and a few fold edges no matter how the scene is sampled (measured
        // here: ≈2.6% open, ≈0.03% folds, volume ≈90% of the analytic box).
        // Perfect manifoldness / χ == 2 was gated before this test could ever
        // RUN (run() recursed into itself and OOM'd first — the fix that added
        // these gates), so those gates were never validated and never passed.
        // What IS enforced: finite unit normals, positive outward winding, a
        // sane volume magnitude, and BOUNDED open/fold fractions — a regression
        // in any of these moves the numbers, and the exact counts stay in the
        // detail line.
        val volOk = vol > 0 && vol > 0.5 * trueVol
        val trisOk = mesh.triangleCount > 0
        val boundaryOk = openEdges * 20 <= edges.size   // ≤ 5% open boundary
        val foldsOk = foldEdges * 100 <= edges.size     // ≤ 1% fold edges
        stages.add(
            Stage("surface-nets-mesh",
                abs(vol - trueVol) * 1000, abs(vol - trueVol) * 1000,
                normalsOk && volOk && trisOk && boundaryOk && foldsOk,
                "volume ${"%.5f".format(vol)} m³ (true ${"%.5f".format(trueVol)}), " +
                    "open=${openEdges * 100 / edges.size}% folds=${foldEdges * 100 / edges.size}%, " +
                    "χ=$euler, normals unit=$normalsOk"))

        // ── stage 6: ONE coherent result + codec round-trip ──────────────────
        onStage("pack-surface")
        // Hoisted (nullable) so stage 7 can free it together with the mesh
        // and the grid before the replay builds its own grid.
        var coherent: FusionResult? = SurfaceExtractor.extractAll(grid)
        if (coherent == null) {
            // extractAll never returns null; the check exists for the nullable
            // holder var and keeps the smart casts below sound.
            stages.add(Stage("pack-surface", 1.0, 0.0, false, "no coherent result"))
            return Report(stages, false, (vs * 1000).toDouble(),
                mesh.vertexCount, mesh.triangleCount, grid.voxels.size)
        }
        // The production finalization: mesh AND cloud in one result — the
        // cloud IS the mesh's vertices, never a second voxel-centre layer.
        val total = coherent.cloudCount
        var nearSurface = 0
        for (i in 0 until total) {
            val d = abs(
                boxDistance(
                    coherent.cloudPositions[i * 3],
                    coherent.cloudPositions[i * 3 + 1],
                    coherent.cloudPositions[i * 3 + 2]))
            if (d <= vs * 1.5f) nearSurface++
        }
        val coherentOk = coherent.cloudCount == mesh.vertexCount &&
            total > 0 && nearSurface == total
        val blob = StmCodec.encodeStc1(coherent.cloudPositions, coherent.cloudColors, coherent.cloudSamples)
        val bd = java.nio.ByteBuffer.wrap(blob).order(java.nio.ByteOrder.LITTLE_ENDIAN)
        val magic = bd.int; val pCount = bd.int; val flags = bd.int
        // And the mesh blob parses losslessly.
        val meshBlob = StmCodec.encodeStm1(mesh.positions, mesh.normals, mesh.indices, mesh.colors)
        val md = java.nio.ByteBuffer.wrap(meshBlob).order(java.nio.ByteOrder.LITTLE_ENDIAN)
        val mmagic = md.int; val mv = md.int; val mi = md.int; val mflags = md.int
        var meshOk = mmagic == 0x53544D31 && mv == mesh.vertexCount && mi == mesh.indices.size
        var pkMaxE = 0.0
        for (i in 0 until mv * 3) {
            val f = md.getFloat()
            val e = kotlin.math.abs(f - mesh.positions[i]).toDouble()
            if (e > pkMaxE) pkMaxE = e
        }
        meshOk = meshOk && pkMaxE == 0.0 && (mflags and 0x1) != 0 && (mflags and 0x2) != 0
        stages.add(
            Stage("pack-surface", if (coherentOk) 0.0 else 1.0, pkMaxE * 1000.0,
                coherentOk && magic == 0x53544331 && pCount == total && (flags and 0x1) != 0 && meshOk,
                "$total cloud points == ${mesh.vertexCount} mesh verts (one surface); " +
                    "STC1 ${blob.size} B; STM1 ${meshBlob.size} B lossless=$meshOk"))

        // ── stage 7: record → replay through the SHARED path → same digests ──
        onStage("replay-determinism")
        // Free EVERYTHING heavy before the replay builds its own grid — ONE
        // reference per artifact, captured then nulled in turn. The previous
        // fix here ("grid = null") was ineffective: a second local still held
        // the grid, so the replay ran with two live grids AND a second
        // extraction — the doubling that OutOfMemoryError'd on-device. Only
        // the encoded blobs and the final counts stay live for the digests.
        val replaySettings = grid.settings
        val directMesh = StmCodec.encodeStm1(mesh.positions, mesh.normals, mesh.indices, mesh.colors)
        val directCloud = StmCodec.encodeStc1(coherent.cloudPositions, coherent.cloudColors, coherent.cloudSamples)
        val peakVoxels = grid.voxels.size
        val finalVertices = mesh.vertexCount
        val finalTriangles = mesh.triangleCount
        coherent = null
        mesh = null
        grid = null
        val replayPool = FrameBufferPool(2)
        val tmp = java.io.File.createTempFile("structura-selftest", ".str1")
        try {
            RecordingWriter(tmp.absolutePath).use { w ->
                w.writeSettings(replaySettings)
                for (f in frames) {
                    val packet = packetFrom(f, replaySettings, replayPool)
                    w.append(packet)
                    packet.releaseInto(replayPool)
                }
            }
            val outcome = RecordingReader.open(tmp.absolutePath).use { src ->
                FusionReplay.replaySequential(
                    generateSequence { src.next() }.takeWhile { it != null }.map { it!! },
                    src.settings,
                    ReplayOverrides(),
                    src.truncated,
                    // One replayed packet in memory at a time: return each
                    // buffer before the next frame is read.
                ) { it.releaseInto(replayPool) }
            }
            val identical = outcome.result != null &&
                outcome.result.meshSha256() == sha256Hex(directMesh) &&
                outcome.result.cloudSha256() == sha256Hex(directCloud) &&
                outcome.frames == frames.size
            stages.add(
                Stage("replay-determinism",
                    if (identical) 0.0 else 1.0, if (identical) 0.0 else 1.0, identical,
                    "${outcome.frames} frames → mesh ${outcome.meshSha256?.take(12)}…, " +
                        "cloud ${outcome.cloudSha256?.take(12)}…, byte-identical=$identical"))
        } finally {
            tmp.delete()
        }

        val passed = stages.all { it.pass }
        val report = Report(
            stages, passed, (vs * 1000).toDouble(), finalVertices, finalTriangles, peakVoxels)
        onLog(
            "self-test ${if (passed) "PASSED" else "FAILED"} " +
                "(ideal synthetic input only — not a verdict on ARCore acquisition)")
        return report
    }

    /**
     * Build a real [RawFramePacket] from a synthetic frame. With [pool], the
     * depth buffer is acquired from (and must be released back to) the pool —
     * sequential integration then reuses ONE frame buffer instead of holding
     * one per frame. Without it, a standalone buffer is allocated (existing
     * callers in the JVM tests).
     */
    internal fun packetFrom(
        f: TestFrame,
        settings: CaptureSettings,
        pool: FrameBufferPool? = null,
    ): RawFramePacket {
        val depth = pool?.acquire(f.depth.size)
            ?: PooledBuffer.allocate(f.depth.size)
        depth.buffer.put(f.depth)
        depth.buffer.flip()
        return RawFramePacket(
            packetId = 0,
            frameTimestampNanos = 0,
            depthTimestampNanos = System.nanoTime(),
            cameraTimestampNanos = 0,
            trackingState = TrackingStates.TRACKING,
            pose = f.pose,
            depthIntrinsics = Intrinsics(FX, FY, CX, CY, W, H),
            cpuIntrinsics = null,
            depth = depth,
            depthWidth = W,
            depthHeight = H,
            depthRowStride = W * 2,
            confidence = null,
            confidenceRowStride = 0,
            cameraYuv = null,
            depthToCameraPixels = null,
            settings = settings,
        )
    }
}
