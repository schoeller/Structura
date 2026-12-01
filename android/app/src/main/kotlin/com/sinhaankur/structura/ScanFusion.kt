package com.sinhaankur.structura

import android.os.Handler
import android.os.HandlerThread
import android.util.Log
import com.google.ar.core.Pose
import java.nio.ByteBuffer
import java.util.concurrent.atomic.AtomicInteger
import kotlin.math.floor
import kotlin.math.sqrt

/**
 * ScanFusion — TSDF-style voxel integration + Surface-Nets mesh extraction.
 *
 * The GL render thread copies each DEPTH16 image + CPU camera image (YUV) +
 * camera pose/intrinsics and hands the copies to [submit]; a dedicated worker
 * thread fuses them into a voxel grid:
 *
 *  - **TSDF**: for each valid depth pixel, voxels within a ±2-voxel band along
 *    the camera ray get a running weighted average of signed distance
 *    (t − z_measured, metres; negative = toward the camera = empty space,
 *    positive = behind the surface = solid). Multi-view refinement for free.
 *  - **Colour**: the surface sample's YUV→RGB is averaged into every voxel the
 *    ray band touches.
 *
 * `finish()` extracts a triangle mesh via **Surface Nets** over the SDF field:
 * one vertex per sign-changing cell (average of edge zero-crossings), quads
 * bridging adjacent cells, vertex normals from the SDF gradient, triangle
 * winding oriented against the gradient. The coloured point cloud (voxel
 * centres) ships alongside for point export/heatmap.
 *
 * Frames are dropped when the worker is behind. All grid state lives on the
 * worker thread.
 */
class ScanFusion {

  interface ProgressListener {
    /** Called on the MAIN thread, throttled. Coverage is 0..1 against a budget.
     *  frameMsAvg/Max are per-frame fusion times (ms) — the data behind the
     *  compute-acceleration decision (docs/COMPUTE-ACCELERATION.md). */
    fun onProgress(coverage: Double, vertexCount: Int, frameMsAvg: Float, frameMsMax: Float)
  }

  /** One copied DEPTH16 frame + camera-image copies + everything to fuse. */
  class DepthFrame(
    val depth: ByteBuffer,
    val width: Int,
    val height: Int,
    val rowStride: Int,
    val pose: Pose,
    val fx: Float,
    val fy: Float,
    val cx: Float,
    val cy: Float,
    val camY: ByteBuffer?,
    val camU: ByteBuffer?,
    val camV: ByteBuffer?,
    val camW: Int,
    val camH: Int,
    val camYRow: Int,
    val camURow: Int,
    val camVRow: Int,
    val camYPix: Int,
    val camUPix: Int,
    val camVPix: Int,
    val camFx: Float,
    val camFy: Float,
    val camCx: Float,
    val camCy: Float,
    val conf: ByteBuffer?, // raw-depth confidence (8-bit/px); null → no gating
    val confRow: Int,
  )

  /** TSDF voxel: running weighted SDF + averaged colour. */
  private class Voxel {
    var sdf = 0f
    var weight = 0f
    var r = 0f
    var g = 0f
    var b = 0f
  }

  @Volatile var voxelSizeMeters = 0.03f
  @Volatile var minDepthMeters = 0.2f
  @Volatile var maxDepthMeters = 12f
  @Volatile private var listener: ProgressListener? = null
  @Volatile private var snapshotListener: ((FloatArray, Int) -> Unit)? = null

  private val thread = HandlerThread("structura-fusion").apply { start() }
  private val handler = Handler(thread.looper)
  private val pending = AtomicInteger(0)
  private val voxels = HashMap<Long, Voxel>() // worker-thread only

  private var minXI = Int.MAX_VALUE; private var maxXI = Int.MIN_VALUE
  private var minYI = Int.MAX_VALUE; private var maxYI = Int.MIN_VALUE
  private var minZI = Int.MAX_VALUE; private var maxZI = Int.MIN_VALUE

