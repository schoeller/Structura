package com.sinhaankur.structura

import android.app.Activity
import android.opengl.GLES11Ext
import android.opengl.GLES20
import android.opengl.GLSurfaceView
import android.opengl.Matrix
import android.util.Log
import com.google.ar.core.Camera
import com.google.ar.core.CameraConfig
import com.google.ar.core.CameraConfigFilter
import com.google.ar.core.Coordinates2d
import com.google.ar.core.Frame
import com.google.ar.core.Plane
import com.google.ar.core.Pose
import com.google.ar.core.Session
import com.google.ar.core.TrackingState
import com.google.ar.core.exceptions.CameraNotAvailableException
import org.json.JSONArray
import org.json.JSONObject
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.FloatBuffer
import javax.microedition.khronos.egl.EGLConfig
import javax.microedition.khronos.opengles.GL10
import kotlin.math.abs
import kotlin.math.tan

/** Pure plane I/O kept separate from the Android renderer for JVM contract tests. */
internal object AcquisitionPlaneIO {
  /**
   * Bytes from the first pixel through the last pixel of the last row. Android
   * Image.Plane does not guarantee that trailing row padding is mapped.
   * [pixelBytes] is the sample size (DEPTH16=2, luma/chroma=1), independent of
   * pixelStride, which may include interleaved bytes between samples.
   */
  fun requiredBytes(
      rowStride: Int, pixelStride: Int, pixelBytes: Int,
      width: Int, height: Int,
  ): Int {
    require(width > 0 && height > 0) { "plane dimensions must be positive" }
    require(rowStride > 0 && pixelStride >= pixelBytes && pixelBytes > 0) {
      "invalid plane strides/sample size"
    }
    return Math.addExact(
        Math.multiplyExact(rowStride, height - 1),
        Math.addExact(Math.multiplyExact(pixelStride, width - 1), pixelBytes))
  }

  /** Copy exactly the accessible extent, without requiring unmapped padding. */
  fun copyInto(dst: ByteBuffer, src: ByteBuffer, bytes: Int) {
    require(bytes >= 0 && bytes <= dst.capacity()) { "Plane exceeds owned destination" }
    // ARCore exposes plane contents from the start of the buffer. Duplicate and
    // reset the VIEW without changing the caller's position. This also works
    // when a producer's current position is already at the end of the buffer.
    val dup = src.duplicate()
    dup.position(0)
    val accessible = minOf(dup.capacity(), dup.limit())
    require(bytes <= accessible) {
      "Plane source has $accessible accessible bytes; $bytes required"
    }
    dup.limit(bytes)
    dst.clear()
    dst.put(dup)
    dst.flip()
  }
}

/**
 * Pure style constants of the world-point preview pass — JVM-testable (the GL
 * pass itself is not: no GL on the test JVM). The pass draws the uploaded
 * xyzrgb snapshot (the SAME [ArDepthRenderer.ptVbo] upload the inset shows)
 * as GL_POINTS with the ARCore view/projection, so the scanned surface grows
 * across the WHOLE camera view, fixed in the room, instead of only in the
 * bottom-left inset.
 */
internal object WorldPointPreview {
  /**
   * gl_PointSize in density-independent pixels, scaled by the display density
   * at draw time ([pointSize]) — 3 dp stays readable over the camera image
   * without turning a 300k-point snapshot into a solid smear.
   */
  const val POINT_SIZE_DP = 3f

  /**
   * Fragment alpha of the preview points (blend SRC_ALPHA / ONE_MINUS_SRC_
   * ALPHA): visible over the camera image, translucent enough to keep seeing
   * the room through the scan.
   */
  const val POINT_ALPHA = 0.55f

  /** The actual gl_PointSize for a display [density] (physical pixels). */
  fun pointSize(density: Float): Float = POINT_SIZE_DP * density
}

/**
 * ArDepthRenderer — the GL loop behind the capture screen's platform view.
 *
 * Owns ALL ARCore session calls (ARCore requires a single thread): the renderer
 * creates/configures/resumes the session when the plugin raises its start flag,
 * draws the camera background every frame, copies a depth image every other
 * frame to [ScanFusion], and — the part the user judges scan coverage by —
 * renders the fused point cloud **in place**, transformed by the current camera
 * so scanned surfaces materialize around you aligned with reality, coloured
 * by the real object colours sampled from the camera image.
 */
