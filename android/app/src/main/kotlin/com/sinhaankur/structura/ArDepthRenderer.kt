package com.sinhaankur.structura

import android.app.Activity
import android.opengl.GLES11Ext
import android.opengl.GLES20
import android.opengl.GLSurfaceView
import com.google.ar.core.Coordinates2d
import com.google.ar.core.Frame
import com.google.ar.core.Session
import com.google.ar.core.TrackingState
import com.google.ar.core.exceptions.CameraNotAvailableException
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.FloatBuffer
import javax.microedition.khronos.egl.EGLConfig
import javax.microedition.khronos.opengles.GL10

/**
 * ArDepthRenderer — the GL loop behind the capture screen's platform view.
 *
 * Owns ALL ARCore session calls (ARCore requires a single thread): the renderer
 * creates/configures/resumes the session when the plugin raises its start flag,
 * draws the camera background every frame, copies a depth image every other
 * frame to [ScanFusion], and colorizes a copy as a picture-in-picture depth
 * readout so the user sees *what depth sees*, not just the camera.
 *
 * The depth PiP is intentionally a separate inset (not warp-aligned onto the
 * camera image): exact depth-to-color alignment needs per-frame coordinate
 * transforms per pixel; the inset is honest and cheap. Alignment is a later
 * polish.
 */