  private val coverageBudget = 250_000
  private val hardCap = 1_500_000
  private val maxWeight = 25f
  private var framesSinceProgress = 0
  private var framesSinceSnapshot = 0

  // Per-frame fusion timing (ms) — the measurement behind the compute-
  // acceleration decision (docs/COMPUTE-ACCELERATION.md). Frame budget is
  // ~33 ms; act only if avgFrameMs approaches it on slow devices.
  var lastFrameMs = 0f
    private set
  var avgFrameMs = 0f
    private set
  var maxFrameMs = 0f
    private set
  @Volatile var lastExtractMs = 0f
    private set

  fun setProgressListener(l: ProgressListener?) {
    listener = l
  }

  fun setSnapshotListener(l: ((FloatArray, Int) -> Unit)?) {
    snapshotListener = l
  }

  fun submit(frame: DepthFrame) {
    if (pending.get() >= 2) return
    pending.incrementAndGet()
    handler.post { process(frame) }
  }

  // ── integration ──────────────────────────────────────────────────────────

  private fun process(f: DepthFrame) {
    val t0 = System.nanoTime()
    try {
      val vs = voxelSizeMeters
      val trunc = vs * 2f
      val step = vs * 0.5f
      val p = FloatArray(3)
      var v = 0
      while (v < f.height) {
        var u = 0
        while (u < f.width) {
          val i = v * f.rowStride + u * 2
          val mm = (f.depth.get(i).toInt() and 0xFF) or
              ((f.depth.get(i + 1).toInt() and 0xFF) shl 8)
          if (mm >= minDepthMeters * 1000 && mm <= maxDepthMeters * 1000) {
            // Confidence gating: ARCore documents ≥128 as trustworthy. Motion
            // smear and depth holes are exactly what this filters out.
            if (f.conf != null) {
              val c = f.conf.get(v * f.confRow + u).toInt() and 0xFF
              if (c < 128) { u += 2; continue }
            }
            val z = mm / 1000f
            val dx = (u + 0.5f - f.cx) / f.fx
            val dy = (v + 0.5f - f.cy) / f.fy

            // Surface normal from the local depth gradient → angle weight.
            // Grazing samples (surface near-parallel to the view ray) are the
            // ones that smear into slabs on curved surfaces — weight them by
            // |cos(ray · normal)| and drop the worst.
            val wInc: Float
            val zr = depthAtOrNull(f, u + 1, v) ?: depthAtOrNull(f, u - 1, v)
            val zd = depthAtOrNull(f, u, v + 1) ?: depthAtOrNull(f, u, v - 1)
            if (zr == null || zd == null ||
                kotlin.math.abs(zr - z) > 0.06f || kotlin.math.abs(zd - z) > 0.06f) {
              wInc = 1f // depth edge — gradient unreliable, keep but unweighted
            } else {
              val ax = (u + 1.5f - f.cx) / f.fx * zr
              val ay = (v + 0.5f - f.cy) / f.fy * zr
              val az = -zr
              val bx = (u + 0.5f - f.cx) / f.fx * zd
              val by = (v + 1.5f - f.cy) / f.fy * zd
              val bz = -zd
              val px = dx * z; val py = dy * z; val pz = -z
              val e1x = ax - px; val e1y = ay - py; val e1z = az - pz
              val e2x = bx - px; val e2y = by - py; val e2z = bz - pz
              var nx = e1y * e2z - e1z * e2y
              var ny = e1z * e2x - e1x * e2z
              var nz = e1x * e2y - e1y * e2x
              val nl = kotlin.math.sqrt(nx * nx + ny * ny + nz * nz)
              if (nl < 1e-9f) { u += 2; continue }
              nx /= nl; ny /= nl; nz /= nl
              val rl = kotlin.math.sqrt(dx * dx + dy * dy + 1f)
              val cosv = kotlin.math.abs(
                  (nx * dx + ny * dy - nz) / rl)
              if (cosv < 0.15f) { u += 2; continue } // grazing — drop
              wInc = cosv
            }

            // colour sample at the surface point (once per pixel)
            var r = 0.72f; var g = 0.74f; var b = 0.78f
            var haveColour = false
            val camY = f.camY
            if (camY != null) {
              // Pinhole projection into the camera image: offset from the
              // principal point is focal * ray-direction — NOT scaled by
              // depth. The previous z factor drifted the sample pixel
              // linearly with distance and destroyed the colours.
              val uc = (f.camCx + dx * f.camFx).toInt()
              val vc = (f.camCy + dy * f.camFy).toInt()
              if (uc in 0 until f.camW && vc in 0 until f.camH) {
                val yv = camY.get(vc * f.camYRow + uc * f.camYPix).toInt() and 0xFF
                val uu = (f.camU!!.get((vc / 2) * f.camURow + (uc / 2) * f.camUPix).toInt() and 0xFF) - 128
                val vv = (f.camV!!.get((vc / 2) * f.camVRow + (uc / 2) * f.camVPix).toInt() and 0xFF) - 128
                r = (yv + 1.402f * vv).coerceIn(0f, 255f) / 255f
                g = (yv - 0.344136f * uu - 0.714136f * vv).coerceIn(0f, 255f) / 255f
                b = (yv + 1.772f * uu).coerceIn(0f, 255f) / 255f
                haveColour = true
              }
            }
            // Projective TSDF band along the pixel ray around the surface.
            // sdf = t − z keeps the convention: negative toward the camera
            // (empty space), positive behind the surface (solid).
            var t = (z - trunc).coerceAtLeast(0.15f)
            while (t <= z + trunc) {
              p[0] = dx * t; p[1] = dy * t; p[2] = -t
              f.pose.transformPoint(p, 0, p, 0) // in-place → world
              integrate(p[0], p[1], p[2], vs, t - z, wInc, r, g, b, haveColour)
              t += step
            }
          }
          u += 2
        }
        v += 2
      }
      maybeEmitProgress()
      maybeEmitSnapshot()
    } catch (t: Throwable) {
      // The worker must never kill the app: a bad frame is dropped, logged,
      // and scanning continues. (Uncaught throwables on a HandlerThread take
      // the process down — that's how the first self-test release crashed.)
      Log.e("ScanFusion", "frame integration failed: ${t.javaClass.simpleName}: ${t.message}")
    } finally {
      pending.decrementAndGet()
      lastFrameMs = (System.nanoTime() - t0) / 1e6f
      avgFrameMs = if (avgFrameMs == 0f) lastFrameMs else avgFrameMs + 0.2f * (lastFrameMs - avgFrameMs)
      if (lastFrameMs > maxFrameMs) maxFrameMs = lastFrameMs
    }
  }

