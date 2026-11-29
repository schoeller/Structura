package com.sinhaankur.structura

import android.os.Handler
import android.os.HandlerThread
import com.google.ar.core.Pose
import java.nio.ByteBuffer
import java.util.concurrent.atomic.AtomicInteger
import kotlin.math.floor

/**
 * ScanFusion — fuses per-frame depth pixels into a voxel-hashed world-space
 * point cloud.
 *
 * The GL render thread copies each DEPTH16 image plus the camera pose and
 * intrinsics, then hands the copy here via [submit]; a dedicated worker thread
 * back-projects pixels into world space and merges them into a voxel hash
 * (default 3 cm, matching the Dart pipeline's default voxel size). Work runs
 * off the render thread so scanning never janks the camera view.
 *
 * v1 keeps the merge simple and predictable: first write per voxel wins. No
 * TSDF weighting yet — that (and marching cubes) is the next build. Frames are
 * DROPPED when the worker falls behind: real-time coverage beats completeness
 * for depth-from-motion, and the next frame re-observes the same surfaces.
 *
 * All voxel state lives on the worker thread; callers only touch @Volatile
 * fields or post work. [pack] runs on the worker and calls back with a
 * positions-only FloatArray the plugin encodes as an STC1 point-cloud blob.
 */
class ScanFusion {

  interface ProgressListener {
    /** Called on the MAIN thread, throttled. Coverage is 0..1 against a budget. */
    fun onProgress(coverage: Double, vertexCount: Int)
  }

  /** One copied DEPTH16 frame + everything needed to unproject it. */
  class DepthFrame(
    val depth: ByteBuffer, // little-endian u16 mm, rowStride-padded, direct
    val width: Int,
    val height: Int,
    val rowStride: Int,
    val pose: Pose, // ARCore poses are immutable — safe across threads
    val fx: Float,
    val fy: Float,
    val cx: Float,
    val cy: Float,
    val colorR: Float, // scan-direction hue at capture time (see renderer)
    val colorG: Float,
    val colorB: Float,
  )

  @Volatile var voxelSizeMeters = 0.03f
  @Volatile private var listener: ProgressListener? = null

  /** Worker-thread callback: interleaved xyzrgb snapshot + point count. */
  fun setSnapshotListener(l: ((FloatArray, Int) -> Unit)?) {
    snapshotListener = l
  }

  @Volatile private var snapshotListener: ((FloatArray, Int) -> Unit)? = null

  private val thread = HandlerThread("structura-fusion").apply { start() }
  private val handler = Handler(thread.looper)
  private val pending = AtomicInteger(0)
  private val voxels = HashMap<Long, FloatArray>() // worker-thread only
  private val reusablePoint = FloatArray(3)
  private val reusableWorld = FloatArray(3)

  /** Points at which the coverage ring reads "full" — a density budget, not a cap. */
  private val coverageBudget = 250_000
  private val hardCap = 1_200_000

  fun setProgressListener(l: ProgressListener?) {
    listener = l
  }

  /** Queue one frame for fusion. Drops it if the worker is >= 3 frames behind. */
  fun submit(frame: DepthFrame) {
    if (pending.get() >= 3) return
    pending.incrementAndGet()
    handler.post { process(frame) }
  }

  private fun process(f: DepthFrame) {
    try {
      val vs = voxelSizeMeters
      val depth = f.depth
      val w = f.width
      var v = 0
      while (v < f.height) {
        var u = 0
        while (u < w) {
          val i = v * f.rowStride + u * 2
          val mm = (depth.get(i).toInt() and 0xFF) or ((depth.get(i + 1).toInt() and 0xFF) shl 8)
          if (mm in 200..12_000) {
            val z = mm / 1000f
            // Pinhole unproject into the OpenGL camera space (-Z forward), then to world.
            val x = (u + 0.5f - f.cx) * z / f.fx
            val y = (v + 0.5f - f.cy) * z / f.fy
            reusablePoint[0] = x
            reusablePoint[1] = y
            reusablePoint[2] = -z
            f.pose.transformPoint(reusablePoint, 0, reusableWorld, 0)
            if (voxels.size < hardCap) {
              val key = key(reusableWorld[0], reusableWorld[1], reusableWorld[2], vs)
              if (!voxels.containsKey(key)) {
                voxels[key] = floatArrayOf(
                    reusableWorld[0], reusableWorld[1], reusableWorld[2],
                    f.colorR, f.colorG, f.colorB)
              }
            }
          }
          u += 2
        }
        v += 2
      }
      maybeEmitProgress()
      maybeEmitSnapshot()
    } finally {
      pending.decrementAndGet()
    }
  }

  private var framesSinceProgress = 0
  private var framesSinceSnapshot = 0

  private fun maybeEmitProgress() {
    if (++framesSinceProgress < 12) return
    framesSinceProgress = 0
    val l = listener ?: return
    val n = voxels.size
    Handler(android.os.Looper.getMainLooper()).post {
      l.onProgress((n.toDouble() / coverageBudget).coerceAtMost(1.0), n)
    }
  }

  /**
   * Publish an interleaved xyzrgb snapshot for the GL preview, throttled to
   * roughly twice a second so uploading never fights the worker. Subsamples
   * when the cloud grows beyond the preview budget — [pack] (the export path)
   * always sees every point.
   */
  private fun maybeEmitSnapshot() {
    if (++framesSinceSnapshot < 30) return
    framesSinceSnapshot = 0
    val l = snapshotListener ?: return
    val n = voxels.size
    if (n == 0) return
    val stride = if (n > previewBudget) n / previewBudget else 1
    val out: FloatArray = if (stride == 1) {
      FloatArray(n * 6)
    } else {
      FloatArray((n / stride + 1) * 6)
    }
    var i = 0
    var seen = 0
    for (p in voxels.values) {
      if (stride > 1) {
        seen++
        if (seen % stride != 0) continue
      }
      if (i + 6 > out.size) break
      out[i++] = p[0]
      out[i++] = p[1]
      out[i++] = p[2]
      out[i++] = p[3]
      out[i++] = p[4]
      out[i++] = p[5]
    }
    val count = i / 6
    if (count > 0) l(out, count)
  }

  /** Preview snapshot budget (points) — export keeps everything. */
  private val previewBudget = 300_000

  /**
   * Snapshot the fused cloud. [onPacked] runs ON THE WORKER THREAD with a
   * positions-only array (x,y,z triplets). Called once per capture finish.
   */
  fun pack(onPacked: (FloatArray) -> Unit) {
    handler.post {
      val out = FloatArray(voxels.size * 3)
      var i = 0
      for (p in voxels.values) {
        out[i++] = p[0]
        out[i++] = p[1]
        out[i++] = p[2]
      }
      onPacked(out)
    }
  }

  /** Drop all accumulated geometry (new capture session). */
  fun reset() {
    handler.post { voxels.clear() }
  }

  /** Stop the worker for good (plugin teardown). */
  fun shutdown() {
    stopped = true
    thread.quitSafely()
  }

  @Volatile private var stopped = false

  private fun key(x: Float, y: Float, z: Float, vs: Float): Long {
    // 21 bits per axis, ±1,048,575 voxels — ±31 km at 3 cm. Plenty.
    val xi = (floor(x / vs).toInt() and 0x1FFFFF).toLong()
    val yi = (floor(y / vs).toInt() and 0x1FFFFF).toLong()
    val zi = (floor(z / vs).toInt() and 0x1FFFFF).toLong()
    return (xi shl 42) or (yi shl 21) or zi
  }
}
