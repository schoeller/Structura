package com.sinhaankur.structura

import java.nio.ByteBuffer
import kotlin.math.abs
import kotlin.math.max

/**
 * The pure decision behind the "hide points behind nearer objects" switch of
 * the world-point preview ([ArDepthRenderer.drawWorldPoints]) — JVM-testable
 * ([OcclusionBandTest]); the GL pass itself is not (no GL on the test JVM).
 *
 * A scanned point is faded out wherever the LIVE raw depth at the point's
 * screen position is clearly NEARER than the point (a chair or a person in
 * front of an already-scanned wall). The rule FAILS OPEN: wherever the live
 * depth is invalid (0 = no depth) or its confidence is too low, the point
 * stays fully visible — a wrongly hidden scan point would read as "not
 * scanned yet", which is worse than a point drawn over an occluder.
 *
 * Every number here is a starting guess that has NEVER run on a phone.
 */
internal object OcclusionBand {
  /**
   * The point is fully visible while `live ≥ point − NEAR`: raw depth and
   * the fused point are both estimates, so a small disagreement (noise,
   * the one-frame lag of the depth copy) must not hide anything.
   * Unvalidated until device-tested.
   */
  const val NEAR_TOLERANCE_METERS = 0.08f

  /**
   * The point is fully hidden once `live ≤ point − far`, with the far
   * tolerance growing with distance: `max(FAR_MIN, FAR_FRACTION · point)`.
   * The wider far side makes a soft band instead of a hard edge. Both
   * unvalidated until device-tested.
   */
  const val FAR_TOLERANCE_MIN_METERS = 0.16f
  const val FAR_TOLERANCE_FRACTION = 0.02f

  /**
   * Confidence below this value (0…255, ARCore's own scale) marks the live
   * depth pixel as unreliable → the point stays visible. Deliberately well
   * below the fusion's own gate (128, 64 for the room preset): this is a
   * cosmetic fade, not a measurement. Unvalidated until device-tested.
   */
  const val MIN_CONFIDENCE = 64

  /**
   * A depth copy older than this against the frame being drawn is not used
   * (the phone has moved too far since) and every point stays visible. The
   * copy is normally one or two frames old. Unvalidated until device-tested.
   */
  const val MAX_COPY_AGE_NANOS = 200_000_000L

  /** The width of the far (hide) side at a given point depth, in metres. */
  fun farTolerance(pointDepthMeters: Float): Float =
      max(FAR_TOLERANCE_MIN_METERS, FAR_TOLERANCE_FRACTION * pointDepthMeters)

  /**
   * The alpha factor a point keeps: 1 = fully visible, 0 = fully hidden,
   * linear in between. [liveDepthMeters] is the live raw depth at the point's
   * screen position (0 = invalid), [confidence] its ARCore confidence (a
   * missing confidence image arrives as 255 — reliable — so it fails open).
   *
   *  - live depth 0, or confidence below [MIN_CONFIDENCE] → 1 (fail open);
   *  - `live ≥ point − near` → 1;
   *  - `live ≤ point − far` → 0;
   *  - linear in between.
   *
   * The WPO_FRAGMENT shader implements exactly this arithmetic.
   */
  fun alphaFor(pointDepthMeters: Float, liveDepthMeters: Float, confidence: Int): Float {
    // `!(x > 0)` also catches NaN: anything that is not a positive depth
    // fails open.
    if (!(pointDepthMeters > 0f) || !(liveDepthMeters > 0f)) return 1f
    if (confidence < MIN_CONFIDENCE) return 1f
    val far = farTolerance(pointDepthMeters)
    val alpha = (liveDepthMeters - (pointDepthMeters - far)) / (far - NEAR_TOLERANCE_METERS)
    return alpha.coerceIn(0f, 1f)
  }

  /**
   * Whether the depth copy made under the frame stamped [copyFrameNanos] may
   * still be used to occlude the frame stamped [frameNanos].
   */
  fun isCopyFresh(copyFrameNanos: Long, frameNanos: Long): Boolean {
    if (copyFrameNanos == 0L) return false
    val age = frameNanos - copyFrameNanos
    return age >= 0 && age <= MAX_COPY_AGE_NANOS
  }

  /** The packed texture's byte length for a [width]×[height] depth image. */
  fun textureBytes(width: Int, height: Int): Int = width * height * 4