  private fun depthAtOrNull(f: DepthFrame, u: Int, v: Int): Float? {
    if (u < 0 || v < 0 || u >= f.width || v >= f.height) return null
    val i = v * f.rowStride + u * 2
    val mm = (f.depth.get(i).toInt() and 0xFF) or
        ((f.depth.get(i + 1).toInt() and 0xFF) shl 8)
    return if (mm >= minDepthMeters * 1000 && mm <= maxDepthMeters * 1000) mm / 1000f else null
  }

  private fun integrate(
    x: Float, y: Float, z: Float, vs: Float,
    sdf: Float, wInc: Float, r: Float, g: Float, b: Float, haveColour: Boolean,
  ) {
    if (voxels.size > hardCap) return
    val xi = floor(x / vs).toInt()
    val yi = floor(y / vs).toInt()
    val zi = floor(z / vs).toInt()
    val key = keyFromIndices(xi, yi, zi)
    val v = voxels[key]
    if (v == null) {
      val n = Voxel()
      n.sdf = sdf
      n.weight = wInc.coerceAtLeast(0.5f)
      if (haveColour) { n.r = r; n.g = g; n.b = b }
      voxels[key] = n
      if (xi < minXI) minXI = xi; if (xi > maxXI) maxXI = xi
      if (yi < minYI) minYI = yi; if (yi > maxYI) maxYI = yi
      if (zi < minZI) minZI = zi; if (zi > maxZI) maxZI = zi
    } else {
      val wNew = (v.weight + wInc).coerceAtMost(maxWeight)
      v.sdf = (v.sdf * v.weight + sdf * wInc) / wNew
      if (haveColour) {
        v.r = (v.r * v.weight + r * wInc) / wNew
        v.g = (v.g * v.weight + g * wInc) / wNew
        v.b = (v.b * v.weight + b * wInc) / wNew
      }
      v.weight = wNew
    }
  }