class ArDepthRenderer(
  private val activity: Activity,
  private val plugin: StructuraCapturePlugin,
  private val glView: GLSurfaceView,
) : GLSurfaceView.Renderer {

  private var width = 1
  private var height = 1
  private var frameIndex = 0
  private var pipTexture = 0
  private var pipW = 0
  private var pipH = 0

  // DEPTH16 copy handed to the fusion worker and the colorizer (reused).
  private var depthCopy: ByteBuffer? = null
  private var depthCopyW = 0
  private var depthCopyH = 0
  private var depthCopyStride = 0
  private val colorBuf = ByteBuffer.allocateDirect(640 * 480 * 4)

  // ── camera background program ────────────────────────────────────────────
  private var bgProgram = 0
  private var bgPosition = 0
  private var bgTexCoord = 0
  private var cameraTexture = 0
  private var bgPosBuf: FloatBuffer = floatBuffer(
      floatArrayOf(-1f, -1f, 1f, -1f, -1f, 1f, 1f, 1f))
  // Heap-backed: transformCoordinates2d writes via the float[] overload, then
  // the array is copied into the GL buffer. (Direct buffers have no backing
  // array — .array() on them throws UnsupportedOperationException.)
  private val bgUvArray = FloatArray(8)
  private var bgUvBuf: FloatBuffer = floatBuffer(bgUvArray)

  // ── depth pip program ────────────────────────────────────────────────────
  private var pipProgram = 0
  private var pipPosition = 0
  private var pipTexCoord = 0
  private var pipPosBuf: FloatBuffer
  private var pipUvBuf: FloatBuffer = floatBuffer(
      floatArrayOf(0f, 1f, 1f, 1f, 0f, 0f, 1f, 0f))

  init {
    // Bottom-left inset: honest depth readout, no warp-alignment pretense.
    pipPosBuf = floatBuffer(floatArrayOf(-0.96f, -0.92f, -0.30f, -0.92f, -0.96f, -0.42f, -0.30f, -0.42f))
  }

  override fun onSurfaceCreated(gl: GL10?, config: EGLConfig?) {
    GLES20.glClearColor(0.04f, 0.05f, 0.07f, 1f)
    bgProgram = buildProgram(BG_VERTEX, BG_FRAGMENT)
    bgPosition = GLES20.glGetAttribLocation(bgProgram, "aPosition")
    bgTexCoord = GLES20.glGetAttribLocation(bgProgram, "aTexCoord")

    pipProgram = buildProgram(TEX_VERTEX, TEX_FRAGMENT)
    pipPosition = GLES20.glGetAttribLocation(pipProgram, "aPosition")
    pipTexCoord = GLES20.glGetAttribLocation(pipProgram, "aTexCoord")

    val tex = IntArray(1)
    GLES20.glGenTextures(1, tex, 0)
    cameraTexture = tex[0]
    GLES20.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, cameraTexture)
    GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES,
        GLES20.GL_TEXTURE_MIN_FILTER, GLES20.GL_LINEAR)
    GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES,
        GLES20.GL_TEXTURE_MAG_FILTER, GLES20.GL_LINEAR)

    val pip = IntArray(1)
    GLES20.glGenTextures(1, pip, 0)
    pipTexture = pip[0]
    GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, pipTexture)
    GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D,
        GLES20.GL_TEXTURE_MIN_FILTER, GLES20.GL_LINEAR)
    GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D,
        GLES20.GL_TEXTURE_MAG_FILTER, GLES20.GL_LINEAR)
    GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D,
        GLES20.GL_TEXTURE_WRAP_S, GLES20.GL_CLAMP_TO_EDGE)
    GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D,
        GLES20.GL_TEXTURE_WRAP_T, GLES20.GL_CLAMP_TO_EDGE)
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
    if (frameIndex % 2 == 0) copyDepth(frame, session)
    // Refresh the PiP texture periodically, but DRAW it every frame — the
    // full-screen camera quad is drawn before it and would otherwise cover it
    // between refreshes (perceived as flicker).
    if (frameIndex % 4 == 1) uploadDepthPip()
    if (pipReady) drawDepthPip()
    frameIndex++
  }

  // ── session lifecycle (all on this thread) ───────────────────────────────

  private fun handleLifecycle() {
    val finishReq = plugin.glTakeFinishRequest()
    if (finishReq != null) {
      plugin.fusion.pack { positions ->
        finishReq.complete(
            plugin.encodeStm1(positions),
            plugin.encodeStc1(positions))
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

  // ── depth: copy → fusion, colorize → pip ─────────────────────────────────

  private fun copyDepth(frame: Frame, session: Session) {
    if (frame.camera.trackingState != TrackingState.TRACKING) return
    val depth = try {
      frame.acquireDepthImage16Bits()
    } catch (_: Exception) {
      return // NotYetAvailable in the first seconds, or NotTracking
    }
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

      plugin.fusion.submit(
          ScanFusion.DepthFrame(
              copy, w, h, stride, frame.camera.pose,
              focal[0] * sx, focal[1] * sy, center[0] * sx, center[1] * sy))
      depthSeen = true
      status("Depth ✓ — scanning…")
    } finally {
      depth.close()
    }
  }

  @Volatile private var depthSeen = false
  @Volatile private var pipReady = false

  private fun uploadDepthPip() {
    val copy = depthCopy ?: return
    val w = depthCopyW
    val h = depthCopyH
    if (w == 0 || h == 0) return
    if (w * h * 4 > colorBuf.capacity()) return // defensive; D_16 max is documented ≤640×480
    val stride = depthCopyStride
    colorBuf.clear()
    // Theme ramp: far = deep teal (#4FD1C5-ish) → near = warm amber.
    var v = 0
    while (v < h) {
      var u = 0
      val row = v * stride
      while (u < w) {
        val i = row + u * 2
        val mm = (copy.get(i).toInt() and 0xFF) or ((copy.get(i + 1).toInt() and 0xFF) shl 8)
        when {
          mm == 0 -> colorBuf.put(BG_PIX)
          else -> {
            val t = ((mm - 200f) / 3800f).coerceIn(0f, 1f)
            colorBuf.put((79f + (255f - 79f) * t).toInt().toByte())
            colorBuf.put((209f + (180f - 209f) * t).toInt().toByte())
            colorBuf.put((197f + (84f - 197f) * t).toInt().toByte())
            colorBuf.put(0xFF.toByte())
          }
        }
        u++
      }
      v++
    }
    colorBuf.flip()

    GLES20.glActiveTexture(GLES20.GL_TEXTURE0)
    GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, pipTexture)
    GLES20.glPixelStorei(GLES20.GL_UNPACK_ALIGNMENT, 1)
    GLES20.glTexImage2D(GLES20.GL_TEXTURE_2D, 0, GLES20.GL_RGBA, w, h, 0,
        GLES20.GL_RGBA, GLES20.GL_UNSIGNED_BYTE, colorBuf)
    pipReady = true
  }

  private fun drawDepthPip() {
    GLES20.glEnable(GLES20.GL_BLEND)
    GLES20.glBlendFunc(GLES20.GL_SRC_ALPHA, GLES20.GL_ONE_MINUS_SRC_ALPHA)
    GLES20.glUseProgram(pipProgram)
    pipPosBuf.position(0)
    GLES20.glVertexAttribPointer(pipPosition, 2, GLES20.GL_FLOAT, false, 0, pipPosBuf)
    pipUvBuf.position(0)
    GLES20.glVertexAttribPointer(pipTexCoord, 2, GLES20.GL_FLOAT, false, 0, pipUvBuf)
    GLES20.glEnableVertexAttribArray(pipPosition)
    GLES20.glEnableVertexAttribArray(pipTexCoord)
    GLES20.glDrawArrays(GLES20.GL_TRIANGLE_STRIP, 0, 4)
    GLES20.glDisableVertexAttribArray(pipPosition)
    GLES20.glDisableVertexAttribArray(pipTexCoord)
    GLES20.glDisable(GLES20.GL_BLEND)
  }

  fun shutdown() {
    glView.queueEvent {
      closeSession()
      plugin.fusion.shutdown()
    }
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
    private val BG_PIX = byteArrayOf(16, 24, 32, 255.toByte())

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

    private const val TEX_VERTEX = """
        attribute vec4 aPosition;
        attribute vec2 aTexCoord;
        varying vec2 vTexCoord;
        void main() {
          gl_Position = aPosition;
          vTexCoord = aTexCoord;
        }
    """

    private const val TEX_FRAGMENT = """
        precision mediump float;
        uniform sampler2D uTexture;
        varying vec2 vTexCoord;
        void main() {
          gl_FragColor = texture2D(uTexture, vTexCoord);
        }
    """
  }
}
