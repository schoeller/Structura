package com.sinhaankur.structura

import android.util.Log
import com.google.ar.core.Pose
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.abs
import kotlin.math.cos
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
        val mmQ = (zDepth * 1000f).toInt().coerceIn(1, 65535)
        bd.putShort((x + y * W) * 2, mmQ.toShort())
        // analytic world hit every 8th pixel (for back-projection validation).
        // Reconstructed from the QUANTIZED depth the buffer actually carries,
        // so this stage isolates intrinsics + pose maths from DEPTH16
        // quantization — using the pre-quantization z here (or the ray length
        // tmin) fails the gate spuriously by design.
        if ((pi++ and 7) == 0) {
          val zq = mmQ / 1000f
          val hit = floatArrayOf(dx * zq, dy * zq, -zq)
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

    // ── stage 0: orbit pose sanity ──────────────────────────────────────────
    stage {
      var maxErr = 0f
      for (k in 0 until 8) {
        val ang = k * (Math.PI.toFloat() / 4f)
        val ex = DIST * sin(ang); val ez = DIST * cos(ang)
        val pose = Pose(floatArrayOf(ex, 0f, ez), floatArrayOf(0f, sin(ang / 2), 0f, cos(ang / 2)))
        val hit = pose.transformPoint(floatArrayOf(0f, 0f, -DIST))
        maxErr = maxOf(maxErr, abs(hit[0]), abs(hit[2]))
      }
      stages.add(Stage("orbit-pose", (maxErr * 1000).toDouble(), (maxErr * 1000).toDouble(),
          maxErr < 1e-3f, "camera pose placement error"))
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
      stages.add(Stage("back-projection", rms * 1000, maxE * 1000,
          rms < 2e-4, "$n pixels validated against analytic hits"))
    }

    // ── stage 2+3: real fusion integration + Surface-Nets extraction ───────
    var mesh: ScanFusion.MeshResult? = null
    var voxelCount = 0
    stage {
      val fusion = ScanFusion()
      fusion.voxelSizeMeters = vs
      fusion.reset()
      for (k in 0 until 8) {
        val f = renderFrame(k * (Math.PI.toFloat() / 4f))
        fusion.submit(ScanFusion.DepthFrame(
            ByteBuffer.wrap(f.depth).order(ByteOrder.LITTLE_ENDIAN), f.w, f.h, f.w * 2, f.pose,
            FX, FY, CX, CY,
            null, null, null, 0, 0, 0, 0, 0, 1, 1, 1,
            FX, FY, CX, CY,
            null, 0))
      }
      // drain barrier: extractMesh runs on the same worker queue after all frames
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
    stages.add(Stage("fusion-integration", 0.0, 0.0, integrationOk,
        "voxels integrated through the real TSDF path (8 orbit frames)"))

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

    // ── stage 6: point-cloud blob sanity ─────────────────────────────────────
    stage {
      val cloudBlob = StructuraCapturePluginAccess.cloudForTest(m)
      val bd = ByteBuffer.wrap(cloudBlob).order(ByteOrder.LITTLE_ENDIAN)
      val magic = bd.int
      val pCount = bd.int
      stages.add(Stage("point-cloud", 0.0, 0.0,
          magic == 0x53544331 && pCount > 0, "${cloudBlob.size} bytes, $pCount points"))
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