  // ── key encoding: 21 bits per axis, sign-extended on decode ──────────────

  private fun keyFromIndices(xi: Int, yi: Int, zi: Int): Long =
      ((xi and 0x1FFFFF).toLong() shl 42) or
          ((yi and 0x1FFFFF).toLong() shl 21) or
          (zi and 0x1FFFFF).toLong()

  private fun signed21(raw: Int): Int =
      if (raw and 0x100000 != 0) raw - 0x200000 else raw

  private fun voxelAt(xi: Int, yi: Int, zi: Int): Voxel? =
      voxels[keyFromIndices(xi, yi, zi)]

  // ── progress + preview ───────────────────────────────────────────────────

  private fun maybeEmitProgress() {
    if (++framesSinceProgress < 12) return
    framesSinceProgress = 0
    val l = listener ?: return
    val n = voxels.size
    Handler(android.os.Looper.getMainLooper()).post {
      l.onProgress((n.toDouble() / coverageBudget).coerceAtMost(1.0), n, avgFrameMs, maxFrameMs)
    }
  }

  private fun maybeEmitSnapshot() {
    if (++framesSinceSnapshot < 30) return
    framesSinceSnapshot = 0
    val l = snapshotListener ?: return
    val n = voxels.size
    if (n == 0) return
    val stride = if (n > previewBudget) n / previewBudget else 1
    val out = FloatArray((n / stride + 1) * 6)
    var i = 0
    var seen = 0
    val vs = voxelSizeMeters
    for ((key, v) in voxels) {
      if (stride > 1) {
        seen++
        if (seen % stride != 0) continue
      }
      if (i + 6 > out.size) break
      val xi = signed21((key shr 42).toInt()) + 0.5f
      val yi = signed21(((key shr 21) and 0x1FFFFF).toInt()) + 0.5f
      val zi = signed21((key and 0x1FFFFF).toInt()) + 0.5f
      out[i++] = xi * vs
      out[i++] = yi * vs
      out[i++] = zi * vs
      out[i++] = v.r; out[i++] = v.g; out[i++] = v.b
    }
    val count = i / 6
    if (count > 0) l(out, count)
  }

  private val previewBudget = 300_000

  // ── extraction (Surface Nets) ────────────────────────────────────────────

  /** Surface Nets result: positions, normals, colours, triangle indices. */
  class MeshResult(
    val positions: FloatArray,
    val normals: FloatArray,
    val colors: ByteArray,
    val indices: IntArray,
  ) {
    val vertexCount get() = positions.size / 3
    val triangleCount get() = indices.size / 3
  }

  /**
   * Extract the mesh from the SDF field. [onReady] runs ON THE WORKER THREAD.
   * Cells with any absent/zero-weight corner are skipped, so unobserved space
   * stays open.
   */
  fun extractMesh(onReady: (MeshResult) -> Unit) {
    handler.post {
      // Extraction runs on this worker; a failure here must degrade (empty
      // result) rather than escape the thread and kill the process.
      val t0 = System.nanoTime()
      val result = try {
        extract()
      } catch (t: Throwable) {
        Log.e("ScanFusion", "mesh extraction failed: ${t.javaClass.simpleName}: ${t.message}")
        MeshResult(FloatArray(0), FloatArray(0), ByteArray(0), IntArray(0))
      }
      lastExtractMs = (System.nanoTime() - t0) / 1e6f
      onReady(result)
    }
  }

