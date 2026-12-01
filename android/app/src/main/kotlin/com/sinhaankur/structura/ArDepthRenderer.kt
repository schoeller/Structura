package com.sinhaankur.structura

import android.app.Activity
import android.opengl.GLES11Ext
import android.opengl.GLES20
import android.opengl.GLSurfaceView
import android.opengl.Matrix
import android.util.Log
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
import kotlin.math.tan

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

  // DEPTH16 copy handed to the fusion worker (reused per-size).
  private var depthCopy: ByteBuffer? = null
  private var depthCopyW = 0
  private var depthCopyH = 0
  private var depthCopyStride = 0

  // CPU camera image plane copies (Y, U, V) — real object colour per point.
  private var camYBuf: ByteBuffer? = null
  private var camUBuf: ByteBuffer? = null
  private var camVBuf: ByteBuffer? = null
  private var camBufW = 0
  private var camBufH = 0

  // Raw-depth confidence copy (8-bit/px) — gates motion-smear pixels.
  private var confBuf: ByteBuffer? = null
  private var confBufW = 0
  private var confBufStride = 0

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
    }
  }

  override fun onSurfaceCreated(gl: GL10?, config: EGLConfig?) {
    // Depth test stays OFF for the camera background (a fullscreen quad has
    // nothing to depth-test against); the point inset enables it per-frame.
    GLES20.glDisable(GLES20.GL_DEPTH_TEST)
    GLES20.glClearColor(0.04f, 0.05f, 0.07f, 1f)

    bgProgram = buildProgram(BG_VERTEX, BG_FRAGMENT)
    bgPosition = GLES20.glGetAttribLocation(bgProgram, "aPosition")
    bgTexCoord = GLES20.glGetAttribLocation(bgProgram, "aTexCoord")

    ptProgram = buildProgram(PT_VERTEX, PT_FRAGMENT)
    ptPosition = GLES20.glGetAttribLocation(ptProgram, "aPosition")
    ptColor = GLES20.glGetAttribLocation(ptProgram, "aColor")
    ptMvpLoc = GLES20.glGetUniformLocation(ptProgram, "uMVP")

    val cam = IntArray(1)
    GLES20.glGenTextures(1, cam, 0)
    cameraTexture = cam[0]
    GLES20.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, cameraTexture)
    GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES,
        GLES20.GL_TEXTURE_MIN_FILTER, GLES20.GL_LINEAR)
    GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES,
        GLES20.GL_TEXTURE_MAG_FILTER, GLES20.GL_LINEAR)

    val vbo = IntArray(1)
    GLES20.glGenBuffers(1, vbo, 0)
    ptVbo = vbo[0]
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

  private var lastStatus: String? = null

  /** Emit a state string to the HUD only when it changes. */
  private fun status(s: String) {
    if (s == lastStatus) return
    lastStatus = s
    plugin.emitStatus(s)
  }

  private fun drawFrame() {
    handleLifecycle()

    val session = plugin.glSession ?: run {
      GLES20.glClear(GLES20.GL_COLOR_BUFFER_BIT)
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
      status("Camera unavailable — check permissions, then reopen the scan.")
      return
    } catch (e: Exception) {
      status("AR update failed: ${e.message ?: e.javaClass.simpleName}")
      return
    }

    when (frame.camera.trackingState) {
      TrackingState.TRACKING -> if (!depthSeen) status("Tracking ✓ — waiting for depth…")
      else -> status("Waiting for motion tracking — point the camera at a surface and move slowly.")
    }

    drawCameraBackground(frame)
    if (frameIndex % 2 == 0) copyDepth(frame)
    drawPointInset()
    frameIndex++
  }

  // ── session lifecycle (all on this thread) ───────────────────────────────

  private fun handleLifecycle() {
    val finishReq = plugin.glTakeFinishRequest()
    if (finishReq != null) {
      // Structural planes must be read before the session closes.
      val planesJson = plugin.glSession?.let { plugin.collectPlanesJson(it) }
      // Loop-closure metadata, when the scan closed its own loop (360° pass):
      // the seam offset the de-drift pass can then fuse.
      val loopJson = if (loopTracker.closed) {
          """{"closed":true,"driftMeters":${loopTracker.driftMeters},""" +
              """"pathMeters":${loopTracker.pathMeters}}"""
      } else null
      // Real mesh from the TSDF field (Surface Nets), plus the coloured cloud.
      plugin.fusion.extractMesh { mesh ->
        plugin.fusion.pack { positions, colors ->
          finishReq.complete(
              StructuraCapturePlugin.encodeStm1(mesh.positions, mesh.normals, mesh.indices, mesh.colors),
              StructuraCapturePlugin.encodeStc1(positions, colors),
              planesJson,
              loopJson)
        }
      }
      closeSession()
      return
    }
    if (plugin.glCancelRequested) {
      plugin.fusion.reset()
      closeSession()
      plugin.glAckCancel()
      return
    }
    plugin.glConsumePauseResume()?.let { resume ->
      try {
        if (resume) plugin.glSession?.resume() else plugin.glSession?.pause()
      } catch (_: Exception) {
        // Session already down — nothing to pause/resume.
      }
    }
    if (plugin.glSession == null && plugin.glStartRequested) {
      openSession()
    }
  }

  private fun openSession() {
    try {
      val s = Session(activity)
      // Depth precision: restrict camera configs to depth-capable ones
      // (REQUIRE_AND_MANDATE) — the largest-res config may otherwise be a
      // non-depth camera, leaving raw depth permanently unavailable — then
      // pick the highest CPU image resolution among them.
      val best = try {
        val filter = CameraConfigFilter(s).apply {
          setDepthSensorUsage(
              java.util.EnumSet.of(CameraConfig.DepthSensorUsage.REQUIRE_AND_USE))
        }
        s.getSupportedCameraConfigs(filter)
            .maxByOrNull { it.imageSize.width * it.imageSize.height }
      } catch (_: Exception) {
        null
      }
      // cameraConfig must be applied before configure() (docs order).
      if (best != null) {
        try { s.cameraConfig = best } catch (_: Exception) { }
      }
      val config = com.google.ar.core.Config(s).apply {
        depthMode = com.google.ar.core.Config.DepthMode.AUTOMATIC
        focusMode = com.google.ar.core.Config.FocusMode.AUTO
        updateMode = com.google.ar.core.Config.UpdateMode.LATEST_CAMERA_IMAGE
      }
      s.configure(config)
      s.setCameraTextureName(cameraTexture)
      s.resume()
      plugin.glSession = s
      status("AR session starting — move the phone to wake tracking…")
    } catch (e: Exception) {
      // Camera permission revoked mid-session, ARCore paused, etc. — the status
      // channel surfaces it on the HUD; Dart already gates on permission.
      status("AR session failed: ${e.message ?: e.javaClass.simpleName}")
    }
  }

  private fun closeSession() {
    plugin.glSession?.close()
    plugin.glSession = null
    plugin.glAckFinishSessionClosed()
  }

  // ── camera background ────────────────────────────────────────────────────

  private fun drawCameraBackground(frame: Frame) {
    if (frame.hasDisplayGeometryChanged()) {
      frame.transformCoordinates2d(
          Coordinates2d.OPENGL_NORMALIZED_DEVICE_COORDINATES, NDC_QUAD,
          Coordinates2d.TEXTURE_NORMALIZED, bgUvArray)
      bgUvBuf.clear()
      bgUvBuf.put(bgUvArray)
      bgUvBuf.position(0)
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
      uploadPoints(data.first!!, data.second)
    }
    if (ptCount == 0) return
    if (!previewAnnounced) {
      previewAnnounced = true
      status("Preview ✓ — bottom-left shows the scan so far; circle the object to fill all sides.")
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

  // ── depth: copy → fusion ─────────────────────────────────────────────────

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
    // Raw Depth (unsmoothed, higher per-pixel accuracy + confidence) — the
    // full Depth API's smoothing/interpolation is the wrong source for fusion.
    val depth = try {
      frame.acquireRawDepthImage16Bits()
    } catch (_: Exception) {
      return // NotYetAvailable in the first seconds, or NotTracking
    }
    // Fresh-data gate: between real raw-depth updates (~10 Hz) ARCore hands
    // back a reprojection of the PREVIOUS depth image (same depth timestamp).
    // Integrating those adds nothing. Compare against OUR last-seen depth
    // timestamp — depth and camera timestamps are different streams and must
    // not be compared to each other.
    val ts = depth.timestamp
    if (ts == lastRawDepthTs) {
      depth.close()
      return
    }
    lastRawDepthTs = ts
    try {
      val plane = depth.planes[0]
      val w = depth.width
      val h = depth.height
      val stride = plane.rowStride
      if (depthCopy == null || depthCopyW != w || depthCopyH != h || depthCopyStride != stride) {
        depthCopy = ByteBuffer.allocateDirect(stride * h).order(ByteOrder.nativeOrder())
        depthCopyW = w
        depthCopyH = h
        depthCopyStride = stride
      }
      val copy = depthCopy!!
      copy.clear()
      // Image plane buffers hold rowStride*(h-1) + pixelStride*w bytes — NOT
      // rowStride*h. Over-limiting a duplicate throws IllegalArgumentException,
      // so clamp to what the plane actually has.
      val src = plane.buffer.duplicate()
      src.position(0)
      src.limit(minOf(src.capacity(), stride * h))
      copy.put(src)
      copy.flip()

      val intr = frame.camera.imageIntrinsics
      val focal = intr.focalLength
      val center = intr.principalPoint
      val dims = intr.imageDimensions
      val sx = if (dims[0] > 0) w.toFloat() / dims[0] else 1f
      val sy = if (dims[1] > 0) h.toFloat() / dims[1] else 1f

      // Real object colour: acquire the CPU camera image and copy its YUV
      // planes; the worker projects each fused point back into this image and
      // samples it. NotYetAvailable for the first frames → grey fallback.
      var camY: ByteBuffer? = null
      var camU: ByteBuffer? = null
      var camV: ByteBuffer? = null
      var camW = 0
      var camH = 0
      var camYRow = 0
      var camURow = 0
      var camVRow = 0
      var camYPix = 1
      var camUPix = 1
      var camVPix = 1
      val camImage = try {
        frame.acquireCameraImage()
      } catch (_: Exception) {
        null
      }
      if (camImage != null) {
        try {
          val yP = camImage.planes[0]
          val uP = camImage.planes[1]
          val vP = camImage.planes[2]
          camW = camImage.width
          camH = camImage.height
          camYRow = yP.rowStride
          camURow = uP.rowStride
          camVRow = vP.rowStride
          camYPix = yP.pixelStride
          camUPix = uP.pixelStride
          camVPix = vP.pixelStride
          val needY = camYRow * camH
          val needU = camURow * (camH / 2)
          if (camBufW != camW || camBufH != camH || camYBuf == null ||
              camYBuf!!.capacity() < needY || camUBuf!!.capacity() < needU) {
            camYBuf = ByteBuffer.allocateDirect(needY).order(ByteOrder.nativeOrder())
            camUBuf = ByteBuffer.allocateDirect(needU).order(ByteOrder.nativeOrder())
            camVBuf = ByteBuffer.allocateDirect(needU).order(ByteOrder.nativeOrder())
            camBufW = camW
            camBufH = camH
          }
          fun copyPlane(src: java.nio.ByteBuffer, dst: ByteBuffer, bytes: Int) {
            src.position(0)
            src.limit(minOf(src.capacity(), bytes))
            dst.clear()
            dst.put(src)
            dst.flip()
          }
          copyPlane(yP.buffer.duplicate(), camYBuf!!, needY)
          copyPlane(uP.buffer.duplicate(), camUBuf!!, needU)
          copyPlane(vP.buffer.duplicate(), camVBuf!!, needU)
          camY = camYBuf
          camU = camUBuf
          camV = camVBuf
        } finally {
          camImage.close()
        }
      }

      // Confidence image (same dimensions as depth): gates motion-smear
      // pixels in the fusion worker. NotYetAvailable early → no gating.
      var conf: ByteBuffer? = null
      var confRow = 0
      val confImage = try {
        frame.acquireRawDepthConfidenceImage()
      } catch (_: Exception) {
        null
      }
      if (confImage != null) {
        try {
          val cp = confImage.planes[0]
          confRow = cp.rowStride
          if (confBuf == null || confBufW != w || confBufStride != confRow) {
            confBuf = ByteBuffer.allocateDirect(confRow * h).order(ByteOrder.nativeOrder())
            confBufW = w
            confBufStride = confRow
          }
          val src = cp.buffer.duplicate()
          src.position(0)
          src.limit(minOf(src.capacity(), confRow * h))
          confBuf!!.clear()
          confBuf!!.put(src)
          confBuf!!.flip()
          conf = confBuf
        } finally {
          confImage.close()
        }
      }

      plugin.fusion.submit(
          ScanFusion.DepthFrame(
              copy, w, h, stride, frame.camera.pose,
              focal[0] * sx, focal[1] * sy, center[0] * sx, center[1] * sy,
              camY, camU, camV, camW, camH,
              camYRow, camURow, camVRow, camYPix, camUPix, camVPix,
              focal[0], focal[1], center[0], center[1],
              conf, confRow))
      depthSeen = true
      status("Depth ✓ — scanning…")
    } finally {
      depth.close()
    }
  }

  @Volatile private var depthSeen = false
  private var lastRawDepthTs = 0L

  fun shutdown() {
    // Session teardown happens on the GL thread; the fusion HandlerThread is
    // plugin-lifetime and must NOT be killed here — later captures reuse it.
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
    private val NDC_QUAD = floatArrayOf(-1f, -1f, 1f, -1f, -1f, 1f, 1f, 1f)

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
  }
}