  /**
   * Pack one raw-depth image (DEPTH16, little-endian millimetres) and its
   * confidence image into the RGBA bytes the WPO_FRAGMENT shader samples:
   * R = low byte, G = high byte of the depth, B = confidence, A = 255 (unused).
   * The two bytes of a millimetre value must never be filtered (GL_NEAREST)
   * — packing them into two channels keeps the copy a plain byte move and
   * the recombination exact in the shader (`r·255 + g·255·256`).
   *
   * Rows are copied one at a time because the Android Image row may carry
   * trailing padding that is not guaranteed to be mapped. A missing
   * confidence image ([confidence] null) is packed as 255 for every pixel.
   * [dst] is written from 0 and ends positioned at 0 with the payload as its
   * limit, ready for glTexSubImage2D.
   */
  fun pack(
      dst: ByteBuffer,
      depth: ByteBuffer,
      depthRowStride: Int,
      confidence: ByteBuffer?,
      confidenceRowStride: Int,
      width: Int,
      height: Int,
  ) {
    require(width > 0 && height > 0) { "depth image dimensions must be positive" }
    require(dst.capacity() >= textureBytes(width, height)) { "destination too small" }
    // Duplicate + reset the VIEW without changing the caller's position (the
    // fusion reads the same plane buffer right after).
    val d = depth.duplicate()
    val c = confidence?.duplicate()
    dst.clear()
    for (y in 0 until height) {
      d.position(y * depthRowStride)
      if (c != null) c.position(y * confidenceRowStride)
      for (x in 0 until width) {
        dst.put(d.get()) // low byte
        dst.put(d.get()) // high byte
        dst.put(c?.get() ?: 255.toByte())
        dst.put(255.toByte())
      }
    }
    dst.flip()
  }
}

/**
 * The screen-position → depth-texture lookup of the occlusion pass, pure so
 * the arithmetic is JVM-testable. The camera background gets its texture
 * coordinates from ARCore's `transformCoordinates2d(OPENGL_NORMALIZED_DEVICE_
 * COORDINATES → TEXTURE_NORMALIZED)` for the four corners of the full-screen
 * quad; the raw depth image covers the same camera image as that texture, so
 * the SAME mapping takes a point's clip position to its depth texel. ARCore
 * hands out the four transformed corners, not the matrix — the mapping
 * (display rotation + aspect fit) is affine, so three corners fix it and the
 * fourth proves it: a fourth corner that does not fit means the assumption
 * is wrong on this device and occlusion stays off (fail open).
 */
internal object OcclusionUvMap {
  /** Corner mismatch (normalized texture units) above which the map is rejected. */
  const val MAX_CORNER_ERROR = 1e-3f

  /**
   * `[ax, ay, bx, by, cx, cy]` with `uv = a + b·ndcX + c·ndcY`, or null when
   * the quad ([quadUv]: the four NDC corners (-1,-1), (1,-1), (-1,1), (1,1)
   * in that order, two values each) is not an affine map. Three corners fix
   * the intercept and the two slopes; the fourth is the proof.
   */
  fun fromQuad(quadUv: FloatArray): FloatArray? {
    if (quadUv.size < 8) return null
    if (quadUv.any { it.isNaN() || it.isInfinite() }) return null
    // Slopes: half the run from corner (-1,-1) to (1,-1) / (-1,1).
    val bx = (quadUv[2] - quadUv[0]) / 2f
    val by = (quadUv[3] - quadUv[1]) / 2f
    val cx = (quadUv[4] - quadUv[0]) / 2f
    val cy = (quadUv[5] - quadUv[1]) / 2f
    // Intercept: the corner (-1,-1) pulled back by both slopes.
    val ax = quadUv[0] + bx + cx
    val ay = quadUv[1] + by + cy
    val errX = abs(ax + bx + cx - quadUv[6])
    val errY = abs(ay + by + cy - quadUv[7])
    if (errX > MAX_CORNER_ERROR || errY > MAX_CORNER_ERROR) return null
    return floatArrayOf(ax, ay, bx, by, cx, cy)
  }
}

/**
 * Pure holder for the `setPointOcclusion` switch — the fade of scanned
 * points behind nearer real objects ([ArDepthRenderer.drawWorldPoints],
 * [OcclusionBand]). Default FALSE: the feature is off unless the user
 * switches it on, so a flag-off frame is identical to the one before the
 * feature existed. [resetForNewStart] is what the plugin's `start` runs (a
 * new capture never inherits a stale flag; the Dart side re-sends the
 * persisted choice right after start returns). @Volatile: written on the
 * platform thread, read by the GL thread every frame. JVM-tested
 * ([PointOcclusionFlagTest]) — the plugin itself needs an Activity.
 */
internal class PointOcclusionFlag {
  @Volatile private var value = false

  /** The GL thread's per-frame read: fade points behind nearer live depth? */
  val enabled: Boolean get() = value

  /** The `setPointOcclusion` channel method's write side. */
  fun set(enabled: Boolean) {
    value = enabled
  }

  /** A new start re-arms the default: OFF unless Dart re-sends otherwise. */
  fun resetForNewStart() {
    value = false
  }

  companion object {
    /** Channel method name — the Dart side must spell it identically. */
    const val METHOD = "setPointOcclusion"

    /** The boolean argument key of [METHOD]. */
    const val ARG_ENABLED = "enabled"

    /**
     * Strict parse of the method's single argument: anything but a Boolean
     * is null — the plugin answers `invalid-argument` and leaves the flag
     * unchanged (a malformed toggle must not flip the occlusion).
     */
    fun parseArgument(raw: Any?): Boolean? = raw as? Boolean
  }
}