  // corner c of a cell: x bit0, y bit1, z bit2 of c
  private val CORNER_EDGES = intArrayOf(
      0, 1, 2, 3, 4, 5, 6, 7, // x edges
      0, 2, 1, 3, 4, 6, 5, 7, // y edges
      0, 4, 1, 5, 2, 6, 3, 7  // z edges
  )

  private fun extract(): MeshResult {
    val vs = voxelSizeMeters
    if (voxels.isEmpty || minXI > maxXI || minYI > maxYI || minZI > maxZI) {
      return MeshResult(FloatArray(0), FloatArray(0), ByteArray(0), IntArray(0))
    }

    val cellVert = HashMap<Long, Int>()
    val positions = ArrayList<Float>(voxels.size * 3)
    val colors = ArrayList<Byte>(voxels.size * 4)
    val corners = arrayOfNulls<Voxel>(8)

    fun cornerPos(c: Int, xi: Int, yi: Int, zi: Int, out: FloatArray) {
      out[0] = (xi + (c and 1)) * vs
      out[1] = (yi + (c shr 1 and 1)) * vs
      out[2] = (zi + (c shr 2 and 1)) * vs
    }

    // PASS 1 — one vertex per sign-changing cell
    var xi = minXI
    while (xi < maxXI) {
      var yi = minYI
      while (yi < maxYI) {
        var zi = minZI
        while (zi < maxZI) {
          var valid = true
          var neg = 0
          for (c in 0 until 8) {
            val v = voxelAt(xi + (c and 1), yi + (c shr 1 and 1), zi + (c shr 2 and 1))
            corners[c] = v
            if (v == null || v.weight <= 0f) { valid = false; break }
            if (v.sdf < 0f) neg++
          }
          if (valid && neg in 1..7) {
            // vertex = average of zero crossings along the 12 edges
            var px = 0f; var py = 0f; var pz = 0f; var n = 0
            var rS = 0f; var gS = 0f; var bS = 0f
            for (c in 0 until 8) {
              val cv = corners[c]!!
              rS += cv.r; gS += cv.g; bS += cv.b
            }
            var e = 0
            while (e < CORNER_EDGES.size) {
              val a = CORNER_EDGES[e]; val b = CORNER_EDGES[e + 1]
              val va = corners[a]!!; val vb = corners[b]!!
              if ((va.sdf < 0f) != (vb.sdf < 0f)) {
                val t = (va.sdf / (va.sdf - vb.sdf)).coerceIn(0f, 1f)
                val pa = FloatArray(3); val pb = FloatArray(3)
                cornerPos(a, xi, yi, zi, pa)
                cornerPos(b, xi, yi, zi, pb)
                px += pa[0] + t * (pb[0] - pa[0])
                py += pa[1] + t * (pb[1] - pa[1])
                pz += pa[2] + t * (pb[2] - pa[2])
                n++
              }
              e += 2
            }
            if (n > 0) {
              cellVert[keyFromIndices(xi, yi, zi)] = positions.size / 3
              positions.add(px / n); positions.add(py / n); positions.add(pz / n)
              colors.add((rS / 8f * 255f).toInt().coerceIn(0, 255).toByte())
              colors.add((gS / 8f * 255f).toInt().coerceIn(0, 255).toByte())
              colors.add((bS / 8f * 255f).toInt().coerceIn(0, 255).toByte())
              colors.add(255.toByte())
            }
          }
          zi++
        }
        yi++
      }
      xi++
    }

    // PASS 2 — vertex normals from the SDF gradient (central differences)
    val normals = FloatArray(positions.size)
    fun gradNormal(x: Float, y: Float, z: Float, out: FloatArray): Boolean {
      val d = vs
      fun s(dx: Float, dy: Float, dz: Float): Float? =
          voxelAt(floor((x + dx) / vs).toInt(), floor((y + dy) / vs).toInt(),
              floor((z + dz) / vs).toInt())?.sdf
      val px = s(d, 0f, 0f); val nx = s(-d, 0f, 0f)
      val py = s(0f, d, 0f); val ny = s(0f, -d, 0f)
      val pz = s(0f, 0f, d); val nz = s(0f, 0f, -d)
      if (px == null || nx == null || py == null || ny == null || pz == null || nz == null) {
        return false
      }
      var gx = px - nx; var gy = py - ny; var gz = pz - nz
      val len = sqrt(gx * gx + gy * gy + gz * gz)
      if (len < 1e-9f) return false
      out[0] = gx / len; out[1] = gy / len; out[2] = gz / len
      return true
    }

    for (i in 0 until positions.size / 3) {
      val gn = FloatArray(3)
      if (gradNormal(positions[i * 3], positions[i * 3 + 1], positions[i * 3 + 2], gn)) {
        normals[i * 3] = gn[0]; normals[i * 3 + 1] = gn[1]; normals[i * 3 + 2] = gn[2]
      }
    }

    // PASS 3 — quads between the 4 cells sharing a face, per axis, with
    // winding oriented against the SDF gradient
    val indices = ArrayList<Int>()
    fun emitQuad(v0: Int, v1: Int, v2: Int, v3: Int) {
      // geometric normal of (v0,v1,v2)
      val ax = positions[v1 * 3] - positions[v0 * 3]
      val ay = positions[v1 * 3 + 1] - positions[v0 * 3 + 1]
      val az = positions[v1 * 3 + 2] - positions[v0 * 3 + 2]
      val bx = positions[v2 * 3] - positions[v0 * 3]
      val by = positions[v2 * 3 + 1] - positions[v0 * 3 + 1]
      val bz = positions[v2 * 3 + 2] - positions[v0 * 3 + 2]
      val gx = ay * bz - az * by; val gy = az * bx - ax * bz; val gz = ax * by - ay * bx
      // dot with vertex normal (fallback: keep as-is)
      val dot = gx * normals[v0 * 3] + gy * normals[v0 * 3 + 1] + gz * normals[v0 * 3 + 2]
      if (dot < 0f) {
        indices.addAll(listOf(v0, v2, v1, v0, v3, v2))
      } else {
        indices.addAll(listOf(v0, v1, v2, v0, v2, v3))
      }
    }

    fun hasVertex(x: Int, y: Int, z: Int): Int? = cellVert[keyFromIndices(x, y, z)]

    xi = minXI + 1
    while (xi < maxXI) {
      var yi = minYI + 1
      while (yi < maxYI) {
        var zi = minZI + 1
        while (zi < maxZI) {
          val v000 = hasVertex(xi, yi, zi)
          if (v000 != null) {
            // X-axis quad: cells (x..x, y-1..y, z-1..z) — bridging plane ⊥ X
            val vX0 = hasVertex(xi, yi - 1, zi - 1)
            val vX1 = hasVertex(xi, yi, zi - 1)
            val vX2 = hasVertex(xi, yi, zi)
            val vX3 = hasVertex(xi, yi - 1, zi)
            if (vX0 != null && vX1 != null && vX2 != null && vX3 != null) {
              emitQuad(vX0, vX1, vX2, vX3)
            }
            // Y-axis quad: bridging plane ⊥ Y
            val vY0 = hasVertex(xi - 1, yi, zi - 1)
            val vY1 = hasVertex(xi, yi, zi - 1)
            val vY2 = hasVertex(xi, yi, zi)
            val vY3 = hasVertex(xi - 1, yi, zi)
            if (vY0 != null && vY1 != null && vY2 != null && vY3 != null) {
              emitQuad(vY0, vY1, vY2, vY3)
            }
            // Z-axis quad: bridging plane ⊥ Z
            val vZ0 = hasVertex(xi - 1, yi - 1, zi)
            val vZ1 = hasVertex(xi, yi - 1, zi)
            val vZ2 = hasVertex(xi, yi, zi)
            val vZ3 = hasVertex(xi - 1, yi, zi)
            if (vZ0 != null && vZ1 != null && vZ2 != null && vZ3 != null) {
              emitQuad(vZ0, vZ1, vZ2, vZ3)
            }
          }
          zi++
        }
        yi++
      }
      xi++
    }

    Log.w("ScanFusion", "extract: ${positions.size / 3} verts, ${indices.size / 3} tris")
    return MeshResult(
        positions.toFloatArray(), normals, colors.toByteArray(), indices.toIntArray())
  }

