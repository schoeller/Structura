package com.sinhaankur.structura

import com.google.ar.core.Pose
import kotlin.math.sqrt

/**
 * LoopClosureTracker — detects "you walked a loop and came back", and measures
 * how far ARCore's world thinks the return point is from where you started.
 *
 * A 360° scan drifts: when the camera physically returns to its starting spot,
 * tracking has accumulated error, so the fused field contains TWO copies of
 * the start area — the seam at the end of the loop. This tracker doesn't fix
 * that (closing it needs image re-localization, see ROADMAP); it MEASURES it:
 *
 *   • [path] — integrated distance actually walked (drift grows with it)
 *   • closure — the camera within [closeRadiusMeters] of the start position
 *     after at least [minPathMeters] of walking
 *   • [driftMeters] — start↔current distance at closure ≈ the seam offset,
 *     which is exactly the kind of duplication DeDrift can then fuse
 *
 * Pure Kotlin over Pose maths only (no session state), called per tracking
 * frame on the GL thread — harness-testable.
 */
class LoopClosureTracker(
    private val minPathMeters: Float = 3f,
    private val closeRadiusMeters: Float = 0.5f,
) {
  /** True once a return-to-start has been detected. */
  var closed = false
    private set

  /** Start↔current distance at closure (metres) — the seam offset estimate.
   *  NaN until [closed]. */
  var driftMeters = Float.NaN
    private set

  /** Integrated walking distance (metres), for HUD "you've walked X m". */
  var pathMeters = 0f
    private set

  private var startX = Float.NaN
  private var startY = Float.NaN
  private var startZ = Float.NaN
  private var lastX = Float.NaN
  private var lastY = Float.NaN
  private var lastZ = Float.NaN

  fun onPose(pose: Pose) {
    if (closed) return
    val t = pose.translation
    val x = t[0]; val y = t[1]; val z = t[2]
    if (startX.isNaN()) {
      startX = x; startY = y; startZ = z
      lastX = x; lastY = y; lastZ = z
      return
    }
    val dx = x - lastX; val dy = y - lastY; val dz = z - lastZ
    pathMeters += sqrt(dx * dx + dy * dy + dz * dz)
    lastX = x; lastY = y; lastZ = z
    if (pathMeters >= minPathMeters) {
      val sx = x - startX; val sy = y - startY; val sz = z - startZ
      val d = sqrt(sx * sx + sy * sy + sz * sz)
      if (d <= closeRadiusMeters) {
        closed = true
        driftMeters = d
      }
    }
  }

  fun reset() {
    closed = false
    driftMeters = Float.NaN
    pathMeters = 0f
    startX = Float.NaN
    startY = Float.NaN
    startZ = Float.NaN
    lastX = Float.NaN
    lastY = Float.NaN
    lastZ = Float.NaN
  }
}