class ArDepthRenderer(
  private val activity: Activity,
  private val plugin: StructuraCapturePlugin,
  private val glView: GLSurfaceView,
) : GLSurfaceView.Renderer {

  private var width = 1
  private var height = 1
  private var frameIndex = 0
  private var cameraTexture = 0

  // Immutable packets get buffers from the fusion's OWNED pool; this thread
  // acquires before copying and the worker releases after reading. There are
  // deliberately NO renderer-owned reusable buffers left: the old reused
  // depth/conf/YUV ByteBuffers could be overwritten by the next frame while a
  // delayed worker was still reading them.
  private var packetIdCounter = 0L
  private var loggedAppliedConfig = false

  // Loop-closure detection (360° scans): tracks the walked path and measures
  // the drift when the camera returns to its start — the seam offset.
  private val loopTracker = LoopClosureTracker()
  private var loopNotified = false

  // ── camera background program ────────────────────────────────────────────
  private var bgProgram = 0
  private var bgPosition = 0
  private var bgTexCoord = 0
  private var bgPosBuf: FloatBuffer = floatBuffer(
      floatArrayOf(-1f, -1f, 1f, -1f, -1f, 1f, 1f, 1f))
  private val bgUvArray = FloatArray(8)
  private var bgUvBuf: FloatBuffer = floatBuffer(bgUvArray)

  // ── fused-point preview program ──────────────────────────────────────────
  private var ptProgram = 0
  private var ptPosition = 0
  private var ptColor = 0
  private var ptMvpLoc = 0
  private var ptVbo = 0
  private var ptVboCapacity = 0 // in points
  private var ptCount = 0
  private val ptMvpMat = FloatArray(16)
  private val ptProj = FloatArray(16)
  private val ptView = FloatArray(16)

  // ── LIVE VECTORIZE overlay program (Phase 3 GOAL A) ──────────────────────
  // Translucent provisional-object polygons in the scan world frame. One VBO
  // holds ALL objects' fan-triangulated world-space vertices; per object only
  // a uniform colour+alpha and a glDrawArrays range change per frame. The
  // staging FloatBuffer and the VBO grow geometrically and are REUSED — the
  // GL thread allocates nothing per frame (and only grows on a bigger
  // overlay, never per snapshot at steady state).
  private var ovProgram = 0
  private var ovPosition = 0
  private var ovMvpLoc = 0
  private var ovColorLoc = 0
  private var ovVbo = 0
  private var ovVboCapacityFloats = 0
  private var ovStage: FloatBuffer = floatBuffer(FloatArray(0))
  private var ovTriVerts = 0
  private var ovUploaded: LiveOverlayObjects? = null
  private val ovView = FloatArray(16)
  private val ovProj = FloatArray(16)
  private val ovMvp = FloatArray(16)

  // ── world-point preview program (whole camera view, room-anchored) ───────
  // Draws the SAME uploaded snapshot VBO the inset reads (ptVbo), with the
  // ARCore camera's view/projection instead of the inset's orbit camera, so
  // the scanned surface materializes across the WHOLE camera view. A
  // dedicated program: the inset's program/buffers are never disturbed.
  private var wpProgram = 0
  private var wpPosition = 0
  private var wpColor = 0
  private var wpMvpLoc = 0
  private var wpSizeLoc = 0
  private var wpAlphaLoc = 0
  /** Display density, cached per GL context: gl_PointSize is physical px. */
  private var wpDensity = 1f
  private val wpView = FloatArray(16)
  private val wpProj = FloatArray(16)
  private val wpMvp = FloatArray(16)

  // ── point occlusion (flag ON only; never touched with the flag OFF) ──────
  // The LIVE raw depth of a recent frame, packed RGBA by [OcclusionBand.pack]
  // into ONE small GL texture (GL_NEAREST: the two bytes of a millimetre
  // value must never be filtered). WPO_FRAGMENT samples it at each point's
  // screen position and fades the point where the real surface is nearer.
  // The texture object and the packing buffer are created once and reused;
  // nothing is allocated per frame.
  private var wpOccTexture = 0
  private var wpOccTexWidth = 0
  private var wpOccTexHeight = 0
  private var wpOccPack: ByteBuffer? = null
  /** Depth copy → texture upload pending (GL thread only). */
  private var wpOccUploadPending = false
  /** Frame timestamp the depth copy was made under; 0 = no copy this session. */
  private var wpOccCopyFrameTs = 0L
  /** `uv = a + b·x + c·y` (NDC → depth texture), or null when the background's
   *  corner mapping is not affine on this device (occlusion then stays off). */
  private var wpOccUv: FloatArray? = null
  // The occlusion shaders live in their OWN program, built on first use
  // ([occlusionProgram]) and never on the default path: the default program
  // (WP_VERTEX / WP_FRAGMENT) stays the pre-feature one, so a GLSL compile
  // failure of the occlusion shaders cannot take the preview down with it.
  /** 0 = not built yet on this GL context ([occlusionProgram] builds it). */
  private var wpOcclusionProgram = 0
  /** The build failed on this GL context: every frame falls back to the
   *  default program until the context is recreated. */
  private var wpOcclusionUnavailable = false
  private var wpOccPosition = 0
  private var wpOccColor = 0
  private var wpOccMvpLoc = 0
  private var wpOccViewLoc = 0
  private var wpOccSizeLoc = 0
  private var wpOccAlphaLoc = 0
  private var wpOccSamplerLoc = 0
  private var wpOccHasDepthLoc = 0
  private var wpOccUvALoc = 0
  private var wpOccUvBLoc = 0
  private var wpOccUvCLoc = 0

  // Snapshot hand-off: the fusion worker publishes, this thread uploads.
  private val uploadLock = Any()
  private var uploadData: FloatArray? = null
  private var uploadCount = 0
  private var previewAnnounced = false

  init {
    plugin.fusion.setSnapshotListener { data, count ->
      synchronized(uploadLock) {
        uploadData = data
        uploadCount = count
      }
      // LIVE VECTORIZE (flag ON only): a snapshot was just produced on the
      // fusion worker — ask the GL thread (the only thread allowed to touch
      // the ARCore session) to refresh the plugin's tracked-planes snapshot
      // at the same cadence. Volatile flag, no allocation, never queues.
      // (count 0 is the "new scan, nothing drawn yet" clear — no refresh.)
      if (count > 0 && plugin.liveVectorize) livePlanesRefreshPending = true
    }
  }

  /**
   * Set by the fusion worker's snapshot callback (above), consumed and
   * cleared ON THE GL THREAD in [drawFrame]: one planes refresh per snapshot
   * cadence — never per rendered frame.
   */
  @Volatile private var livePlanesRefreshPending = false

  override fun onSurfaceCreated(gl: GL10?, config: EGLConfig?) {
    // Depth test stays OFF for the camera background (a fullscreen quad has
    // nothing to depth-test against); the point inset enables it per-frame.
    GLES20.glDisable(GLES20.GL_DEPTH_TEST)
    GLES20.glClearColor(IDLE_CLEAR_R, IDLE_CLEAR_G, IDLE_CLEAR_B, 1f)

    bgProgram = buildProgram(BG_VERTEX, BG_FRAGMENT)
    bgPosition = GLES20.glGetAttribLocation(bgProgram, "aPosition")
    bgTexCoord = GLES20.glGetAttribLocation(bgProgram, "aTexCoord")

    ptProgram = buildProgram(PT_VERTEX, PT_FRAGMENT)
    ptPosition = GLES20.glGetAttribLocation(ptProgram, "aPosition")
    ptColor = GLES20.glGetAttribLocation(ptProgram, "aColor")
    ptMvpLoc = GLES20.glGetUniformLocation(ptProgram, "uMVP")

    ovProgram = buildProgram(OV_VERTEX, OV_FRAGMENT)
    ovPosition = GLES20.glGetAttribLocation(ovProgram, "aPosition")
    ovMvpLoc = GLES20.glGetUniformLocation(ovProgram, "uMVP")
    ovColorLoc = GLES20.glGetUniformLocation(ovProgram, "uColor")
    // A (re)created GL context invalidates the old VBO's storage: start over.
    ovVboCapacityFloats = 0
    ovTriVerts = 0
    ovUploaded = null

    wpProgram = buildProgram(WP_VERTEX, WP_FRAGMENT)
    wpPosition = GLES20.glGetAttribLocation(wpProgram, "aPosition")
    wpColor = GLES20.glGetAttribLocation(wpProgram, "aColor")
    wpMvpLoc = GLES20.glGetUniformLocation(wpProgram, "uMVP")
    wpSizeLoc = GLES20.glGetUniformLocation(wpProgram, "uSize")
    wpAlphaLoc = GLES20.glGetUniformLocation(wpProgram, "uAlpha")
    // Density once per context (a Resources read is not a per-frame cost).
    wpDensity = activity.resources.displayMetrics.density.coerceAtLeast(1f)

    val cam = IntArray(1)
    GLES20.glGenTextures(1, cam, 0)
    cameraTexture = cam[0]
    GLES20.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, cameraTexture)
    GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES,
        GLES20.GL_TEXTURE_MIN_FILTER, GLES20.GL_LINEAR)
    GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES,
        GLES20.GL_TEXTURE_MAG_FILTER, GLES20.GL_LINEAR)

    // The occlusion depth texture belongs to this context (the old name died
    // with the previous one): no storage yet, nothing uploaded.
    val occ = IntArray(1)
    GLES20.glGenTextures(1, occ, 0)
    wpOccTexture = occ[0]
    GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, wpOccTexture)
    // NEAREST on both filters — linear would blend the low byte of one
    // millimetre value with the high byte of its neighbour. The image size
    // (160×90 or similar) is not a power of two: ES2 allows that with clamp
    // and no mipmaps only.
    GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_MIN_FILTER, GLES20.GL_NEAREST)
    GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_MAG_FILTER, GLES20.GL_NEAREST)
    GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_WRAP_S, GLES20.GL_CLAMP_TO_EDGE)
    GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_WRAP_T, GLES20.GL_CLAMP_TO_EDGE)
    GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, 0)
    wpOccTexWidth = 0
    wpOccTexHeight = 0
    // A copy stamped by the previous context has no storage to upload into.
    wpOccUploadPending = false
    wpOccCopyFrameTs = 0L
    wpOccUv = null
    // The occlusion program of the previous context died with it: the next
    // frame that needs one builds it again ([occlusionProgram]).
    wpOcclusionProgram = 0
    wpOcclusionUnavailable = false

    val vbo = IntArray(1)
    GLES20.glGenBuffers(1, vbo, 0)
    ptVbo = vbo[0]
    // The fresh VBO has no storage and nothing of the old context's points
    // may be drawn against it.
    resetPointPreview()

    val ovVboIds = IntArray(1)
    GLES20.glGenBuffers(1, ovVboIds, 0)
    ovVbo = ovVboIds[0]
  }

  /**
   * Drop the drawn point preview entirely — GL thread only. Called when the
   * points no longer belong to what is on screen: a new session, a closed
   * one, a recreated GL context. [ptCount] is otherwise assigned only by
   * [uploadPoints], so without this a same-screen restart kept drawing the
   * previous scan's points in the new session's world frame until the first
   * new snapshot arrived.
   */
  private fun resetPointPreview() {
    clearDrawnPoints()
    // The capacity belongs to the VBO's storage, not to the points: forget
    // it so the next upload re-allocates (onSurfaceCreated recreates ptVbo).
    ptVboCapacity = 0
    // A snapshot the previous scan's worker published is not this scan's.
    synchronized(uploadLock) {
      uploadData = null
      uploadCount = 0
    }
  }

  /** Nothing is drawn until the next upload; the VBO storage is kept. */
  private fun clearDrawnPoints() {
    ptCount = 0
    ptHaveBounds = false
  }

  override fun onSurfaceChanged(gl: GL10?, w: Int, h: Int) {
    width = if (w > 0) w else 1
    height = if (h > 0) h else 1
    GLES20.glViewport(0, 0, width, height)
  }

  override fun onDrawFrame(gl: GL10?) {
    // A throw on the GL thread kills the whole process — this loop must never
    // propagate. Failures surface through the plugin as logged errors instead.
    try {
      drawFrame()
    } catch (t: Throwable) {
      plugin.emitError("render: ${t.message ?: t.javaClass.simpleName}")
    }
  }

  private var lastStatusKey: String? = null

  /**
   * Emit a state line + typed [CaptureState] to the HUD only when the PAIR
   * changes. Deduplicating on the string alone would swallow a genuine state
   * change (e.g. paused → recording) that happens to reuse identical words.
   */
  private fun status(s: String, state: String) {
    val key = "$state\n$s"
    if (key == lastStatusKey) return
    lastStatusKey = key
    plugin.emitStatus(s, state)
  }

  private fun drawFrame() {
    handleLifecycle()

    val session = plugin.glSession ?: run {
      GLES20.glClear(GLES20.GL_COLOR_BUFFER_BIT)
      return
    }
    // While paused (user pause OR app backgrounding) ARCore's update()
    // BLOCKS — calling it would wedge the GL thread inside this frame and
    // stall the very lifecycle handshake that must keep consuming
    // finish/cancel (Done/Discard must work while paused). Keep the loop
    // alive instead: a quiet clear plus the frozen point preview, and the
    // next handleLifecycle() pass consumes whatever the user asked for.
    if (sessionPaused) {
      drawPausedFrame()
      return
    }
    try {
      val rotation = activity.windowManager.defaultDisplay.rotation
      session.setDisplayGeometry(rotation, width, height)
    } catch (_: Exception) {
      // Session paused/closed concurrently — next frame handles it.
    }

    val frame: Frame = try {
      session.update()
    } catch (_: CameraNotAvailableException) {
      status("Camera unavailable — check permissions, then reopen the scan.",
          CaptureState.ERROR)
      return
    } catch (e: Exception) {
      status("AR update failed: ${e.message ?: e.javaClass.simpleName}",
          CaptureState.ERROR)
      return
    }

    val tracking = frame.camera.trackingState == TrackingState.TRACKING
    // Session-quality statistics: one System.nanoTime() sample per rendered
    // frame — the interval to the previous sample is classified by the state
    // at its END (see SessionStats), so tracking interruptions and depth
    // availability are measured in real active-session time and shipped with
    // the scan's finish diagnostics.
    plugin.fusion.sessionStats.onFrame(tracking, freshDepthSeen, System.nanoTime())
    when (frame.camera.trackingState) {
      TrackingState.TRACKING -> if (!depthSeen) status(
          "Tracking ✓ — waiting for depth…", CaptureState.WAITING_FOR_DEPTH)
      else -> status(
          "Waiting for motion tracking — point the camera at a surface and move slowly.",
          CaptureState.TRACKING_LOST)
    }

    drawCameraBackground(frame)
    // WORLD-POINT PREVIEW: the scanned surface as it grows across the WHOLE
    // camera view — the same snapshot upload the inset shows, drawn with the
    // ARCore MVP (fixed in the room) OVER the camera image and UNDER the
    // provisional-object overlay. Flag off → the pass never runs at all.
    if (tracking) drawWorldPoints(frame)
    // LIVE VECTORIZE (Phase 3): the provisional-object overlay — drawn OVER
    // the camera image, UNDER the inset, ONLY while tracking (the view matrix
    // is meaningless otherwise, and drawing then would smear stale shapes).
    if (tracking) drawLiveOverlay(frame.camera)
    // Tracked raw feature points (ARCore point cloud — the rawFeaturePoints
    // parity): acquired once per rendered frame while TRACKING and fed into
    // the GL-thread accumulator. The snapshot is published at the snapshot
    // cadence below; finish/checkpoint read the accumulator directly.
    if (tracking) updateFeatureCloud(frame)
    if (frameIndex % 2 == 0) copyDepth(frame)
    drawPointInset()
    // LIVE VECTORIZE: refresh the tracked-planes snapshot AFTER the frame's
    // work, still on this GL thread — the fusion worker reads the plugin's
    // volatile field when it builds its next live event (at most one snapshot
    // cadence stale, far inside the accepted 1–2 s overlay lag). The robust
    // tracked-feature snapshot rides the same cadence (flag ON only — the
    // finish/checkpoint path reads the accumulator directly instead).
    if (livePlanesRefreshPending) {
      livePlanesRefreshPending = false
      if (plugin.liveVectorize) {
        publishLivePlanes(session, frame.camera)
        publishFeaturePoints()
      }
    }
    frameIndex++
  }

  // ── tracked feature points (ARCore point cloud, GL thread only) ──────────

  /**
   * Per-id accumulator for ARCore's tracked raw feature points (the
   * ARKit-rawFeaturePoints parity). GL-thread confined — ARCore point clouds
   * may only be touched on the acquiring thread. Reset with the session.
   */
  private var featureCloud = FeaturePointCloud()

  /**
   * GL-thread scratch for stripping the confidence column off the point
   * cloud's interleaved xyz+confidence floats, and for copying the ids
   * IntBuffer. Reused (grows geometrically): they never leave this thread and
   * are fully consumed by [FeaturePointCloud.add] before the next frame — no
   * shared buffer hazard.
   */
  private var featureScratch = FloatArray(0)
  private var featureIdScratch = IntArray(0)

  /**
   * Acquire the frame's point cloud ONCE (tracking frames only), feed the
   * accumulator, and count every NEWLY tracked id in the session's
   * `featurePointsTracked` diagnostics counter. The cloud is closed HERE, on
   * the acquiring GL thread, before this function returns — never on another
   * thread, never later.
   */
  private fun updateFeatureCloud(frame: Frame) {
    val cloud = try {
      frame.acquirePointCloud()
    } catch (_: Exception) {
      return // NotYetAvailable in the first seconds, or NotTracking
    }
    try {
      // Per-point identifiers that persist across frames (ARCore hands an
      // IntBuffer; the accumulator's array contract takes the head of the
      // GL-thread scratch via the explicit count — no per-frame copy).
      val idBuffer = cloud.ids
      val buffer = cloud.points // x, y, z, confidence per point
      val n = minOf(idBuffer.remaining(), buffer.remaining() / 4)
      if (n <= 0) return
      if (featureIdScratch.size < n) featureIdScratch = IntArray(n * 2)
      if (featureScratch.size < n * 3) featureScratch = FloatArray(n * 3 * 2)
      val idBase = idBuffer.position()
      val ptBase = buffer.position()
      for (i in 0 until n) {
        featureIdScratch[i] = idBuffer.get(idBase + i)
        featureScratch[i * 3] = buffer.get(ptBase + i * 4)
        featureScratch[i * 3 + 1] = buffer.get(ptBase + i * 4 + 1)
        featureScratch[i * 3 + 2] = buffer.get(ptBase + i * 4 + 2)
      }
      val added = featureCloud.add(featureIdScratch, featureScratch, n)
      if (added > 0) {
        plugin.fusion.counters.featurePointsTracked.addAndGet(added.toLong())
      }
    } finally {
      // Prompt close on the acquiring (GL) thread — the ARCore contract.
      cloud.close()
    }
  }

  /** Publish one immutable robust feature snapshot, wholesale (GL thread). */
  private fun publishFeaturePoints() {
    try {
      plugin.publishFeaturePoints(featureCloud.snapshot())
    } catch (t: Throwable) {
      // Never kill the GL thread; the next cadence publishes again.
      FusionLog.w(TAG, "feature snapshot failed: ${t.message}")
    }
  }

  /**
   * The GL thread's authoritative feature snapshot for finish/checkpoint:
   * computed on THIS thread (the accumulator's owner) while the session is
   * still open, and published beside it so the last live state agrees with
   * the result the worker is about to build.
   */
  private fun captureFeatureResult(): Pair<Int, ByteArray?> {
    return try {
      val snapshot = featureCloud.snapshot()
      val count = snapshot.size / 3
      plugin.publishFeaturePoints(snapshot)
      if (count > 0) count to FeaturePointCloud.xyzFloat32Bytes(snapshot) else 0 to null
    } catch (t: Throwable) {
      FusionLog.w(TAG, "feature capture failed: ${t.message}")
      0 to null
    }
  }

  /** New session: no feature state of the previous one may survive. */
  private fun resetFeatureCloud() {
    featureCloud = FeaturePointCloud()
    featureScratch = FloatArray(0)
    featureIdScratch = IntArray(0)
    plugin.publishFeaturePoints(FloatArray(0))
  }

  // ── session lifecycle (all on this thread) ───────────────────────────────

  /**
   * GL-thread truth about the ARCore session being paused (user pause or app
   * backgrounding): while set, [android.opengl.GLSurfaceView] frames skip the
   * blocking `session.update()` but keep drawing and keep the lifecycle
   * handshake running. GL-thread confined.
   */
  private var sessionPaused = false

  /**
   * The session [openSession] is constructing, for its failure path: a throw
   * after construction (configure/setCameraTextureName/resume) must CLOSE it
   * — the old code leaked the half-open session (and its camera) until the
   * next successful open replaced the reference. Overwritten at the start of
   * every open; GL-thread confined.
   */
  private var pendingOpenClose: Session? = null

  /** A paused-session frame: no ARCore update (it would block), just the
   *  frozen scan preview over a cleared background. */
  private fun drawPausedFrame() {
    GLES20.glClear(GLES20.GL_COLOR_BUFFER_BIT)
    drawPointInset()
  }

  private fun handleLifecycle() {
    val finishReq = plugin.glTakeFinishRequest()
    if (finishReq != null) {
      // Structural planes must be read while the session is open (a finish
      // closes it below; a checkpoint keeps it alive — either way this live
      // session is the source).
      val planesJson = plugin.glSession?.let { plugin.collectPlanesJson(it) }
      // The GL-thread authoritative robust feature snapshot, captured on THIS
      // thread (the accumulator's owner) while the session is open — it is
      // delivered with the result the worker builds, exactly like the planes.
      val features = captureFeatureResult()
      // Loop-closure metadata, when the scan closed its own loop (360° pass):
      // the seam offset the de-drift pass can then fuse.
      val loopJson = if (loopTracker.closed) {
          """{"closed":true,"driftMeters":${loopTracker.driftMeters},""" +
              """"pathMeters":${loopTracker.pathMeters}}"""
      } else null
      if (finishReq.isCheckpoint) {
        // CHECKPOINT: the same extraction and delivery as finish, but the
        // grid, the recording and the ARCore session all stay alive — frames
        // keep integrating into the same scan while the review screen is up.
        // Extraction failures are TYPED exactly like finish's.
        plugin.fusion.checkpoint(object : ScanFusion.ExtractCallback {
          override fun onReady(result: FusionResult, recordingPath: String?) {
            plugin.fusion.diagnostics { diag ->
              finishReq.recordingPath = recordingPath
              finishReq.complete(
                  StmCodec.encodeStm1(
                      result.mesh.positions, result.mesh.normals,
                      result.mesh.indices, result.mesh.colors),
                  StmCodec.encodeStc1(result.cloudPositions, result.cloudColors, result.cloudSamples),
                  planesJson,
                  loopJson,
                  withCloudPoints(withCameraConfig(diag), result.cloudCount),
                  features.first,
                  features.second,
                  result.cloudCount)
            }
          }

          override fun onFailed(code: String, message: String) {
            finishReq.fail(code, message)
          }
        })
        // Deliberately NO closeSession: the open session IS the checkpoint —
        // the eventual finish/cancel closes it.
        return
      }
      // Real mesh + coherent surface cloud from ONE production finalization.
      // Extraction failures are TYPED — the plugin turns them into a
      // PlatformException with a code the Dart side maps to a CaptureFailure.
      // The ARCore session stays OPEN until the extraction has SETTLED
      // (success or failure): the old order closed it up front, so a slow
      // grid that outlasted the watchdog lost the whole scan with the camera
      // already torn away. The deferred close is guarded to the session this
      // finish captured — a newer start (supersede) may have replaced it by
      // the time the extraction completes, and it must survive.
      val finishedSession = plugin.glSession
      var sessionCloseQueued = false
      fun closeFinishedSession() {
        if (sessionCloseQueued) return
        sessionCloseQueued = true
        // Session calls are GL-thread-only: hop there. (The callbacks run on
        // the fusion worker.) Skipped when the session was already replaced
        // or closed — the capture it belonged to is gone either way.
        glView.queueEvent {
          if (plugin.glSession === finishedSession) closeSession()
        }
      }
      plugin.fusion.finalizeCapture(object : ScanFusion.ExtractCallback {
        override fun onReady(result: FusionResult, recordingPath: String?) {
          closeFinishedSession()
          plugin.fusion.diagnostics { diag ->
            finishReq.recordingPath = recordingPath
            finishReq.complete(
                StmCodec.encodeStm1(
                    result.mesh.positions, result.mesh.normals,
                    result.mesh.indices, result.mesh.colors),
                StmCodec.encodeStc1(result.cloudPositions, result.cloudColors, result.cloudSamples),
                planesJson,
                loopJson,
                withCloudPoints(withCameraConfig(diag), result.cloudCount),
                features.first,
                features.second,
                result.cloudCount)
          }
        }

        override fun onFailed(code: String, message: String) {
          closeFinishedSession()
          finishReq.fail(code, message)
        }
      })
      // finalizeCapture closes the recording before extracting and supplies
      // the healthy path in onReady; no independently ordered endRecording
      // callback. The ARCore session closes from onReady/onFailed — AFTER the
      // extraction, never before it.
      return
    }
    if (plugin.glCancelRequested) {
      // The worker-side reset is queued by the plugin on the platform thread
      // (cancelCaptureInternals) — FIFO AHEAD of any configure/beginRecording
      // a superseding start queued. Posting it HERE ran after them and closed
      // the new session's just-opened recording; only the ARCore session
      // teardown stays on the GL thread.
      closeSession()
      plugin.glAckCancel()
      return
    }
    plugin.glConsumePauseResume()?.let { resume ->
      val s = plugin.glSession
      if (s == null) {
        // A resume/pause consumed with no session: report REALITY instead of
        // pretending the session runs (the old code flipped the running flag
        // unconditionally, which let a closed session answer `resume() == true`).
        plugin.glAckSessionClosed()
        return@let
      }
      try {
        if (resume) {
          s.resume()
          sessionPaused = false
          // The running flag is set HERE, after a verified resume — not by
          // whoever raised the request.
          plugin.glAckSessionOpened()
          // Re-anchor the session stats so the paused span (update() blocked
          // here the whole time) is never billed.
          plugin.fusion.sessionStats.onResume(System.nanoTime())
          // No status here: the next tracking/depth frame re-announces
          // recording/waitingForDepth on its own (the dedup key includes the
          // typed state, so the identical words are still re-emitted).
        } else {
          s.pause()
          sessionPaused = true
          plugin.glAckSessionPaused()
          plugin.fusion.sessionStats.onPause()
          // A paused session shows no live geometry: the overlay (and the
          // trailing snapshot stream behind it) belongs to active tracking.
          plugin.clearLiveOverlay()
          status("Session paused — geometry kept. Resume to continue.",
              CaptureState.PAUSED)
        }
      } catch (_: Exception) {
        // Session already down (closed concurrently, camera lost): publish
        // the closed state instead of flipping the flag blindly.
        sessionPaused = false
        plugin.glAckSessionClosed()
      }
    }
    if (plugin.glSession == null && plugin.glStartRequested) {
      openSession()
    }
  }

  private fun openSession() {
    // A renderer instance can serve multiple scans: none of the previous
    // session's freshness, depth, loop-closure, feature-point, or config-log
    // state may leak.
    lastRawDepthTs = 0L
    depthSeen = false
    freshDepthSeen = false
    // …nor a depth copy of the previous session (it would fail the age gate
    // anyway — the reset keeps the invariant explicit).
    wpOccCopyFrameTs = 0L
    wpOccUploadPending = false
    sessionPaused = false
    loopTracker.reset()
    loopNotified = false
    loggedAppliedConfig = false
    appliedCameraConfigJson = null
    // Tracked-feature accumulation starts empty with the session (the plugin's
    // published snapshot is cleared with it).
    resetFeatureCloud()
    // …nor the previous scan's drawn surface points (inset and whole-view
    // preview): nothing is drawn until THIS scan's first snapshot.
    resetPointPreview()
    // …nor its provisional-object overlay: a fresh session draws nothing
    // until Dart publishes new objects for THIS scan.
    plugin.clearLiveOverlay()
    // …and a fresh set of session-quality timings: no duration/tracking/depth
    // nanoseconds from the previous scan may leak into this one's report.
    plugin.fusion.resetSessionStats()
    // …nor its last status: the fresh generation's first line ("AR session
    // starting…") must not be swallowed by the previous generation's identical
    // last key.
    lastStatusKey = null
    try {
      // Track the session for the failure path: if configure /
      // setCameraTextureName / resume throw AFTER construction, the session
      // must be closed — the old code leaked it (and its camera) until the
      // next successful open replaced the reference.
      val s = Session(activity).also { pendingOpenClose = it }
      // Depth precision: restrict camera configs to depth-capable ones
      // (REQUIRE_AND_MANDATE) — the largest-res config may otherwise be a
      // non-depth camera, leaving raw depth permanently unavailable — then
      // pick the highest CPU image resolution among them.
      val best = try {
        val filter = CameraConfigFilter(s).apply {
          setDepthSensorUsage(
              java.util.EnumSet.of(CameraConfig.DepthSensorUsage.REQUIRE_AND_USE))
        }
        val supported = s.getSupportedCameraConfigs(filter)
        logCameraConfigs(supported)
        supported.maxByOrNull { it.imageSize.width * it.imageSize.height }
      } catch (e: Exception) {
        FusionLog.w(TAG, "camera config enumeration failed: ${e.message}")
        null
      }
      // cameraConfig must be applied before configure() (docs order).
      if (best != null) {
        try { s.cameraConfig = best } catch (e: Exception) {
          FusionLog.w(TAG, "camera config rejected: ${e.message}")
        }
      }
      // Record what ARCore actually holds after the assignment, not what was
      // requested — persisted with the scan so a device comparison never has
      // to guess which stream produced it. Captured NOW: the session is
      // already closed again by the time the finish diagnostics are assembled.
      appliedCameraConfigJson = try { cameraConfigJson(s.cameraConfig) } catch (_: Exception) { null }
      FusionLog.i(TAG, "applied camera config: ${try { describeCameraConfig(s.cameraConfig) } catch (e: Exception) { "unavailable: ${e.message}" }}")
      val config = com.google.ar.core.Config(s).apply {
        depthMode = com.google.ar.core.Config.DepthMode.AUTOMATIC
        // Room geometry needs WALLS, not just floors: vertical planes are the
        // structural product alongside the approximate mesh.
        planeFindingMode = com.google.ar.core.Config.PlaneFindingMode.HORIZONTAL_AND_VERTICAL
        focusMode = com.google.ar.core.Config.FocusMode.AUTO
        updateMode = com.google.ar.core.Config.UpdateMode.LATEST_CAMERA_IMAGE
        // Light estimation ON always (contract section 5): every frame that
        // carries an estimate records the STR1 v6 light section.
        lightEstimationMode = com.google.ar.core.Config.LightEstimationMode.AMBIENT_INTENSITY
      }
      s.configure(config)
      s.setCameraTextureName(cameraTexture)
      s.resume()
      plugin.glSession = s
      // Consumes the start request that caused this open (the one GL path
      // allowed to clear it) and publishes "session open + running".
      plugin.glAckSessionOpened()
      status("AR session starting — move the phone to wake tracking…",
          CaptureState.STARTING)
    } catch (e: Exception) {
      // Camera permission revoked mid-session, ARCore paused, etc. — the status
      // channel surfaces it on the HUD; Dart already gates on permission.
      // Close whatever was created before the failure (Session() throwing
      // leaves the reference null) — never leak a half-open session.
      try { pendingOpenClose?.close() } catch (_: Throwable) {}
      pendingOpenClose = null
      // The start request is consumed HERE: leaving it set would retry
      // Session() construction every frame forever (item: no per-frame retry
      // loop), and the failure is reported exactly once.
      plugin.glAckSessionOpenFailed()
      status("AR session failed: ${e.message ?: e.javaClass.simpleName}",
          CaptureState.ERROR)
    }
  }

  private fun closeSession() {
    plugin.glSession?.close()
    plugin.glSession = null
    sessionPaused = false
    // Feature accumulation belongs to the closed session — clear both the
    // GL-thread accumulator and the plugin's published snapshot.
    resetFeatureCloud()
    // …nor the scanned surface the closed session fused.
    resetPointPreview()
    // EVERY close path funnels through here (finish handshake, cancel,
    // dispose): the Continue gate is cleared with the session it belonged to.
    plugin.glAckSessionClosed()
    // …and the provisional-object overlay belongs to the session that is gone.
    plugin.clearLiveOverlay()
  }

  /** Every depth-capable config the device offers, one log line each. */
  private fun logCameraConfigs(configs: List<CameraConfig>) {
    FusionLog.i(TAG, "depth-capable camera configs: ${configs.size}")
    configs.forEachIndexed { i, c -> FusionLog.i(TAG, "  [$i] ${describeCameraConfig(c)}") }
  }

  /** One config as a readable log line. */
  private fun describeCameraConfig(c: CameraConfig): String =
      "id=${safe { c.cameraId }} facing=${safe { c.facingDirection }} " +
          "cpu=${safe { c.imageSize.width }}x${safe { c.imageSize.height }} " +
          "gpu=${safe { c.textureSize.width }}x${safe { c.textureSize.height }} " +
          "depth=${safe { c.depthSensorUsage }} fps=${safe { c.fpsRange }}"
  /** Optional getters (added across ARCore versions) must never abort a session. */
  private inline fun safe(block: () -> Any?): Any? =
      try { block() } catch (t: Throwable) { null }

  private fun jstr(v: Any?): String = if (v == null) "null" else JSONObject.quote(v.toString())
  private fun jnum(v: Any?): String = (v as? Number)?.toString() ?: "null"

  /** The selected config as a JSON fragment `"cameraConfig":{…}` for the scan
   *  diagnostics, which are otherwise ARCore-independent (FusionCore). */
  private fun cameraConfigJson(c: CameraConfig): String =
      "\"cameraConfig\":{\"cameraId\":${jstr(safe { c.cameraId })}," +
          "\"facing\":${jstr(safe { c.facingDirection })}," +
          "\"cpuWidth\":${jnum(safe { c.imageSize.width })}," +
          "\"cpuHeight\":${jnum(safe { c.imageSize.height })}," +
          "\"gpuWidth\":${jnum(safe { c.textureSize.width })}," +
          "\"gpuHeight\":${jnum(safe { c.textureSize.height })}," +
          "\"depthSensorUsage\":${jstr(safe { c.depthSensorUsage })}," +
          "\"fpsLower\":${jnum(safe { c.fpsRange?.lower })}," +
          "\"fpsUpper\":${jnum(safe { c.fpsRange?.upper })}}"

  /** Prepend the camera config to the fusion diagnostics object. */
  private fun withCameraConfig(diagnosticsJson: String): String {
    val cam = appliedCameraConfigJson ?: return diagnosticsJson
    return if (diagnosticsJson.startsWith("{")) "{$cam,${diagnosticsJson.substring(1)}"
    else diagnosticsJson
  }

  /** Prepend the finished cloud's point count to the diagnostics object
   *  (contract section 1: the diagnostics report the cloud they belong to). */
  private fun withCloudPoints(diagnosticsJson: String, cloudPoints: Int): String =
    if (diagnosticsJson.startsWith("{")) "{\"cloudPoints\":$cloudPoints,${diagnosticsJson.substring(1)}"
    else diagnosticsJson

  // ── camera background ────────────────────────────────────────────────────

  private fun drawCameraBackground(frame: Frame) {
    if (frame.hasDisplayGeometryChanged()) {
      frame.transformCoordinates2d(
          Coordinates2d.OPENGL_NORMALIZED_DEVICE_COORDINATES, NDC_QUAD,
          Coordinates2d.TEXTURE_NORMALIZED, bgUvArray)
      bgUvBuf.clear()
      bgUvBuf.put(bgUvArray)
      bgUvBuf.position(0)
      // The raw depth image covers the same camera image as the background
      // texture: the same corner mapping takes a point's clip position to
      // its depth texel (see [OcclusionUvMap]). Null = not affine here: the
      // occlusion pass then fails open on every point.
      wpOccUv = OcclusionUvMap.fromQuad(bgUvArray)
    }
    // CAMERA IMAGE HIDDEN (`setShowCamera`, default HIDDEN): skip the textured
    // quad entirely and clear to ONE neutral colour ([HIDDEN_CAMERA_COLOR_RGB])
    // instead. Only the image pixels change — `session.update()`, depth
    // collection and the world-point preview above this call are untouched,
    // and the measured surface points draw OVER the neutral colour with their
    // real colours as always. The geometry-change block above still runs: the
    // occlusion pass reads [wpOccUv], and a mid-session switch-on must find
    // the background UVs current. The plain clear colour is restored so the
    // paused and no-session paths keep their original look.
    if (!plugin.showCamera) {
      GLES20.glDisable(GLES20.GL_DEPTH_TEST)
      GLES20.glClearColor(
          ((HIDDEN_CAMERA_COLOR_RGB shr 16) and 0xFF) / 255f,
          ((HIDDEN_CAMERA_COLOR_RGB shr 8) and 0xFF) / 255f,
          (HIDDEN_CAMERA_COLOR_RGB and 0xFF) / 255f, 1f)
      GLES20.glClear(GLES20.GL_COLOR_BUFFER_BIT)
      GLES20.glClearColor(IDLE_CLEAR_R, IDLE_CLEAR_G, IDLE_CLEAR_B, 1f)
      return
    }
    // Background must never depth-test — the inset leaves depth values behind.
    GLES20.glDisable(GLES20.GL_DEPTH_TEST)
    GLES20.glActiveTexture(GLES20.GL_TEXTURE0)
    GLES20.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, cameraTexture)
    GLES20.glUseProgram(bgProgram)
    GLES20.glUniform1i(GLES20.glGetUniformLocation(bgProgram, "uTexture"), 0)
    bgPosBuf.position(0)
    GLES20.glVertexAttribPointer(bgPosition, 2, GLES20.GL_FLOAT, false, 0, bgPosBuf)
    bgUvBuf.position(0)
    GLES20.glVertexAttribPointer(bgTexCoord, 2, GLES20.GL_FLOAT, false, 0, bgUvBuf)
    GLES20.glEnableVertexAttribArray(bgPosition)
    GLES20.glEnableVertexAttribArray(bgTexCoord)
    GLES20.glDrawArrays(GLES20.GL_TRIANGLE_STRIP, 0, 4)
    GLES20.glDisableVertexAttribArray(bgPosition)
    GLES20.glDisableVertexAttribArray(bgTexCoord)
  }

  // ── LIVE VECTORIZE overlay (Phase 3 GOAL A) ──────────────────────────────

  /**
   * Draw the provisional plane objects as filled translucent polygons anchored
   * in the scan world frame (== the ARCore session's own coordinate frame, so
   * they stay glued to the walls as the phone moves). Runs ON THE GL THREAD
   * after the camera background and before the point inset.
   *
   * Each object's closed outline is fan-triangulated once per PUBLISHED
   * snapshot ([uploadOverlay]) into one shared world-space VBO; per frame the
   * pass only recomputes the ARCore camera matrices and issues one
   * glDrawArrays range per object with its class colour and per-object
   * alpha (the payload's confidence alpha, globally dimmed by
   * [LiveOverlayCodec.OVERLAY_ALPHA]).
   * Blending on; depth test OFF and depth mask OFF — the shapes paint over
   * the camera image and must never leave depth values behind for the inset.
   * Cleared by [StructuraCapturePlugin.clearLiveOverlay] on session close /
   * cancel / new start / pause, and skipped while tracking is not TRACKING.
   */
  private fun drawLiveOverlay(camera: Camera) {
    val snapshot = plugin.liveOverlay ?: return
    if (snapshot.objectCount == 0 || snapshot.isBlank) return
    // Re-upload only when Dart published a NEW immutable snapshot (reference
    // comparison — never a per-frame copy).
    if (ovUploaded !== snapshot) {
      uploadOverlay(snapshot)
      ovUploaded = snapshot
    }
    if (ovTriVerts == 0) return

    // The same calls ARCore's own samples use, so the shapes line up with the
    // camera image: the session world → camera view, and the camera-image-FOV
    // projection for the current display geometry (setDisplayGeometry ran at
    // the top of this frame).
    camera.getViewMatrix(ovView, 0)
    camera.getProjectionMatrix(ovProj, 0, OVERLAY_NEAR_CLIP, OVERLAY_FAR_CLIP)
    Matrix.multiplyMM(ovMvp, 0, ovProj, 0, ovView, 0)

    GLES20.glUseProgram(ovProgram)
    GLES20.glUniformMatrix4fv(ovMvpLoc, 1, false, ovMvp, 0)
    GLES20.glEnable(GLES20.GL_BLEND)
    GLES20.glBlendFunc(GLES20.GL_SRC_ALPHA, GLES20.GL_ONE_MINUS_SRC_ALPHA)
    GLES20.glDisable(GLES20.GL_DEPTH_TEST)
    GLES20.glDepthMask(false)

    GLES20.glBindBuffer(GLES20.GL_ARRAY_BUFFER, ovVbo)
    GLES20.glVertexAttribPointer(ovPosition, 3, GLES20.GL_FLOAT, false, 12, 0)
    GLES20.glEnableVertexAttribArray(ovPosition)
    var vertexOffset = 0
    for (i in 0 until snapshot.objectCount) {
      val triVerts = snapshot.triangleCount(i) * 3
      if (triVerts <= 0) continue // degenerate outline (fewer than 3 vertices)
      val rgb = LiveOverlayCodec.classColour(snapshot.classCodes[i])
      // OVERLAY_ALPHA is the ONE global dimmer (see its doc in
      // LiveOverlayCodec): the payload alpha is already the raw confidence
      // (× the stale factor when stale) — nothing else may scale it.
      val alpha = snapshot.alphas[i].coerceIn(0f, 1f) * LiveOverlayCodec.OVERLAY_ALPHA
      GLES20.glUniform4f(ovColorLoc, rgb[0], rgb[1], rgb[2], alpha)
      GLES20.glDrawArrays(GLES20.GL_TRIANGLES, vertexOffset, triVerts)
      vertexOffset += triVerts
    }
    GLES20.glDisableVertexAttribArray(ovPosition)
    GLES20.glBindBuffer(GLES20.GL_ARRAY_BUFFER, 0)
    // Restore the state the neighbouring passes expect (the inset clears and
    // depth-tests its own viewport; the background expects no depth test).
    GLES20.glDepthMask(true)
    GLES20.glDisable(GLES20.GL_BLEND)
  }

  /**
   * Fan-triangulate every object outline and upload the triangle vertices
   * into the shared overlay VBO. Runs once per published snapshot ON THE GL
   * THREAD; the only allocations are the geometric growths of the staging
   * FloatBuffer and the VBO themselves.
   * Winding per [LiveOverlayCodec.fanIndices]: triangle (0, i, i+1).
   */
  private fun uploadOverlay(s: LiveOverlayObjects) {
    var totalTriVerts = 0
    for (n in s.counts) if (n >= 3) totalTriVerts += (n - 2) * 3
    if (totalTriVerts == 0) {
      ovTriVerts = 0
      return
    }
    if (ovStage.capacity() < totalTriVerts * 3) {
      val cap = maxOf(totalTriVerts * 3, ovStage.capacity() * 2, 4096)
      ovStage = ByteBuffer.allocateDirect(cap * 4)
          .order(ByteOrder.nativeOrder())
          .asFloatBuffer()
    }
    GLES20.glBindBuffer(GLES20.GL_ARRAY_BUFFER, ovVbo)
    if (ovVboCapacityFloats < totalTriVerts * 3) {
      val cap = maxOf(totalTriVerts * 3, ovVboCapacityFloats * 2, 4096)
      GLES20.glBufferData(GLES20.GL_ARRAY_BUFFER, cap * 4, null, GLES20.GL_DYNAMIC_DRAW)
      ovVboCapacityFloats = cap
    }
    ovStage.clear()
    for (i in 0 until s.objectCount) {
      val n = s.counts[i]
      if (n < 3) continue
      val base = s.pointOffset(i)
      // Fan of the closed outline: (v0, vi, vi+1) for i in 1 until n-1.
      var j = 1
      while (j < n - 1) {
        ovStage.put(s.points, base, 3)
        ovStage.put(s.points, base + j * 3, 3)
        ovStage.put(s.points, base + (j + 1) * 3, 3)
        j++
      }
    }
    ovStage.flip() // limit = written floats, position = 0: glBufferSubData reads exactly the payload
    GLES20.glBufferSubData(GLES20.GL_ARRAY_BUFFER, 0, totalTriVerts * 12, ovStage)
    GLES20.glBindBuffer(GLES20.GL_ARRAY_BUFFER, 0)
    ovTriVerts = totalTriVerts
  }

  // ── world-point preview (whole camera view, room-anchored) ───────────────

  /**
   * Draw the uploaded snapshot points (the SAME [ptVbo] upload the inset
   * reads) as GL_POINTS with the ARCore camera's view/projection: the surface
   * stays fixed in the room while the phone moves, across the WHOLE camera
   * view. Runs ON THE GL THREAD between the camera background and the
   * provisional-object overlay, ONLY while tracking (the view matrix is
   * meaningless otherwise) and only when the snapshot has points.
   *
   * Blending on, depth test OFF and depth mask OFF — exactly the overlay
   * pass's discipline: the points paint over the camera image and must never
   * leave depth values behind for the inset. State hygiene is the overlay
   * pass's too — every enabled vertex-attrib array is disabled again, the
   * ARRAY_BUFFER binding returns to 0, blend and depth mask are restored. A
   * dedicated program and a VAO-free setup keep the inset's program/buffers
   * untouched (the shared ptVbo is only ever READ here, never rebound to new
   * storage — the upload still happens solely in [uploadPoints]).
   *
   * Occlusion (the `setPointOcclusion` switch, default OFF): with the flag
   * ON, a usable depth copy AND a built occlusion program
   * ([bindOcclusionDepth]), the pass draws with [wpOcclusionProgram]
   * (WPO_VERTEX / WPO_FRAGMENT), which fades each point where the real
   * surface is nearer. Otherwise — flag OFF, no fresh depth, or the occlusion
   * shaders failed to build on this GL context — the pass uses the default
   * program with its original uniforms only: every point is drawn and the
   * frame is the pre-feature one (fail open).
   */
  private fun drawWorldPoints(frame: Frame) {
    // User switch OFF (Details panel) → the pass never runs: the frame is
    // byte-identical to the pre-feature one.
    if (!plugin.liveSurfacePreview) return
    // Nothing to draw until the first snapshot upload (done by drawPointInset).
    if (ptCount == 0) return
    // The same calls the overlay pass uses, so the points line up with the
    // camera image: the session world → camera view, and the camera-image-FOV
    // projection for the current display geometry (setDisplayGeometry ran at
    // the top of this frame).
    val camera = frame.camera
    camera.getViewMatrix(wpView, 0)
    camera.getProjectionMatrix(wpProj, 0, OVERLAY_NEAR_CLIP, OVERLAY_FAR_CLIP)
    Matrix.multiplyMM(wpMvp, 0, wpProj, 0, wpView, 0)

    // True = the occlusion program is built, bound and fed for this frame.
    val occlude = bindOcclusionDepth(frame)
    val position: Int
    val color: Int
    if (occlude) {
      position = wpOccPosition
      color = wpOccColor
      GLES20.glUniformMatrix4fv(wpOccMvpLoc, 1, false, wpMvp, 0)
      GLES20.glUniform1f(wpOccSizeLoc, WorldPointPreview.pointSize(wpDensity))
      GLES20.glUniform1f(wpOccAlphaLoc, WorldPointPreview.POINT_ALPHA)
    } else {
      position = wpPosition
      color = wpColor
      GLES20.glUseProgram(wpProgram)
      GLES20.glUniformMatrix4fv(wpMvpLoc, 1, false, wpMvp, 0)
      GLES20.glUniform1f(wpSizeLoc, WorldPointPreview.pointSize(wpDensity))
      GLES20.glUniform1f(wpAlphaLoc, WorldPointPreview.POINT_ALPHA)
    }
    GLES20.glEnable(GLES20.GL_BLEND)
    GLES20.glBlendFunc(GLES20.GL_SRC_ALPHA, GLES20.GL_ONE_MINUS_SRC_ALPHA)
    GLES20.glDisable(GLES20.GL_DEPTH_TEST)
    GLES20.glDepthMask(false)

    GLES20.glBindBuffer(GLES20.GL_ARRAY_BUFFER, ptVbo)
    GLES20.glVertexAttribPointer(position, 3, GLES20.GL_FLOAT, false, 24, 0)
    GLES20.glVertexAttribPointer(color, 3, GLES20.GL_FLOAT, false, 24, 12)
    GLES20.glEnableVertexAttribArray(position)
    GLES20.glEnableVertexAttribArray(color)
    GLES20.glDrawArrays(GLES20.GL_POINTS, 0, ptCount)
    GLES20.glDisableVertexAttribArray(position)
    GLES20.glDisableVertexAttribArray(color)
    GLES20.glBindBuffer(GLES20.GL_ARRAY_BUFFER, 0)
    // Restore the state the neighbouring passes expect (the overlay pass's
    // hygiene): the background expects no depth test, the inset clears and
    // depth-tests its own viewport, the overlay toggles blend itself.
    GLES20.glDepthMask(true)
    GLES20.glDisable(GLES20.GL_BLEND)
  }

  /**
   * Point occlusion — the per-frame bind side, ON THE GL THREAD, called by
   * [drawWorldPoints] before the pass's uniforms. Returns true — with
   * [wpOcclusionProgram] made CURRENT and fed — only when EVERY input is
   * present: the user's switch, an affine corner mapping, a depth copy that
   * is fresh against this frame ([OcclusionBand.isCopyFresh]) and a built
   * occlusion program ([occlusionProgram]). Anything missing returns false
   * and leaves the GL program untouched: the caller then draws with the
   * default program and every point stays (fail open).
   *
   * The frame order is world points → … → [copyDepth], so the pass draws
   * against the copy an EARLIER frame made (one or two frames old:
   * [copyDepth] runs every second frame). That lag is accepted.
   * The upload itself runs only when a new copy landed since the last one.
   */
  private fun bindOcclusionDepth(frame: Frame): Boolean {
    val uv = wpOccUv
    if (!plugin.pointOcclusion || uv == null ||
        !OcclusionBand.isCopyFresh(wpOccCopyFrameTs, frame.timestamp)) {
      return false // no depth for this frame: the plain preview draws every point
    }
    val program = occlusionProgram()
    if (program == 0) return false
    GLES20.glUseProgram(program)
    val pack = wpOccPack
    if (wpOccUploadPending && pack != null) {
      wpOccUploadPending = false
      GLES20.glActiveTexture(GLES20.GL_TEXTURE1)
      GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, wpOccTexture)
      // Rows are tightly packed (4 bytes per pixel): an odd width would
      // otherwise be padded by the default 4-byte unpack alignment.
      GLES20.glPixelStorei(GLES20.GL_UNPACK_ALIGNMENT, 1)
      GLES20.glTexSubImage2D(GLES20.GL_TEXTURE_2D, 0, 0, 0,
          wpOccTexWidth, wpOccTexHeight, GLES20.GL_RGBA, GLES20.GL_UNSIGNED_BYTE, pack)
      GLES20.glPixelStorei(GLES20.GL_UNPACK_ALIGNMENT, 4)
    }
    GLES20.glActiveTexture(GLES20.GL_TEXTURE1)
    GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, wpOccTexture)
    GLES20.glUniformMatrix4fv(wpOccViewLoc, 1, false, wpView, 0)
    GLES20.glUniform1i(wpOccSamplerLoc, 1)
    GLES20.glUniform2f(wpOccUvALoc, uv[0], uv[1])
    GLES20.glUniform2f(wpOccUvBLoc, uv[2], uv[3])
    GLES20.glUniform2f(wpOccUvCLoc, uv[4], uv[5])
    return true
  }

  /**
   * The occlusion program of this GL context — built ON THE GL THREAD on
   * FIRST use only ([bindOcclusionDepth], i.e. the switch is ON and a usable
   * depth copy exists), never on the default path. GLSL is compiled on the
   * device and nothing can compile it here or in CI, so the build FAILS OPEN:
   * a compile or link failure is logged once, the program is deleted, the
   * context is marked [wpOcclusionUnavailable] and 0 is returned — every
   * frame then draws with the default program (the plain preview). A recreated
   * GL context clears the mark and builds again.
   */
  private fun occlusionProgram(): Int {
    if (wpOcclusionUnavailable) return 0
    if (wpOcclusionProgram != 0) return wpOcclusionProgram
    var program = 0
    try {
      program = buildProgram(WPO_VERTEX, WPO_FRAGMENT)
      // [buildProgram] does not check its own result: a shader that failed
      // to compile links into a program that draws nothing.
      val linked = IntArray(1)
      GLES20.glGetProgramiv(program, GLES20.GL_LINK_STATUS, linked, 0)
      if (linked[0] != GLES20.GL_TRUE) {
        throw IllegalStateException(
            "occlusion shaders did not link: ${GLES20.glGetProgramInfoLog(program)}")
      }
      wpOccPosition = GLES20.glGetAttribLocation(program, "aPosition")
      wpOccColor = GLES20.glGetAttribLocation(program, "aColor")
      wpOccMvpLoc = GLES20.glGetUniformLocation(program, "uMVP")
      wpOccViewLoc = GLES20.glGetUniformLocation(program, "uView")
      wpOccSizeLoc = GLES20.glGetUniformLocation(program, "uSize")
      wpOccAlphaLoc = GLES20.glGetUniformLocation(program, "uAlpha")
      wpOccSamplerLoc = GLES20.glGetUniformLocation(program, "uDepth")
      wpOccHasDepthLoc = GLES20.glGetUniformLocation(program, "uHasDepth")
      wpOccUvALoc = GLES20.glGetUniformLocation(program, "uUvA")
      wpOccUvBLoc = GLES20.glGetUniformLocation(program, "uUvB")
      wpOccUvCLoc = GLES20.glGetUniformLocation(program, "uUvC")
      // The tolerances and the confidence floor are constants of this program:
      // set once, from the same named values the JVM tests pin.
      GLES20.glUseProgram(program)
      GLES20.glUniform1f(
          GLES20.glGetUniformLocation(program, "uNearTol"), OcclusionBand.NEAR_TOLERANCE_METERS)
      GLES20.glUniform1f(
          GLES20.glGetUniformLocation(program, "uFarTolMin"), OcclusionBand.FAR_TOLERANCE_MIN_METERS)
      GLES20.glUniform1f(
          GLES20.glGetUniformLocation(program, "uFarTolFrac"), OcclusionBand.FAR_TOLERANCE_FRACTION)
      GLES20.glUniform1f(
          GLES20.glGetUniformLocation(program, "uConfMin"), OcclusionBand.MIN_CONFIDENCE.toFloat())
      // `uHasDepth` is fixed at 1: the pass only binds this program when the
      // depth copy is usable, so the shader's "no depth" branch never runs
      // from here (it documents the fail-open rule all the same).
      GLES20.glUniform1f(wpOccHasDepthLoc, 1f)
      GLES20.glUseProgram(0)
      wpOcclusionProgram = program
      return program
    } catch (t: Throwable) {
      if (program != 0) GLES20.glDeleteProgram(program)
      wpOcclusionUnavailable = true
      FusionLog.w(TAG, "point occlusion unavailable, drawing the plain preview: " +
          "${t.message ?: t.javaClass.simpleName}")
      return 0
    }
  }

  /**
   * Keep the occlusion copy of the frame's raw depth + confidence — ON THE GL
   * THREAD, from inside [copyDepth] and only when the switch is ON. No second
   * ARCore acquire: the images [copyDepth] already holds are read (a view
   * of the plane buffers — the fusion's own copies are untouched). Packs
   * them for the texture ([OcclusionBand.pack]) into the ONE reusable
   * buffer, and (re)allocates that buffer and the texture's storage only
   * when the depth image size changes. Any failure leaves the previous copy
   * as it was (the age gate then fails it open) and never touches the fusion
   * feed.
   */
  private fun copyOcclusionDepth(
      frame: Frame,
      depth: android.media.Image,
      confidence: android.media.Image?,
  ) {
    try {
      val w = depth.width
      val h = depth.height
      val depthPlane = depth.planes[0]
      val confPlane = confidence?.planes?.firstOrNull()
      if (wpOccTexWidth != w || wpOccTexHeight != h) {
        wpOccPack = ByteBuffer.allocateDirect(OcclusionBand.textureBytes(w, h))
            .order(ByteOrder.nativeOrder())
        wpOccTexWidth = w
        wpOccTexHeight = h
        GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, wpOccTexture)
        GLES20.glTexImage2D(GLES20.GL_TEXTURE_2D, 0, GLES20.GL_RGBA, w, h, 0,
            GLES20.GL_RGBA, GLES20.GL_UNSIGNED_BYTE, null)
        GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, 0)
      }
      OcclusionBand.pack(
          dst = wpOccPack!!,
          depth = depthPlane.buffer,
          depthRowStride = depthPlane.rowStride,
          confidence = confPlane?.buffer,
          confidenceRowStride = confPlane?.rowStride ?: 0,
          width = w,
          height = h,
      )
      wpOccUploadPending = true
      // Stamped with the frame this pose belongs to, not the depth image's
      // own timestamp: the age gate asks "how far has the phone moved since
      // the frame this copy was taken under".
      wpOccCopyFrameTs = frame.timestamp
    } catch (t: Throwable) {
      // Occlusion is cosmetic: a failed copy must never disturb the frame.
      FusionLog.w(TAG, "occlusion depth copy unavailable: ${t.message ?: t.javaClass.simpleName}")
    }
  }

  // ── fused-point preview (bottom-left inset) ─────────────────────────────

  // Cloud bounds, updated on every snapshot upload (GL thread only).
  private var ptMinX = 0f; private var ptMinY = 0f; private var ptMinZ = 0f
  private var ptMaxX = 0f; private var ptMaxY = 0f; private var ptMaxZ = 0f
  private var ptHaveBounds = false

  private fun drawPointInset() {
    val data = synchronized(uploadLock) {
      val d = uploadData
      uploadData = null
      val n = uploadCount
      d to n
    }
    if (data.first != null) {
      if (data.second > 0) {
        uploadPoints(data.first!!, data.second)
      } else {
        // An EMPTY snapshot is the fusion's "a new scan reset the grid":
        // clear what is drawn, upload nothing.
        clearDrawnPoints()
      }
    }
    if (ptCount == 0) return
    if (!previewAnnounced) {
      previewAnnounced = true
      status(
          "Preview ✓ — bottom-left shows the scan so far; circle the object to fill all sides.",
          CaptureState.BUSY)
    }

    // Auto-orbit camera around the cloud centre: every side of the object
    // cycles past while scanning, so unscanned angles are visibly absent.
    val cx = (ptMinX + ptMaxX) / 2f
    val cy = (ptMinY + ptMaxY) / 2f
    val cz = (ptMinZ + ptMaxZ) / 2f
    val radius = maxOf(ptMaxX - ptMinX, ptMaxY - ptMinY, ptMaxZ - ptMinZ) * 0.5f
    val r = radius.coerceAtLeast(0.25f)
    val dist = r / tan(Math.toRadians(22.5)).toFloat() * 1.3f
    val a = frameIndex * 0.008f
    Matrix.setLookAtM(
        ptView, 0,
        cx + dist * kotlin.math.cos(a), cy + dist * 0.45f, cz + dist * kotlin.math.sin(a),
        cx, cy, cz,
        0f, 1f, 0f)
    val insetW = (width * 0.34f).toInt().coerceAtLeast(96)
    val insetH = (insetW * 0.72f).toInt()
    Matrix.perspectiveM(ptProj, 0, 45f, insetW.toFloat() / insetH, dist * 0.05f, dist * 4f + r * 4f)
    Matrix.multiplyMM(ptMvpMat, 0, ptProj, 0, ptView, 0)

    GLES20.glEnable(GLES20.GL_SCISSOR_TEST)
    GLES20.glScissor(24, 24, insetW, insetH)
    GLES20.glViewport(24, 24, insetW, insetH)
    // Depth-test the inset: near points occlude far ones, so the cloud reads
    // as a solid surface (a pumpkin) instead of a see-through jumble.
    GLES20.glClear(GLES20.GL_COLOR_BUFFER_BIT or GLES20.GL_DEPTH_BUFFER_BIT)
    GLES20.glEnable(GLES20.GL_DEPTH_TEST)
    GLES20.glDepthFunc(GLES20.GL_LEQUAL)

    GLES20.glUseProgram(ptProgram)
    GLES20.glUniformMatrix4fv(ptMvpLoc, 1, false, ptMvpMat, 0)
    GLES20.glBindBuffer(GLES20.GL_ARRAY_BUFFER, ptVbo)
    // Single pass, full colour: with depth testing the dark halo pass would
    // only add mud.
    GLES20.glUniform1f(GLES20.glGetUniformLocation(ptProgram, "uSize"), 3f)
    GLES20.glUniform1f(GLES20.glGetUniformLocation(ptProgram, "uDim"), 1f)
    GLES20.glVertexAttribPointer(ptPosition, 3, GLES20.GL_FLOAT, false, 24, 0)
    GLES20.glVertexAttribPointer(ptColor, 3, GLES20.GL_FLOAT, false, 24, 12)
    GLES20.glEnableVertexAttribArray(ptPosition)
    GLES20.glEnableVertexAttribArray(ptColor)
    GLES20.glDrawArrays(GLES20.GL_POINTS, 0, ptCount)
    GLES20.glDisableVertexAttribArray(ptPosition)
    GLES20.glDisableVertexAttribArray(ptColor)
    GLES20.glDisable(GLES20.GL_DEPTH_TEST)
    GLES20.glBindBuffer(GLES20.GL_ARRAY_BUFFER, 0)
    GLES20.glViewport(0, 0, width, height)
    GLES20.glDisable(GLES20.GL_SCISSOR_TEST)
  }

  private fun uploadPoints(data: FloatArray, count: Int) {
    if (count <= 0 || data.size < count * 6) return
    var minX = Float.MAX_VALUE; var minY = Float.MAX_VALUE; var minZ = Float.MAX_VALUE
    var maxX = -Float.MAX_VALUE; var maxY = -Float.MAX_VALUE; var maxZ = -Float.MAX_VALUE
    var i = 0
    while (i < count) {
      val x = data[i * 6]; val y = data[i * 6 + 1]; val z = data[i * 6 + 2]
      if (x < minX) minX = x; if (y < minY) minY = y; if (z < minZ) minZ = z
      if (x > maxX) maxX = x; if (y > maxY) maxY = y; if (z > maxZ) maxZ = z
      i++
    }
    ptMinX = minX; ptMinY = minY; ptMinZ = minZ
    ptMaxX = maxX; ptMaxY = maxY; ptMaxZ = maxZ
    ptHaveBounds = true
    GLES20.glBindBuffer(GLES20.GL_ARRAY_BUFFER, ptVbo)
    if (ptVboCapacity < count) {
      // Grow geometrically to avoid re-allocating every snapshot.
      val capacity = (count * 3 / 2).coerceAtLeast(4096)
      GLES20.glBufferData(GLES20.GL_ARRAY_BUFFER, capacity * 24, null, GLES20.GL_DYNAMIC_DRAW)
      ptVboCapacity = capacity
    }
    // Interleaved xyzrgb lives in data already; upload the used prefix.
    val buf = ByteBuffer.allocateDirect(count * 24).order(ByteOrder.nativeOrder())
        .asFloatBuffer()
    buf.put(data, 0, count * 6)
    buf.position(0)
    GLES20.glBufferSubData(GLES20.GL_ARRAY_BUFFER, 0, count * 24, buf)
    GLES20.glBindBuffer(GLES20.GL_ARRAY_BUFFER, 0)
    ptCount = count
  }

  // ── LIVE VECTORIZE planes (GL thread only) ────────────────────────────────

  /**
   * Collect the currently TRACKING ARCore planes and the camera pose into one
   * pure [LiveSceneSnapshot] and publish it to the plugin. Runs ON THE GL
   * THREAD — the only thread allowed to touch the session — once per snapshot
   * cadence (requested by the fusion worker's snapshot callback), never per
   * frame. The worker later reads the plugin's volatile snapshot through
   * [ScanFusion.livePlanesProvider]; ARCore is never called from the worker.
   * The camera position and forward direction (−Z of the camera pose) ride in
   * the SAME immutable snapshot, taken at the same instant as the planes, so
   * an aim-to-fit preview can never mix frames. Subsumed planes (fully
   * contained in another) are skipped, matching
   * [StructuraCapturePlugin.collectPlanesJson] — they are duplicates for
   * fitting. The small per-event allocation (≤16 tiny maps) is the wholesale
   * immutable replacement the channel contract asks for.
   */
  private fun publishLivePlanes(session: Session, camera: Camera) {
    try {
      val planes = ArrayList<LivePlane>()
      for (p in session.getAllTrackables(Plane::class.java)) {
        if (p.trackingState != TrackingState.TRACKING) continue
        if (p.subsumedBy != null) continue
        val c = p.centerPose.translation
        // Plane normal = pose Y axis (same convention as collectPlanesJson).
        val n = p.centerPose.rotateVector(floatArrayOf(0f, 1f, 0f))
        planes.add(LivePlane(
            nx = n[0].toDouble(), ny = n[1].toDouble(), nz = n[2].toDouble(),
            cx = c[0].toDouble(), cy = c[1].toDouble(), cz = c[2].toDouble(),
            sortKey = System.identityHashCode(p)))
      }
      // Camera pose at the SAME instant as the planes: world-space position
      // and the forward direction (the pose's −Z axis — the way the camera
      // looks).
      val pose = try { camera.pose } catch (_: Exception) { null }
      val position = pose?.translation?.let { t ->
        doubleArrayOf(t[0].toDouble(), t[1].toDouble(), t[2].toDouble())
      }
      val forward = pose?.let {
        val f = it.rotateVector(floatArrayOf(0f, 0f, -1f))
        doubleArrayOf(f[0].toDouble(), f[1].toDouble(), f[2].toDouble())
      }
      plugin.publishLiveScene(LiveSceneSnapshot(
          planes, cameraPosition = position, cameraForward = forward))
    } catch (t: Throwable) {
      // Never kill the GL thread; the next cadence refreshes again.
      FusionLog.w(TAG, "live planes collection failed: ${t.message}")
    }
  }

  // ── depth: acquire → immutable packet → fusion ───────────────────────────

  /**
   * Acquire one capture frame as an IMMUTABLE [RawFramePacket]:
   *
   *  1. fresh-gate on the depth timestamp (ARCore reprojects the previous
   *     depth image between real updates — integrating those adds nothing);
   *  2. acquire depth + confidence + CPU camera ARCore images;
   *  3. ACQUIRE pool buffers for every copy — if the pool is exhausted the
   *     frame is dropped HERE, before anything is copied (never a torn frame);
   *  4. copy the raw bytes, capture pose/intrinsics/timestamps/tracking state
   *     and the ARCore depth→CPU-image pixel mapping as plain values;
   *  5. hand the packet to [ScanFusion.submit] (false → drop, buffers returned).
   *
   * Back-projection intrinsics: camera.TEXTURE intrinsics — the depth image
   * coincides with the GPU texture image (Google's official raw-depth sample
   * does the same) — scaled to the depth image resolution by the engine.
   */
  private fun copyDepth(frame: Frame) {
    if (frame.camera.trackingState != TrackingState.TRACKING) return
    // Loop-closure detection: feed the camera pose. When the user walks back
    // to the start, the tracker measures the drift (the seam offset) and the
    // HUD says so — and finish() ships it with the scan metadata.
    loopTracker.onPose(frame.camera.pose)
    if (loopTracker.closed && !loopNotified) {
      loopNotified = true
      plugin.onLoopClosed(loopTracker.driftMeters, loopTracker.pathMeters)
    }

    val counters = plugin.fusion.counters
    val acquireStart = System.nanoTime()
    val depth = try {
      frame.acquireRawDepthImage16Bits()
    } catch (_: Exception) {
      return // NotYetAvailable in the first seconds, or NotTracking
    }
    var camImage: android.media.Image? = null
    var confImage: android.media.Image? = null
    // STR1 v6 second depth section: the FULL depth image, acquired only when
    // the capture records it (start argument recordFullDepth).
    var fullDepthImage: android.media.Image? = null
    try {
      // Fresh-data gate: compare against OUR last-seen depth timestamp —
      // depth and camera timestamps are different streams and must not be
      // compared to each other.
      val ts = depth.timestamp
      counters.acquired.incrementAndGet()
      if (ts == lastRawDepthTs) {
        counters.staleSkipped.incrementAndGet()
        return
      }
      // Real depth update rate: ARCore reprojections above are not new data,
      // so only genuinely fresh timestamps measure how often depth arrives.
      val prevTs = lastRawDepthTs
      lastRawDepthTs = ts
      counters.fresh.incrementAndGet()
      // First genuinely fresh raw-depth frame: from here on depth is
      // available, which anchors the session stats' depthMs.
      freshDepthSeen = true
      plugin.fusion.sessionStats.onFreshDepthFrame()
      if (prevTs != 0L && ts > prevTs) {
        val intervalMs = (ts - prevTs) / 1e6f
        counters.emaMs(counters.depthIntervalMsAvg, intervalMs)
        counters.depthIntervalMsMax.accumulateAndGet((intervalMs * 100).toLong()) { a, b -> maxOf(a, b) }
      }

      // Pose/depth pair gate: `frame` carries the CURRENT camera pose while
      // `ts` is the depth image's own timestamp. ARCore can hand the two
      // streams far apart; integrating an old depth image under a new pose
      // smears the geometry along the camera path. When the fresh-depth
      // interval is known, a gap beyond 2× that interval means the pair is
      // torn — skip BEFORE any pool buffer is acquired or byte copied.
      // (Each stream keeps its own time base; the limit is derived from the
      // measured depth cadence for exactly that reason.)
      if (plugin.fusion.settings.rejectStalePoseDepthPairs) {
        val intervalMs = counters.depthIntervalMsAvg.get() / 100.0
        if (intervalMs > 0.0) {
          val gapMs = abs(frame.timestamp - ts) / 1e6
          if (gapMs > 2.0 * intervalMs) {
            counters.stalePairSkipped.incrementAndGet()
            return
          }
        }
      }

      val plane = depth.planes[0]
      val w = depth.width
      val h = depth.height
      val stride = plane.rowStride
      // The packet/fusion/record format is DEPTH16 with two-byte samples.
      // Do not reinterpret an interleaved or otherwise unsupported layout.
      if (plane.pixelStride != 2) {
        status(
            "Depth pixelStride=${plane.pixelStride} is unsupported; no frame was fused.",
            CaptureState.ERROR)
        return
      }
      val depthBytes = AcquisitionPlaneIO.requiredBytes(
          stride, plane.pixelStride, 2, w, h)

      // Real object colour: acquire the CPU camera image (YUV_420_888). Null
      // for the first frames (NotYetAvailable) → the packet has no YUV planes
      // and the fusion keeps voxels neutral instead of guessing.
      camImage = try {
        frame.acquireCameraImage()
      } catch (_: Exception) {
        null
      }
      // Confidence image (same dimensions as depth): gates motion-smear pixels.
      confImage = try {
        frame.acquireRawDepthConfidenceImage()
      } catch (_: Exception) {
        null
      }
      // Fusion addresses confidence as one byte per depth pixel. An interleaved
      // confidence plane is not silently reinterpreted; geometry continues with
      // explicitly missing-confidence diagnostics instead of corrupted gating.
      if (confImage != null && confImage.planes[0].pixelStride != 1) {
        FusionLog.w(TAG, "Confidence pixelStride=${confImage.planes[0].pixelStride}; using no-confidence path")
        confImage.close()
        confImage = null
      }
      // Point occlusion (flag ON only): keep this frame's depth + confidence
      // for the world-point pass of the NEXT frame(s) — no extra acquire, the
      // images above are only read. A depth image far older than its frame
      // (the torn pair the fusion gate below rejects) is not kept either.
      if (plugin.pointOcclusion && abs(frame.timestamp - depth.timestamp) <=
          OcclusionBand.MAX_COPY_AGE_NANOS) {
        copyOcclusionDepth(frame, depth, confImage)
      }
      // All three ARCore images held: this is the GL-thread cost of acquisition
      // itself, before any byte is copied.
      counters.emaMs(counters.acquireMsAvg, (System.nanoTime() - acquireStart) / 1e6f)

      val pool = plugin.fusion.pool
      val settings = plugin.fusion.settings
      var depthBuf: PooledBuffer? = null
      var confBuf: PooledBuffer? = null
      var yBuf: PooledBuffer? = null
      var uBuf: PooledBuffer? = null
      var vBuf: PooledBuffer? = null
      // STR1 v6 second depth section buffer — declared here (not inside the
      // try) so the finally below can return it on any failure path.
      var fullDepthBuf: PooledBuffer? = null
      // Ownership flag: true only while the buffers have NO owner (between
      // acquire and packet construction/submit). submit() transfers ownership
      // to the fusion in BOTH branches (accepted → worker releases after
      // reading; rejected → submit released immediately).
      var owned = false
      try {
        // ── ACQUIRE EVERYTHING FIRST: drop before copying when any buffer is
        // unavailable — a partial packet would be a lie about the frame.
        owned = true
        depthBuf = pool.acquire(depthBytes) ?: return dropNoBuffer(confImage, camImage)
        var confRow = 0
        var confBytes = 0
        if (confImage != null) {
          val confPlane = confImage.planes[0]
          confRow = confPlane.rowStride
          confBytes = AcquisitionPlaneIO.requiredBytes(
              confRow, confPlane.pixelStride, 1, w, h)
          confBuf = pool.acquire(confBytes) ?: return dropNoBuffer(confImage, camImage)
        }
        var yRow = 0; var uRow = 0; var vRow = 0
        var yPix = 1; var uPix = 1; var vPix = 1
        var camW = 0; var camH = 0
        var yBytes = 0; var uBytes = 0; var vBytes = 0
        if (camImage != null) {
          val yP = camImage.planes[0]; val uP = camImage.planes[1]; val vP = camImage.planes[2]
          camW = camImage.width; camH = camImage.height
          yRow = yP.rowStride; uRow = uP.rowStride; vRow = vP.rowStride
          yPix = yP.pixelStride; uPix = uP.pixelStride; vPix = vP.pixelStride
          yBytes = AcquisitionPlaneIO.requiredBytes(yRow, yPix, 1, camW, camH)
          // YUV_420_888 chroma planes have independent layouts on real devices.
          uBytes = AcquisitionPlaneIO.requiredBytes(uRow, uPix, 1, camW / 2, camH / 2)
          vBytes = AcquisitionPlaneIO.requiredBytes(vRow, vPix, 1, camW / 2, camH / 2)
          yBuf = pool.acquire(yBytes) ?: return dropNoBuffer(confImage, camImage)
          uBuf = pool.acquire(uBytes) ?: return dropNoBuffer(confImage, camImage)
          vBuf = pool.acquire(vBytes) ?: return dropNoBuffer(confImage, camImage)
        }

        // ── all buffers owned — copy ─────────────────────────────────────────
        val copyStart = System.nanoTime()
        copyInto(depthBuf.buffer, plane.buffer, depthBytes)
        if (confBuf != null && confImage != null) {
          copyInto(confBuf.buffer, confImage.planes[0].buffer, confBytes)
        }
        if (camImage != null && yBuf != null && uBuf != null && vBuf != null) {
          copyInto(yBuf.buffer, camImage.planes[0].buffer, yBytes)
          copyInto(uBuf.buffer, camImage.planes[1].buffer, uBytes)
          copyInto(vBuf.buffer, camImage.planes[2].buffer, vBytes)
        }
        counters.emaMs(counters.copyMsAvg, (System.nanoTime() - copyStart) / 1e6f)

        // ── depth→CPU-image colour mapping, straight from ARCore ────────────
        // The depth image coincides with the camera TEXTURE; the CPU image can
        // differ in crop/rotation — transformCoordinates2d handles all of it.
        // NORMALIZED DEPTH COORDINATES are fed DIRECTLY (Google's documented
        // depth→CPU contract; no manual flip — see DepthColorMapping).
        var uvGrid: FloatArray? = null
        if (camImage != null) {
          try {
            val grid = DepthColorMapping.normalizedDepthGrid(w, h)
            frame.transformCoordinates2d(
                Coordinates2d.TEXTURE_NORMALIZED, grid,
                Coordinates2d.IMAGE_PIXELS, grid)
            uvGrid = grid
          } catch (e: Exception) {
            // No mapping this frame (display geometry not ready etc.) — the
            // packet integrates depth, colour stays neutral. Logged, not fatal.
            FusionLog.w(TAG, "colour mapping unavailable: ${e.message}")
          }
        }

        // Intrinsics: texture intrinsics (depth's FOV) scaled to depth pixels;
        // CPU image intrinsics ride along for diagnostics/replay audit.
        val tex = frame.camera.textureIntrinsics
        val texFocal = tex.focalLength
        val texCenter = tex.principalPoint
        val texDims = tex.imageDimensions
        val depthIntr = Intrinsics(
            texFocal[0], texFocal[1], texCenter[0], texCenter[1],
            if (texDims[0] > 0) texDims[0] else w,
            if (texDims[1] > 0) texDims[1] else h,
        ).scaledTo(w, h)
        val cpu = try {
          val ci = frame.camera.imageIntrinsics
          val cf = ci.focalLength; val cc = ci.principalPoint; val cd = ci.imageDimensions
          Intrinsics(cf[0], cf[1], cc[0], cc[1], cd[0], cd[1])
        } catch (_: Exception) {
          null
        }

        // ── STR1 v6 light section (contract 4a): PLAIN VALUES ONLY — the
        // recorder and the JVM tests know no ARCore type, so the estimate is
        // copied out of `frame.lightEstimate` and `frame.imageMetadata` here.
        // A frame whose estimate is not valid contributes no light section
        // (hasLight = 0); a metadata field that is unavailable records the
        // contract's "absent" value instead of a guess.
        var lightSample: FrameLightSample? = null
        try {
          val le = frame.lightEstimate
          if (le.state != com.google.ar.core.LightEstimate.State.NOT_VALID) {
            // ARCore reports GAMMA-space RGB scale factors (red, green = 1.0,
            // blue) plus the pixel intensity in a FOUR-component array. The
            // STR1 field is LINEAR RGB: each factor to the power 2.2, clamped
            // at 0 — the conversion lives in FusionCore's
            // rgbCorrectionFromGamma (CONTRACT.md erratum E-1).
            val cc = FloatArray(4)
            le.getColorCorrection(cc, 0)
            val linearRgb = rgbCorrectionFromGamma(cc[0], cc[1], cc[2])
            val meta = try { frame.imageMetadata } catch (_: Exception) { null }
            fun metaLong(key: Int, absent: Long): Long =
                try { meta?.getLong(key) ?: absent } catch (_: Exception) { absent }
            fun metaInt(key: Int, absent: Int): Int =
                try { meta?.getInt(key) ?: absent } catch (_: Exception) { absent }
            val neutral = try {
              meta?.getFloatArray(com.google.ar.core.ImageMetadata.SENSOR_NEUTRAL_COLOR_POINT)
            } catch (_: Exception) { null }
            lightSample = FrameLightSample(
                lightMode = 2, // pixel intensity + RGB correction (ARCore AMBIENT_INTENSITY)
                ambientIntensity = le.pixelIntensity,
                // ARCore's estimate carries NO colour temperature — the
                // contract says write 0 when absent.
                colorTemperature = 0f,
                rgbCorrection = linearRgb,
                exposureNanos = metaLong(
                    com.google.ar.core.ImageMetadata.SENSOR_EXPOSURE_TIME, 0L),
                exposureOffset = 0f, // iOS-only field, absent on Android
                sensitivityIso = metaInt(
                    com.google.ar.core.ImageMetadata.SENSOR_SENSITIVITY, 0),
                awbMode = metaInt(
                    com.google.ar.core.ImageMetadata.CONTROL_AWB_MODE, -1),
                neutralColorPoint = floatArrayOf(
                    neutral?.getOrNull(0) ?: 0f, neutral?.getOrNull(1) ?: 0f))
          }
        } catch (e: Exception) {
          // No estimate this frame (or ARCore refused it) — hasLight = 0.
          FusionLog.w(TAG, "light estimate unavailable: ${e.message}")
          lightSample = null
        }

        // ── STR1 v6 second depth section (contract 4a): the FULL depth image
        // (Frame.acquireDepthImage()), acquired and copied only when the
        // capture records it (start argument recordFullDepth). Copied to
        // u16 millimetres with 0 invalid EXACTLY like the raw map above —
        // both are DEPTH16 — into a pooled buffer; when the pool cannot
        // serve the extra buffer the frame records WITHOUT the second depth
        // (the packet stays valid) rather than dropping the frame.
        var fullDepthW = 0; var fullDepthH = 0
        var fullDepthStride = 0; var fullDepthBytes = 0
        var fullDepthIntr: Intrinsics? = null
        if (plugin.recordFullDepth) {
          try {
            fullDepthImage = frame.acquireDepthImage()
          } catch (_: Exception) {
            fullDepthImage = null // NotYetAvailable or depth mode off
          }
          val fimg = fullDepthImage
          if (fimg != null) {
            val fplane = fimg.planes[0]
            if (fplane.pixelStride != 2) {
              FusionLog.w(TAG, "full depth pixelStride=${fplane.pixelStride} unsupported — no second depth")
              plugin.secondDepthSkipped.incrementAndGet()
            } else {
              fullDepthW = fimg.width
              fullDepthH = fimg.height
              fullDepthStride = fplane.rowStride
              fullDepthBytes = AcquisitionPlaneIO.requiredBytes(
                  fullDepthStride, fplane.pixelStride, 2, fullDepthW, fullDepthH)
              fullDepthBuf = pool.acquire(fullDepthBytes)
              if (fullDepthBuf == null) {
                fullDepthW = 0; fullDepthH = 0; fullDepthStride = 0; fullDepthBytes = 0
                FusionLog.w(TAG, "buffer pool could not serve the second depth — frame records without it")
                plugin.secondDepthSkipped.incrementAndGet()
              } else {
                copyInto(fullDepthBuf.buffer, fplane.buffer, fullDepthBytes)
                // The full depth image shares the camera texture's field of
                // view; its intrinsics are the texture intrinsics scaled to
                // this map's pixel space, exactly like depthIntr above.
                fullDepthIntr = Intrinsics(
                    texFocal[0], texFocal[1], texCenter[0], texCenter[1],
                    if (texDims[0] > 0) texDims[0] else fullDepthW,
                    if (texDims[1] > 0) texDims[1] else fullDepthH,
                ).scaledTo(fullDepthW, fullDepthH)
              }
            }
          }
        }

        val pose = frame.camera.pose
        val packet = RawFramePacket(
            packetId = ++packetIdCounter,
            frameTimestampNanos = frame.timestamp,
            depthTimestampNanos = ts,
            cameraTimestampNanos = camImage?.timestamp ?: 0L,
            trackingState = TrackingStates.TRACKING,
            pose = FramePose.fromTranslationRotation(pose.translation, pose.rotationQuaternion),
            depthIntrinsics = depthIntr,
            cpuIntrinsics = cpu,
            depth = depthBuf!!,
            depthWidth = w,
            depthHeight = h,
            depthRowStride = stride,
            confidence = confBuf,
            confidenceRowStride = confRow,
            cameraYuv = if (camImage != null && yBuf != null && uBuf != null && vBuf != null) {
              CameraYuvPlanes(yBuf, uBuf, vBuf, camW, camH, yRow, uRow, vRow, yPix, uPix, vPix)
            } else null,
            depthToCameraPixels = uvGrid,
            settings = settings,
            light = lightSample,
            fullDepth = fullDepthBuf,
            fullDepthWidth = fullDepthW,
            fullDepthHeight = fullDepthH,
            fullDepthRowStride = fullDepthStride,
            fullDepthUsedBytes = fullDepthBytes,
            fullDepthIntrinsics = fullDepthIntr,
        )

        if (!loggedAppliedConfig) {
          loggedAppliedConfig = true
          val s = settings
          FusionLog.i(
              TAG,
              "applied capture config: mode=${s.modeLabel} voxel=${s.voxelSizeMeters} " +
                  "depth=[${s.minDepthMeters},${s.maxDepthMeters}]m conf>=${s.minConfidence} " +
                  "confMissingW=${s.missingConfidenceWeight} " +
                  "edgeThresh=${s.edgeThresholdMinMeters}m+${s.edgeThresholdRelative}·z " +
                  "stalePairGate=${s.rejectStalePoseDepthPairs} " +
                  "incidence=${s.incidenceEnabled}/${s.minIncidenceCos} mode2=${s.integrationMode} | " +
                  "ARCore depth ${w}x${h} stride=$stride | " +
                  "camera id=${safe { plugin.glSession?.cameraConfig?.cameraId }} | " +
                   "cpu ${camW}x${camH} | $depthIntr | cpu=$cpu")
          plugin.onAppliedConfig(
              "Capture config: ${s.modeLabel} · ${(s.voxelSizeMeters * 1000).toInt()}mm voxels · " +
                  "depth ${s.minDepthMeters}–${s.maxDepthMeters} m · depth img ${w}×${h} · " +
                  "camera ${camW}×${camH} (id ${safe { plugin.glSession?.cameraConfig?.cameraId }})")
        }

        val accepted = plugin.fusion.submit(packet)
        owned = false // ownership transferred in both branches
        if (accepted) {
          depthSeen = true
          status("Depth ✓ — scanning…", CaptureState.RECORDING)
        } else {
          status("Worker behind — frame dropped (scan stays consistent).",
              CaptureState.BUSY)
        }
      } finally {
        // On ANY exit path where the packet did NOT take ownership, return
        // what we acquired. When submit() ran, ownership already moved to the
        // fusion (worker releases after reading) — releasing here would alias
        // a live packet's buffers, so `owned` gates it.
        if (owned) {
          releaseIfUnowned(depthBuf, confBuf, yBuf, uBuf, vBuf, fullDepthBuf)
        }
      }
    } finally {
      depth.close()
      confImage?.close()
      camImage?.close()
      fullDepthImage?.close()
    }
  }

  private fun dropNoBuffer(confImage: android.media.Image?, camImage: android.media.Image?) {
    plugin.fusion.counters.droppedNoBuffer.incrementAndGet()
    status("Buffer pool exhausted — frame dropped before copy.",
        CaptureState.BUSY)
    confImage?.close()
    camImage?.close()
  }

  private fun releaseIfUnowned(
    vararg bufs: PooledBuffer?,
  ) {
    for (b in bufs) if (b != null) plugin.fusion.pool.release(b)
  }

  private fun copyInto(dst: ByteBuffer, src: java.nio.ByteBuffer, bytes: Int) {
    AcquisitionPlaneIO.copyInto(dst, src, bytes)
  }

  @Volatile private var depthSeen = false
  private var lastRawDepthTs = 0L
  /** A genuinely fresh raw-depth frame has been seen this session — the
    * anchor for the session stats' depthMs (GL thread only, like the other
    * per-session freshness state above). */
  private var freshDepthSeen = false

  /** Session-open snapshot of the applied camera config as a JSON fragment;
   *  read later on the fusion worker when finish diagnostics are assembled. */
  @Volatile private var appliedCameraConfigJson: String? = null

  fun shutdown() {
    // Session teardown happens on the GL thread; the fusion HandlerThread is
    // plugin-lifetime and must NOT be killed here — later captures reuse it.
    // An OPEN recording is aborted on the fusion worker first: a dispose
    // without finish/cancel must not leak the `.partial` writer's fd. The
    // files are kept — flagged salvage evidence the recordings panel manages.
    plugin.fusion.abortRecording()
    glView.queueEvent { closeSession() }
    glView.onPause()
  }

  // ── GL helpers ───────────────────────────────────────────────────────────

  private fun buildProgram(vertexSrc: String, fragmentSrc: String): Int {
    val vs = GLES20.glCreateShader(GLES20.GL_VERTEX_SHADER)
    GLES20.glShaderSource(vs, vertexSrc)
    GLES20.glCompileShader(vs)
    val fs = GLES20.glCreateShader(GLES20.GL_FRAGMENT_SHADER)
    GLES20.glShaderSource(fs, fragmentSrc)
    GLES20.glCompileShader(fs)
    val program = GLES20.glCreateProgram()
    GLES20.glAttachShader(program, vs)
    GLES20.glAttachShader(program, fs)
    GLES20.glLinkProgram(program)
    return program
  }

  private fun floatBuffer(values: FloatArray): FloatBuffer =
      ByteBuffer.allocateDirect(values.size * 4)
          .order(ByteOrder.nativeOrder())
          .asFloatBuffer()
          .apply { put(values); position(0) }

  companion object {
    private const val TAG = "ArDepthRenderer"
    private val NDC_QUAD = floatArrayOf(-1f, -1f, 1f, -1f, -1f, 1f, 1f, 1f)

    /**
     * The ONE neutral colour drawn instead of the camera image while the
     * `setShowCamera` switch is off (the default): dark grey RGB 0x1C1C1E —
     * the SAME single value the iOS side clears to, so both platforms show
     * the identical calm surface. Internal (not private) so the JVM test can
     * pin the cross-platform constant.
     */
    internal const val HIDDEN_CAMERA_COLOR_RGB = 0x1C1C1E

    /**
     * The plain clear colour (dark near-black) of [onSurfaceCreated] — also
     * used by the paused frame and the no-session frame: [drawCameraBackground]'s
     * hidden-camera neutral clear RESTORES it right after clearing, so those
     * paths keep their original look whatever the switch says.
     */
    private const val IDLE_CLEAR_R = 0.04f
    private const val IDLE_CLEAR_G = 0.05f
    private const val IDLE_CLEAR_B = 0.07f

    /**
     * Overlay projection clip planes (metres) for
     * [Camera.getProjectionMatrix] — the near/far ARCore samples draw scene
     * geometry with; only the FOV matters for alignment with the camera
     * image, the clip planes just bound the frustum beyond scan depth.
     */
    private const val OVERLAY_NEAR_CLIP = 0.1f
    private const val OVERLAY_FAR_CLIP = 100f

    private const val BG_VERTEX = """
        attribute vec4 aPosition;
        attribute vec2 aTexCoord;
        varying vec2 vTexCoord;
        void main() {
          gl_Position = aPosition;
          vTexCoord = aTexCoord;
        }
    """

    private const val BG_FRAGMENT = """
        #extension GL_OES_EGL_image_external : require
        precision mediump float;
        uniform samplerExternalOES uTexture;
        varying vec2 vTexCoord;
        void main() {
          gl_FragColor = texture2D(uTexture, vTexCoord);
        }
    """

    private const val PT_VERTEX = """
        attribute vec3 aPosition;
        attribute vec3 aColor;
        uniform mat4 uMVP;
        uniform float uSize;
        varying vec3 vColor;
        void main() {
          gl_Position = uMVP * vec4(aPosition, 1.0);
          gl_PointSize = uSize;
          vColor = aColor;
        }
    """

    private const val PT_FRAGMENT = """
        precision mediump float;
        uniform float uDim;
        varying vec3 vColor;
        void main() {
          gl_FragColor = vec4(vColor * uDim, 1.0);
        }
    """

    private const val OV_VERTEX = """
        attribute vec3 aPosition;
        uniform mat4 uMVP;
        void main() {
          gl_Position = uMVP * vec4(aPosition, 1.0);
        }
    """

    private const val OV_FRAGMENT = """
        precision mediump float;
        uniform vec4 uColor;
        void main() {
          gl_FragColor = uColor;
        }
    """

    // World-point preview: position + colour per point, point size and alpha
    // as uniforms fed from the named [WorldPointPreview] constants.
    private const val WP_VERTEX = """
        attribute vec3 aPosition;
        attribute vec3 aColor;
        uniform mat4 uMVP;
        uniform float uSize;
        varying vec3 vColor;
        void main() {
          gl_Position = uMVP * vec4(aPosition, 1.0);
          gl_PointSize = uSize;
          vColor = aColor;
        }
    """

    private const val WP_FRAGMENT = """
        precision mediump float;
        uniform float uAlpha;
        varying vec3 vColor;
        void main() {
          gl_FragColor = vec4(vColor, uAlpha);
        }
    """

    // Point occlusion — a SEPARATE program ([occlusionProgram]), built on
    // first use with the switch ON and never on the default path above: its
    // GLSL is compiled on the device only, and a compile failure falls back
    // to the plain preview (WP_VERTEX / WP_FRAGMENT).
    //
    // The view matrix and the clip position ride along for the occlusion
    // compare in the fragment shader (the camera looks down −Z in view space,
    // so the point's depth along the view axis is −z).
    private const val WPO_VERTEX = """
        attribute vec3 aPosition;
        attribute vec3 aColor;
        uniform mat4 uMVP;
        uniform mat4 uView;
        uniform float uSize;
        varying vec3 vColor;
        varying float vPointDepth;
        varying vec2 vNdc;
        void main() {
          vec4 pos = vec4(aPosition, 1.0);
          gl_Position = uMVP * pos;
          vPointDepth = -(uView * pos).z;
          vNdc = gl_Position.xy / gl_Position.w;
          gl_PointSize = uSize;
          vColor = aColor;
        }
    """

    // The RGBA depth texture holds a millimetre value in two bytes (r = low,
    // g = high) and ARCore's confidence in b. uUvA/B/C is the background's
    // NDC → texture mapping (uv = A + B·x + C·y). The same arithmetic as
    // [OcclusionBand.alphaFor]: no depth (0), low confidence or a position
    // outside the depth image → fully visible (fail open); fully visible
    // while live ≥ point − near; fully hidden once live ≤ point − far
    // (far = max(uFarTolMin, uFarTolFrac · point)); linear in between.
    // (uHasDepth stays 1 — the program is only used when the depth copy is
    // usable; it is kept so the shader's own fail-open branch is explicit.)
    private const val WPO_FRAGMENT = """
        #ifdef GL_FRAGMENT_PRECISION_HIGH
        precision highp float;
        #else
        precision mediump float;
        #endif
        uniform float uAlpha;
        uniform sampler2D uDepth;
        uniform float uHasDepth;
        uniform vec2 uUvA;
        uniform vec2 uUvB;
        uniform vec2 uUvC;
        uniform float uNearTol;
        uniform float uFarTolMin;
        uniform float uFarTolFrac;
        uniform float uConfMin;
        varying vec3 vColor;
        varying float vPointDepth;
        varying vec2 vNdc;
        void main() {
          float occ = 1.0;
          if (uHasDepth > 0.5) {
            vec2 uv = uUvA + uUvB * vNdc.x + uUvC * vNdc.y;
            if (uv.x >= 0.0 && uv.x <= 1.0 && uv.y >= 0.0 && uv.y <= 1.0) {
              vec4 d = texture2D(uDepth, uv);
              float live = (d.r * 255.0 + d.g * 255.0 * 256.0) * 0.001;
              if (live > 0.0 && d.b * 255.0 >= uConfMin) {
                float far = max(uFarTolMin, uFarTolFrac * vPointDepth);
                occ = clamp((live - (vPointDepth - far)) / (far - uNearTol),
                    0.0, 1.0);
              }
            }
          }
          float alpha = uAlpha * occ;
          if (alpha <= 0.0) discard;
          gl_FragColor = vec4(vColor, alpha);
        }
    """
  }
}