  // ── point cloud + lifecycle ──────────────────────────────────────────────

  /**
   * Snapshot the fused cloud (voxel centres + averaged colours) for the STC1
   * blob. [onPacked] runs ON THE WORKER THREAD.
   */
  fun pack(onPacked: (FloatArray, ByteArray) -> Unit) {
    handler.post {
      try {
        val n = voxels.size
        val positions = FloatArray(n * 3)
        val colors = ByteArray(n * 4)
        val vs = voxelSizeMeters
        var i = 0
        for ((key, v) in voxels) {
          val xi = (signed21((key shr 42).toInt()) + 0.5f) * vs
          val yi = (signed21(((key shr 21) and 0x1FFFFF).toInt()) + 0.5f) * vs
          val zi = (signed21((key and 0x1FFFFF).toInt()) + 0.5f) * vs
          positions[i * 3] = xi
          positions[i * 3 + 1] = yi
          positions[i * 3 + 2] = zi
          colors[i * 4] = (v.r * 255f).toInt().coerceIn(0, 255).toByte()
          colors[i * 4 + 1] = (v.g * 255f).toInt().coerceIn(0, 255).toByte()
          colors[i * 4 + 2] = (v.b * 255f).toInt().coerceIn(0, 255).toByte()
          colors[i * 4 + 3] = 255.toByte()
          i++
        }
        onPacked(positions, colors)
      } catch (t: Throwable) {
        Log.e("ScanFusion", "cloud packing failed: ${t.javaClass.simpleName}: ${t.message}")
      }
    }
  }

