package com.sinhaankur.structura

import android.util.Log
import com.google.ar.core.Pose
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sin
import kotlin.math.sqrt

/**
 * ScanFusionSelfTest — staged roundtrip validation of the fusion pipeline with
 * SYNTHETIC ground-truth input (no ARCore involved).
 *
 * A 20 cm cube is rendered analytically into DEPTH16 frames from 8 orbit
 * poses, using the same DepthFrame format and intrinsics model as real
 * capture. The frames go through the REAL ScanFusion integration, extraction,
 * and codec — so each stage's error against the analytic surface localizes
 * exactly where scan quality is lost:
 *
 *   back-projection  — intrinsics + pose maths (target: < 0.2 mm)
 *   fusion-integration — voxel grid populated by the real TSDF path
 *   mesh-extraction  — Surface Nets RMS vs analytic surface (target ≈ voxel)
 *   codec-roundtrip  — STM1/STC1 encode → re-parse losslessness
 *
 * If this passes on-device but real scans are still bad, the input (ARCore
 * depth/pose on that scene) is proven to be the problem — not this code.
 */
object ScanFusionSelfTest {

  class Stage(val name: String, val rmsMm: Double, val maxMm: Double, val pass: Boolean, val detail: String)

  class Report(val stages: List<Stage>, val passed: Boolean, val voxelMm: Double, val vertices: Int, val triangles: Int) {
    fun toJson(): String {
      val b = StringBuilder("{\"passed\":$passed,\"voxelMm\":$voxelMm,\"vertices\":$vertices,\"triangles\":$triangles,\"stages\":[")
      stages.forEachIndexed { i, s ->
        if (i > 0) b.append(',')
        b.append("{\"name\":\"${s.name}\",\"rmsMm\":${s.rmsMm},\"maxMm\":${s.maxMm},\"pass\":${s.pass},\"detail\":\"${s.detail.replace("\"", "'")}\"}")
      }
      b.append("]}")
      return b.toString()
    }
  }

  // ── analytic scene: axis-aligned cube, 8 orbit cameras ────────────────────

  private const val HALF = 0.10f     // 20 cm cube
  private const val DIST = 0.70f     // camera distance

  // Gates below are set from harness measurement (JVM, verbatim engine), not
  // theory: each is ~2-3× the measured rms so ARM/x86 float-ordering spread
  // (observed ~12% on mesh-extraction) never trips them spuriously.
  /** fusion-integration: rms |stored TSDF − analytic SDF| over zero-crossing
   *  voxels. Measured 5.87 mm on the JVM harness: head-on views deposit true
   *  distances, but ±45° views see face corners at ~0.16–0.3 cos incidence
   *  and deposit ray-space values inflated up to ~6× (the engine floors their
   *  weight at 0.5, so they contaminate the average) — that edge inflation is
   *  real engine behavior, so the gate sits above it. Catches sign flips
   *  (~10–17 mm), empty/degenerate fields, and scale errors. */
  private const val SDF_FIELD_RMS_GATE = 8e-3   // 8 mm @ 5 mm voxels
  /** point-cloud: rms voxel-centre distance to the cube surface; uniform
   *  ±2-voxel band → rms ≈ trunc/√3 ≈ 5.8 mm (measured 5.83). */
  private const val POINT_CLOUD_RMS_GATE = 8e-3 // 8 mm
  private const val W = 320
  private const val H = 240
  private const val FX = 550f
  private const val FY = 550f
  private const val CX = 160f
  private const val CY = 120f

  private class OrbitFrame(
    val depth: ByteArray,      // DEPTH16 little-endian, rowStride = W*2
    val pose: Pose,
    val hits: Map<Int, FloatArray>, // pixel index → analytic world hit (subsample)
    val w: Int, val h: Int,
  )

  /** Render one synthetic depth frame + analytic hits from orbit angle [ang]. */
  private fun renderFrame(ang: Float): OrbitFrame {
    val ex = DIST * sin(ang)
    val ez = DIST * cos(ang)
    // camera pose: yaw rotation about Y, camera at (ex, 0, ez), -Z toward origin
    val pose = Pose(floatArrayOf(ex, 0f, ez), floatArrayOf(0f, sin(ang / 2), 0f, cos(ang / 2)))
    // verify: pose.transformPoint(0,0,-dist) must land near the origin
    val check = pose.transformPoint(floatArrayOf(0f, 0f, -DIST))
    require(abs(check[0]) < 1e-4 && abs(check[2]) < 1e-4) { "orbit pose maths broken" }

    val depth = ByteArray(W * H * 2)
    val hits = HashMap<Int, FloatArray>()
    val bd = ByteBuffer.wrap(depth).order(ByteOrder.LITTLE_ENDIAN)
    val worldDir = FloatArray(3)
    var pi = 0
    for (y in 0 until H) {
      for (x in 0 until W) {
        val dx = (x + 0.5f - CX) / FX
        val dy = (y + 0.5f - CY) / FY
        // camera-space ray (dx, dy, -1) → world direction
        val cd = floatArrayOf(dx, dy, -1f)
        pose.rotateVector(cd, 0, worldDir, 0)
        // slab ray-march against the cube [-HALF, HALF]^3
        var tmin = 0f; var tmax = 10f
        val o = floatArrayOf(ex, 0f, ez)
        val d = worldDir
        var miss = false
        for (axis in 0 until 3) {
          val oo = o[axis]; val dd = d[axis]
          if (abs(dd) < 1e-9f) {
            if (oo < -HALF || oo > HALF) { miss = true; break }
            continue
          }
          var t1 = (-HALF - oo) / dd; var t2 = (HALF - oo) / dd
          if (t1 > t2) { val tt = t1; t1 = t2; t2 = tt }
          if (t1 > tmin) tmin = t1
          if (t2 < tmax) tmax = t2
        }
        if (miss || tmax < tmin || tmin <= 0f) { bd.putShort((x + y * W) * 2, 0); continue }
        val dLen = sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2])
        val zDepth = tmin / dLen // camera-space Z of the hit (matches fusion)
        // Round to nearest mm — real ARCore DEPTH16 quantizes by rounding, not
        // truncation (truncating here doubles the rms the stage reports).
        val mmQ = (zDepth * 1000f + 0.5f).toInt().coerceIn(1, 65535)
        bd.putShort((x + y * W) * 2, mmQ.toShort())
        // TRUE analytic surface hit every 8th pixel: built from the
        // UNQUANTIZED camera-space Z (zDepth) — the same parameterization the
        // back-projection read-back uses, so the stage's residual is exactly
        // the DEPTH16 quantization error (±0.5 mm → rms ≈ 0.29 mm).
        if ((pi++ and 7) == 0) {
          val hit = floatArrayOf(dx * zDepth, dy * zDepth, -zDepth)
          pose.transformPoint(hit, 0, hit, 0)
          hits[x + y * W] = hit
        }
      }
    }
    return OrbitFrame(depth, pose, hits, W, H)
  }

  /** Collision-free cell key on a 1 cm lattice, offset to allow negatives.
   *  Built from lattice INDICES. Never feed world coordinates through a
   *  second /0.01 here (the original world-coord variant made the NN search
   *  key mismatch every ground-truth bucket, so mesh-extraction reported
   *  rms = Float.MAX_VALUE). */
  private fun cellKeyI(xi: Int, yi: Int, zi: Int): Long =
      (xi + 4096).toLong() * 16_777_216L +
          (yi + 4096).toLong() * 4096L +
          (zi + 4096).toLong()

  /** Key decode twin of ScanFusion's 21-bit-per-axis voxel key packing. */
  private fun s21(raw: Int): Int = if (raw and 0x100000 != 0) raw - 0x200000 else raw

  /** Exact signed distance to the synthetic cube surface (negative inside). */
  private fun cubeDistance(x: Float, y: Float, z: Float): Float {
    val qx = abs(x) - HALF
    val qy = abs(y) - HALF
    val qz = abs(z) - HALF
    val ox = max(qx, 0f); val oy = max(qy, 0f); val oz = max(qz, 0f)
    val outside = sqrt(ox * ox + oy * oy + oz * oz)
    val inside = min(max(qx, max(qy, qz)), 0f)
    return outside + inside
  }

  // ── the staged self-test ──────────────────────────────────────────────────

  /**
   * Scoping block for one test stage. Deliberately NOT kotlin's `run { }`:
   * this object has a member [run], and member resolution beats the stdlib
   * top-level function — `run { ... }` inside here would recurse into [run]
   * forever (StackOverflowError → process death the moment the self-test
   * starts). Discovered the hard way on-device.
   */
  private inline fun stage(block: () -> Unit) = block()

  fun run(voxelMeters: Float = 0.005f, onLog: (String) -> Unit = {}): Report {
    val stages = ArrayList<Stage>()
    val vs = voxelMeters

    // ── stage 0: pose maths vs an independent rotation-matrix reference ─────
    stage {
      var sumSq = 0.0
      var maxE = 0.0
      var n = 0
      var maxPlace = 0f
      // sample directions in camera space (unit-ish, scaled to scene range)
      val dirs = arrayOf(
          floatArrayOf(0f, 0f, -1f), floatArrayOf(1f, 0f, -0.5f), floatArrayOf(0f, 1f, -0.5f),
          floatArrayOf(0.7f, 0.7f, -1f), floatArrayOf(-0.6f, 0.3f, -0.8f))
      for (k in 0 until 8) {
        val ang = k * (Math.PI.toFloat() / 4f)
        val ex = DIST * sin(ang); val ez = DIST * cos(ang)
        val pose = Pose(floatArrayOf(ex, 0f, ez), floatArrayOf(0f, sin(ang / 2), 0f, cos(ang / 2)))
        val hit = pose.transformPoint(floatArrayOf(0f, 0f, -DIST))
        maxPlace = maxOf(maxPlace, abs(hit[0]), abs(hit[2]))
        // Reference: rotation matrix built from the SAME quaternion, applied
        // by hand. ARCore's native Pose vs textbook R(q)·v + t — two
        // independent float paths, so the residual is a REAL measured
        // discrepancy (float32 noise), not a tautology.
        val qy = sin(ang / 2); val qw = cos(ang / 2)
        val r00 = 1f - 2f * qy * qy; val r01 = 0f;                      val r02 = 2f * qy * qw
        val r10 = 0f;                   val r11 = 1f;                   val r12 = 0f
        val r20 = -2f * qy * qw;        val r21 = 0f;                   val r22 = 1f - 2f * qy * qy
        for (d in dirs) {
          val v = floatArrayOf(d[0] * DIST, d[1] * DIST, d[2] * DIST)
          val a = pose.transformPoint(v)
          val bx = r00 * v[0] + r01 * v[1] + r02 * v[2] + ex
          val by = r10 * v[0] + r11 * v[1] + r12 * v[2]
          val bz = r20 * v[0] + r21 * v[1] + r22 * v[2] + ez
          val e = sqrt((a[0] - bx) * (a[0] - bx) + (a[1] - by) * (a[1] - by) + (a[2] - bz) * (a[2] - bz).toDouble()).toFloat()
          sumSq += (e * e).toDouble(); if (e > maxE) maxE = e.toDouble(); n++
        }
      }
      val rms = if (n == 0) 0.0 else sqrt(sumSq / n)
      val maxMm = maxOf(maxE, maxPlace.toDouble()) * 1000
      stages.add(Stage("orbit-pose", rms * 1000, maxMm,
          rms < 1e-5 && maxPlace < 1e-3f, "Pose vs rotation-matrix reference, 8 poses × ${dirs.size} rays"))
    }

    // ── stage 1: back-projection (intrinsics + pose round-trip) ─────────────
    stage {
      val frame = renderFrame(0f)
      var sumSq = 0.0; var maxE = 0.0; var n = 0
      for ((pix, gt) in frame.hits) {
        val u = pix % frame.w; val v = pix / frame.w
        val idx = (pix * 2)
        val mm = ((frame.depth[idx].toInt() and 0xFF) or
            ((frame.depth[idx + 1].toInt() and 0xFF) shl 8)) / 1000f
        val dx = (u + 0.5f - CX) / FX; val dy = (v + 0.5f - CY) / FY
        val c = floatArrayOf(dx * mm, dy * mm, -mm)
        frame.pose.transformPoint(c, 0, c, 0)
        val e = sqrt(
            ((c[0] - gt[0]) * (c[0] - gt[0]) +
            (c[1] - gt[1]) * (c[1] - gt[1]) +
            (c[2] - gt[2]) * (c[2] - gt[2])).toDouble())
        sumSq += e * e; if (e > maxE) maxE = e; n++
      }
      val rms = if (n == 0) 0.0 else sqrt(sumSq / n)
      // Gate = DEPTH16 quantization physics: mm rounding is uniform in
      // ±0.5 mm → rms 0.29 mm, max 0.5 mm; headroom for float noise only —
      // render and read-back use the identical camera-Z parameterization.
      stages.add(Stage("back-projection", rms * 1000, maxE * 1000,
          rms < 5e-4 && maxE < 1e-3,
          "$n px vs analytic surface — residual = DEPTH16 quantization (±0.5 mm)"))
    }

    // ── stage 2+3: real fusion integration + Surface-Nets extraction ───────
    var mesh: ScanFusion.MeshResult? = null
    var voxelCount = 0
    // raw TSDF field, captured before extraction (extraction doesn't modify
    // it, but the FIFO queue gives us the snapshot right after the 8 frames)
    var fieldKeys: LongArray? = null
    var fieldSdf: FloatArray? = null
    stage {
      val fusion = ScanFusion()
      fusion.voxelSizeMeters = vs
      fusion.reset()
      for (k in 0 until 8) {
        val f = renderFrame(k * (Math.PI.toFloat() / 4f))
        if (k > 0) Thread.sleep(50) // pace submissions: submit() drops frames
        // when the worker is ≥2 behind — without pacing, run-to-run timing
        // decides how many frames fuse and the mesh metrics aren't repeatable.
        fusion.submit(ScanFusion.DepthFrame(
            ByteBuffer.wrap(f.depth).order(ByteOrder.LITTLE_ENDIAN), f.w, f.h, f.w * 2, f.pose,
            FX, FY, CX, CY,
            null, null, null, 0, 0, 0, 0, 0, 1, 1, 1,
            FX, FY, CX, CY,
            null, 0))
      }
      // drain barrier: both callbacks run on the same worker queue, FIFO
      // after all frames. SDF field first, then the mesh.
      val latchF = Object()
      synchronized(latchF) {
        fusion.sdfFieldSnapshot { keys, sdf, _ ->
          synchronized(latchF) {
            fieldKeys = keys; fieldSdf = sdf
            @Suppress("NON_PUBLIC_CALL_FROM_PUBLIC_INLINE")
            latchF.notifyAll()
          }
        }
        var waited = 0L
        while (fieldSdf == null && waited < 15000L) {
          latchF.wait(100L)
          waited += 100L
        }
      }
      val latch = Object()
      synchronized(latch) {
        fusion.extractMesh { meshResult ->
          synchronized(latch) {
            mesh = meshResult
            voxelCount = 0 // filled via reflection-free path below
            @Suppress("NON_PUBLIC_CALL_FROM_PUBLIC_INLINE")
            latch.notifyAll()
          }
        }
        // wait until extraction delivered (or 15 s timeout)
        var waited = 0L
        while (mesh == null && waited < 15000L) {
          latch.wait(100L)
          waited += 100L
        }
      }
    }
    val m = mesh
    val integrationOk = m != null && m.vertexCount > 100

    // TSDF field vs analytic cube SDF — validates integration BEFORE meshing,
    // so a bad mesh-extraction number can be attributed to Surface Nets, not
    // to the fused field. Voxel centres decode from the same 21-bit key
    // packing ScanFusion uses internally.
    stage {
      val keys = fieldKeys
      val sdfs = fieldSdf
      if (keys == null || sdfs == null || keys.isEmpty()) {
        stages.add(Stage("fusion-integration", 0.0, 0.0, false, "no TSDF field captured"))
      } else {
        var sumSq = 0.0; var maxE = 0.0; var n = 0
        for (i in keys.indices) {
          val key = keys[i]
          val xi = s21((key shr 42).toInt())
          val yi = s21(((key shr 21) and 0x1FFFFF).toInt())
          val zi = s21((key and 0x1FFFFF).toInt())
          val dTrue = cubeDistance((xi + 0.5f) * vs, (yi + 0.5f) * vs, (zi + 0.5f) * vs)
          // zero-crossing neighborhood only (|d| ≤ 0.5 voxel): the cells
          // Surface Nets turns into vertices. Ray-space TSDF values inflate
          // with obliquity (1/cosθ) away from the surface — comparing deeper
          // into the band would measure that known bias, not integration
          // health. (abs: interior voxels are negative in this convention.)
          if (abs(dTrue) > 0.5f * vs) continue
          // SIGN: ScanFusion's TSDF is (t − z) — negative in free space,
          // positive inside the solid — the flip of cubeDistance (negative
          // inside). Compare against the negated analytic distance.
          val e = abs(sdfs[i] + dTrue)
          sumSq += (e * e).toDouble(); if (e > maxE) maxE = e.toDouble(); n++
        }
        val rms = if (n == 0) 0.0 else sqrt(sumSq / n)
        stages.add(Stage("fusion-integration", rms * 1000, maxE * 1000,
            integrationOk && rms < SDF_FIELD_RMS_GATE,
            "$n zero-crossing voxels (±${0.5f * vs * 1000} mm) vs analytic cube SDF"))
      }
    }

    if (m == null || m.vertexCount == 0) {
      stages.add(Stage("mesh-extraction", 0.0, 0.0, false, "no mesh extracted"))
      return Report(stages, false, (vs * 1000).toDouble(), 0, 0)
    }

    // ── stage 4: mesh vs analytic surface (dense NN) ─────────────────────────
    stage {
      // dense analytic samples: 33×33 per face
      val gt = ArrayList<FloatArray>()
      val gN = 32
      for (a in 0..gN) {
        for (bb in 0..gN) {
          val u = -HALF + a * (2 * HALF) / gN
          val w2 = -HALF + bb * (2 * HALF) / gN
          gt.add(floatArrayOf(-HALF, u, w2)); gt.add(floatArrayOf(HALF, u, w2))
          gt.add(floatArrayOf(u, -HALF, w2)); gt.add(floatArrayOf(u, HALF, w2))
          gt.add(floatArrayOf(u, w2, -HALF)); gt.add(floatArrayOf(u, w2, HALF))
        }
      }
      // uniform grid NN (1 cm cells) — keys built from lattice indices
      val grid = HashMap<Long, MutableList<FloatArray>>()
      for (g in gt) {
        val k = cellKeyI((g[0] / 0.01).toInt(), (g[1] / 0.01).toInt(), (g[2] / 0.01).toInt())
        grid.getOrPut(k) { ArrayList() }.add(g)
      }
      var sumSq = 0.0; var maxE = 0.0; var n = 0
      for (i in 0 until m.vertexCount) {
        val x = m.positions[i * 3]; val y = m.positions[i * 3 + 1]; val z = m.positions[i * 3 + 2]
        var best = Float.MAX_VALUE
        val cx = (x / 0.01).toInt(); val cy = (y / 0.01).toInt(); val cz = (z / 0.01).toInt()
        for (dx in -2..2) for (dy in -2..2) for (dz in -2..2) {
          val k = cellKeyI(cx + dx, cy + dy, cz + dz)
          val bucket = grid[k] ?: continue
          for (g in bucket) {
            val e = (g[0] - x) * (g[0] - x) + (g[1] - y) * (g[1] - y) + (g[2] - z) * (g[2] - z)
            if (e < best) best = e
          }
        }
        val e = sqrt(best.toDouble())
        sumSq += e * e; if (e > maxE) maxE = e; n++
      }
      val rms = if (n == 0) 0.0 else sqrt(sumSq / n)
      stages.add(Stage("mesh-extraction", rms * 1000, maxE * 1000,
          rms < 2f * vs * 1000, "${m.vertexCount} verts / ${m.triangleCount} tris vs analytic cube"))
    }

    // ── stage 5: codec round-trip (STM1 losslessness) ────────────────────────
    stage {
      // re-parse the blob with a local reader and compare against the arrays
      val blob = StructuraCapturePluginAccess.encodeForTest(m)
      val bd = ByteBuffer.wrap(blob).order(ByteOrder.LITTLE_ENDIAN)
      val magic = bd.int; var o = 4
      val vCount = bd.int; o += 4
      val iCount = bd.int; o += 4
      val flags = bd.int; o += 4
      var ok = magic == 0x53544D31 && vCount == m.vertexCount && iCount == m.indices.size
      var maxE = 0.0
      for (i in 0 until vCount * 3) {
        val v = bd.getFloat(o); o += 4
        val e = abs(v - m.positions[i]); if (e > maxE) maxE = e.toDouble()
      }
      if (flags and 0x1 != 0) o += vCount * 12
      if (flags and 0x2 != 0) o += vCount * 4
      for (i in 0 until iCount) {
        val idx = bd.getInt(o); o += 4
        if (idx != m.indices[i]) ok = false
      }
      stages.add(Stage("codec-roundtrip", maxE, maxE, ok && maxE == 0.0,
          "STM1 ${blob.size} bytes, lossless re-parse"))
    }

    // ── stage 6: point-cloud surface fidelity ─────────────────────────────────
    stage {
      val cloudBlob = StructuraCapturePluginAccess.cloudForTest(m)
      val bd = ByteBuffer.wrap(cloudBlob).order(ByteOrder.LITTLE_ENDIAN)
      val magic = bd.int
      val pCount = bd.int
      val flags = bd.int
      var sumSq = 0.0; var maxE = 0.0; var n = 0
      for (i in 0 until pCount) {
        val x = bd.float; val y = bd.float; val z = bd.float
        // STC1 points are TSDF voxel centres, so they scatter across the
        // ±trunc band around the surface — |distance to the cube| is the
        // honest metric (uniform band → rms ≈ trunc/√3 ≈ 5.8 mm here).
        val d = abs(cubeDistance(x, y, z))
        sumSq += (d * d).toDouble(); if (d > maxE) maxE = d.toDouble(); n++
      }
      val rms = if (n == 0) 0.0 else sqrt(sumSq / n)
      stages.add(Stage("point-cloud", rms * 1000, maxE * 1000,
          magic == 0x53544331 && pCount > 0 && rms < POINT_CLOUD_RMS_GATE,
          "${cloudBlob.size} bytes, $pCount points, rms distance to cube surface"))
    }

    val passed = stages.all { it.pass }
    val report = Report(stages, passed, (vs * 1000).toDouble(), m.vertexCount, m.triangleCount)
    onLog("self-test ${if (passed) "PASSED" else "FAILED"}: rms ${stages.lastOrNull { it.name == "mesh-extraction" }?.rmsMm ?: -1.0}mm")
    return report
  }
}

/** Test seam so the self-test can exercise the plugin's encoders. */
object StructuraCapturePluginAccess {
  fun encodeForTest(m: ScanFusion.MeshResult): ByteArray =
      StructuraCapturePlugin.encodeStm1(m.positions, m.normals, m.indices, m.colors)

  fun cloudForTest(m: ScanFusion.MeshResult): ByteArray =
      StructuraCapturePlugin.encodeStc1(m.positions, m.colors)
}