  /**
   * Raw TSDF field as parallel (keys, sdf, weight) arrays; [onField] runs ON
   * THE WORKER THREAD, FIFO after any queued frames. Diagnostics/self-test
   * only — not part of the capture path.
   */
  fun sdfFieldSnapshot(onField: (LongArray, FloatArray, FloatArray) -> Unit) {
    handler.post {
      try {
        val n = voxels.size
        val keys = LongArray(n)
        val sdfs = FloatArray(n)
        val weights = FloatArray(n)
        var i = 0
        for ((key, v) in voxels) {
          keys[i] = key
          sdfs[i] = v.sdf
          weights[i] = v.weight
          i++
        }
        onField(keys, sdfs, weights)
      } catch (t: Throwable) {
        Log.e("ScanFusion", "sdf snapshot failed: ${t.javaClass.simpleName}: ${t.message}")
      }
    }
  }

  fun reset() {
    handler.post {
      voxels.clear()
      minXI = Int.MAX_VALUE; maxXI = Int.MIN_VALUE
      minYI = Int.MAX_VALUE; maxYI = Int.MIN_VALUE
      minZI = Int.MAX_VALUE; maxZI = Int.MIN_VALUE
      framesSinceProgress = 0
      framesSinceSnapshot = 0
    }
  }

  fun shutdown() {
    stopped = true
    thread.quitSafely()
  }

  @Volatile private var stopped = false
}
