package com.sinhaankur.structura

import android.app.Activity
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import com.google.ar.core.ArCoreApk
import com.google.ar.core.Config
import com.google.ar.core.Plane
import com.google.ar.core.Session
import com.google.ar.core.TrackingState
import com.google.ar.core.exceptions.UnavailableApkTooOldException
import com.google.ar.core.exceptions.UnavailableArcoreNotInstalledException
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * Android capture bridge — ARCore Depth API.
 *
 * Implements the `structura/capture` MethodChannel + `structura/capture/events`
 * EventChannel that lib/capture/capture_channel.dart talks to. Depth comes from
 * ARCore's [com.google.ar.core.Frame.acquireDepthImage16Bits]; [ArDepthRenderer]
 * (the `structura/ar_view` platform view) owns the render loop: camera
 * background, depth PiP, and per-frame depth copies fed to [ScanFusion], which
 * voxel-hashes world points. `finish` packs the fused cloud into an STC1 blob
 * (plus an empty STM1 mesh — meshing/marching cubes is the next build).
 *
 * Threading contract: ARCore session calls happen ONLY on the GL render thread.
 * Channel calls arrive on the platform thread and communicate through volatile
 * flags ([glStartRequested], [glCancelRequested], [finishRequest]) the renderer
 * consumes each frame; `finish` replies asynchronously (extraction can take
 * seconds — the platform thread is never blocked).
 */
class StructuraCapturePlugin(private val activity: Activity) :
    MethodChannel.MethodCallHandler, EventChannel.StreamHandler, ScanFusion.ProgressListener {

  private var eventSink: EventChannel.EventSink? = null
  private var frameCount = 0
  private val mainHandler = Handler(Looper.getMainLooper())

  val fusion = ScanFusion().apply { setProgressListener(this@StructuraCapturePlugin) }

  // ── session state machine — session touched only on the GL thread ────────
  @Volatile var glSession: Session? = null
  @Volatile var glStartRequested = false
    private set
  @Volatile private var glPauseRequested = false
  @Volatile private var glResumeRequested = false
  @Volatile private var cancelRequested = false
  @Volatile private var finishRequest: FinishRequest? = null
  @Volatile private var pendingVoxelSize = 0.03f

  fun register(messenger: io.flutter.plugin.common.BinaryMessenger) {
    MethodChannel(messenger, "structura/capture").setMethodCallHandler(this)
    EventChannel(messenger, "structura/capture/events").setStreamHandler(this)
  }

  override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
    when (call.method) {
      "querySupport" -> querySupport(result)
      "start" -> {
        start(
            (call.argument<Any>("voxelSize") as? Number)?.toFloat() ?: 0.03f,
            (call.argument<Any>("minDepth") as? Number)?.toFloat() ?: 0.2f,
            (call.argument<Any>("maxDepth") as? Number)?.toFloat() ?: 12f)
        result.success(null)
      }
      "pause" -> { glPauseRequested = true; result.success(null) }
      "resume" -> { glResumeRequested = true; result.success(null) }
      "finish" -> finish(result)
      "cancel" -> { cancelRequested = true; result.success(null) }
      "requestInstall" -> requestInstall(result)
      "runSelfTest" -> runSelfTest(result)
      else -> result.notImplemented()
    }
  }

  private fun start(voxelSize: Float, minDepth: Float, maxDepth: Float) {
    pendingVoxelSize = voxelSize
    fusion.voxelSizeMeters = voxelSize
    fusion.minDepthMeters = minDepth
    fusion.maxDepthMeters = maxDepth
    fusion.reset()
    frameCount = 0
    glStartRequested = true
  }

  // ── support query (async availability — see querySupport docs) ───────────

  /**
   * Async availability check. `checkAvailability()` (sync) can answer
   * UNKNOWN_CHECKING on the first call in a fresh process while Google Play
   * resolves device support — `isSupported` is false there, so the sync call
   * misreports perfectly capable phones as unsupported. The async variant
   * waits out the transient state before the callback fires.
   */
  private fun querySupport(result: MethodChannel.Result) {
    ArCoreApk.getInstance().checkAvailabilityAsync(activity) { availability ->
      if (!availability.isSupported) {
        val reason = when (availability) {
          ArCoreApk.Availability.UNSUPPORTED_DEVICE_NOT_CAPABLE ->
            "This phone isn't ARCore-capable, so there's no depth API to scan with."
          else ->
            "ARCore support couldn't be confirmed yet — try again in a moment."
        }
        result.success(mapOf("supported" to false, "quality" to "unknown", "reason" to reason))
        return@checkAvailabilityAsync
      }
      // A Session is needed to know if the Depth API is available on this hardware.
      try {
        val s = Session(activity)
        val depthSupported = s.isDepthModeSupported(Config.DepthMode.AUTOMATIC)
        // ToF presence is not directly exposed; AUTOMATIC uses ToF where present and
        // falls back to depth-from-motion. ARCore doesn't let us distinguish the two
        // at query time, so the honest label is depth-from-motion until capture
        // refines it from depth-confidence data.
        s.close()
        if (depthSupported) {
          result.success(mapOf("supported" to true, "quality" to "depthFromMotion"))
        } else {
          result.success(mapOf(
            "supported" to false,
            "quality" to "unknown",
            "reason" to "ARCore works on this phone, but it isn't on Google's Depth API device list — no depth data to scan with.",
          ))
        }
      } catch (e: UnavailableArcoreNotInstalledException) {
        result.success(mapOf(
          "supported" to false,
          "quality" to "unknown",
          "reason" to "Google Play Services for AR isn't installed on this phone.",
          "canInstall" to true,
        ))
      } catch (e: UnavailableApkTooOldException) {
        result.success(mapOf(
          "supported" to false,
          "quality" to "unknown",
          "reason" to "Google Play Services for AR is too old — update it in the Play Store.",
          "canInstall" to true,
        ))
      } catch (e: Exception) {
        result.success(mapOf("supported" to false, "quality" to "unknown", "reason" to (e.message ?: "ARCore error")))
      }
    }
  }

  /**
   * Launch the Play Store page for Google Play Services for AR when it is
   * missing or outdated. Replies with the resulting status: "INSTALL_REQUESTED"
   * (Play was launched — re-query support when the user comes back) or
   * "INSTALLED" (ARCore was already current).
   */
  private fun requestInstall(result: MethodChannel.Result) {
    try {
      val status = ArCoreApk.getInstance().requestInstall(activity, true)
      result.success(status.name)
    } catch (e: Exception) {
      result.error("arcore-install", e.message ?: "Could not launch the ARCore install.", null)
    }
  }

  /**
   * Run the staged [ScanFusionSelfTest] and reply with
   * `{ report: String(json), device: String(json), durationMs: Long }` — or
   * `{ error, device }` if the engine threw. Two things matter here:
   *
   *  - the test BLOCKS up to 15 s on the fusion worker's extraction latch, so
   *    it runs on its own thread — the platform thread only delivers the reply;
   *  - device capability checks ride along, so the diagnostics screen can
   *    distinguish "fusion pipeline broken" from "device never could".
   */
  private fun runSelfTest(result: MethodChannel.Result) {
    ArCoreApk.getInstance().checkAvailabilityAsync(activity) { availability ->
      val device = JSONObject()
      try {
        device.put("model", "${Build.MANUFACTURER} ${Build.MODEL}".trim())
        device.put("android", "Android ${Build.VERSION.RELEASE} (API ${Build.VERSION.SDK_INT})")
        device.put("arcoreSupported", availability.isSupported)
        var depthSupported = false
        if (availability.isSupported) {
          // Diagnostics only — no live session exists off the capture screen,
          // and any failure here is itself the answer, not a crash.
          try {
            val s = Session(activity)
            depthSupported = s.isDepthModeSupported(Config.DepthMode.AUTOMATIC)
            s.close()
          } catch (_: Exception) {
          }
        }
        device.put("depthModeSupported", depthSupported)
      } catch (_: Exception) {
      }
      Thread {
        val reply: Map<String, Any> = try {
          val t0 = SystemClock.elapsedRealtime()
          val report = ScanFusionSelfTest.run()
          mapOf(
              "report" to report.toJson(),
              "device" to device.toString(),
              "durationMs" to (SystemClock.elapsedRealtime() - t0))
        } catch (t: Throwable) {
          // Throwable, not Exception: an Error (the original release crashed
          // with a StackOverflowError here) must surface as an error outcome,
          // never escape the thread and kill the app.
          mapOf("error" to "${t.javaClass.simpleName}: ${t.message}", "device" to device.toString())
        }
        mainHandler.post { result.success(reply) }
      }.start()
    }
  }

  // ── finish: fuse handshake with the GL thread ────────────────────────────

  private fun finish(result: MethodChannel.Result) {
    // Reply ASYNC: Surface-Nets extraction over a dense field can take
    // seconds — blocking the platform thread here would ANR the app.
    val req = FinishRequest()
    finishRequest = req
    req.onDeliver = { payload -> mainHandler.post { result.success(payload) } }
  }

  class FinishRequest {
    val latch = CountDownLatch(1)
    @Volatile var meshBlob: ByteArray? = null
      private set
    @Volatile var cloudBlob: ByteArray? = null
      private set
    @Volatile var planesJson: String? = null
      private set
    @Volatile var loopJson: String? = null
      private set
    var onDeliver: ((Map<String, Any>) -> Unit)? = null

    fun complete(mesh: ByteArray, cloud: ByteArray, planes: String?, loop: String? = null) {
      meshBlob = mesh
      cloudBlob = cloud
      planesJson = planes
      loopJson = loop
      val out = linkedMapOf<String, Any>(
          "id" to UUID.randomUUID().toString(),
          "quality" to "depthFromMotion",
          "gravityAligned" to true,
          "mesh" to mesh,
      )
      cloudBlob?.let { out["pointCloud"] = it }
      planesJson?.let { out["planes"] = it }
      loopJson?.let { out["loop"] = it }
      onDeliver?.invoke(out)
      latch.countDown()
    }
  }

  // ── GL-thread accessors (renderer ↔ plugin handshake) ────────────────────

  fun glTakeFinishRequest(): FinishRequest? {
    val r = finishRequest
    if (r != null) finishRequest = null
    return r
  }

  /**
   * Structural recognition layer: all fully-tracked ARCore planes as JSON.
   * ARCore's strongest indoor primitive — walls/floors/ceilings with metric
   * extents — and the base of the civil-engineering scene model. Collected on
   * the GL session thread before teardown.
   */
  fun collectPlanesJson(session: Session): String {
    val arr = JSONArray()
    for (p in session.getAllTrackables(Plane::class.java)) {
      if (p.trackingState != TrackingState.TRACKING) continue
      if (p.subsumedBy != null) continue // fully contained in another plane
      val o = JSONObject()
      o.put("type", p.type.name)
      val c = p.centerPose.translation
      o.put("cx", c[0].toDouble())
      o.put("cy", c[1].toDouble())
      o.put("cz", c[2].toDouble())
      // plane normal = pose Y axis
      val n = p.centerPose.rotateVector(floatArrayOf(0f, 1f, 0f))
      o.put("nx", n[0].toDouble())
      o.put("ny", n[1].toDouble())
      o.put("nz", n[2].toDouble())
      o.put("extentX", p.extentX.toDouble())
      o.put("extentZ", p.extentZ.toDouble())
      o.put("polygonVertices", p.polygon.remaining() / 2)
      // Real outline geometry (§6.4): the plane's boundary polygon, transformed
      // to WORLD coords here on the GL thread that owns the session. Plane-local
      // polygon coords are (x, z) pairs around centerPose; y is 0 in that frame.
      val poly = p.polygon
      val nv = poly.remaining() / 2
      if (nv >= 3) {
        val world = JSONArray()
        for (i in 0 until nv) {
          val wp = p.centerPose.transformPoint(floatArrayOf(poly.get(2 * i), 0f, poly.get(2 * i + 1)))
          world.put(wp[0].toDouble())
          world.put(wp[1].toDouble())
          world.put(wp[2].toDouble())
        }
        o.put("polygon", world)
      }
      arr.put(o)
    }
    Log.w("ScanFusion", "planes tracked: ${arr.length()}")
    return arr.toString()
  }

  val glCancelRequested: Boolean get() = cancelRequested

  fun glAckCancel() {
    cancelRequested = false
    glStartRequested = false
  }

  fun glAckFinishSessionClosed() {
    glStartRequested = false
  }

  fun glConsumePauseResume(): Boolean? = when {
    glPauseRequested -> { glPauseRequested = false; false }
    glResumeRequested -> { glResumeRequested = false; true }
    else -> null
  }

  // ── events ───────────────────────────────────────────────────────────────

  @Volatile private var lastCoverage = 0.0
  @Volatile private var lastVertexCount = 0

  /** Progress from the fusion worker (main thread, throttled by the worker). */
  override fun onProgress(
      coverage: Double,
      vertexCount: Int,
      frameMsAvg: Float,
      frameMsMax: Float,
  ) {
    lastCoverage = coverage
    lastVertexCount = vertexCount
    frameCount++
    eventSink?.success(
        mapOf(
            "coverage" to coverage,
            "frameCount" to frameCount,
            "vertexCount" to vertexCount,
            "frameMsAvg" to frameMsAvg.toDouble(),
            "frameMsMax" to frameMsMax.toDouble(),
        )
    )
  }

  /** Human-readable capture state (AR session/tracking/depth) for the HUD. */
  fun emitStatus(status: String) {
    mainHandler.post {
      eventSink?.success(
          mapOf(
              "coverage" to lastCoverage,
              "frameCount" to frameCount,
              "vertexCount" to lastVertexCount,
              "status" to status,
          )
      )
    }
  }

  /**
   * Loop closure detected (GL thread → main): the camera physically returned
   * to its start after a full orbit, and the tracker measured how far ARCore's
   * world thinks the two spots are apart — the seam offset the de-drift pass
   * can fuse. Told to the HUD once, live, and shipped in finish()'s payload.
   */
  fun onLoopClosed(driftMeters: Float, pathMeters: Float) {
    mainHandler.post {
      eventSink?.success(
          mapOf(
              "coverage" to lastCoverage,
              "frameCount" to frameCount,
              "vertexCount" to lastVertexCount,
              "loopClosed" to true,
              "driftMeters" to driftMeters.toDouble(),
              "pathMeters" to pathMeters.toDouble(),
          )
      )
    }
  }

  fun emitError(message: String) {
    Log.w("StructuraCapture", message)
    emitStatus(message)
  }

  override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
    eventSink = events
  }

  override fun onCancel(arguments: Any?) {
    eventSink = null
  }

  // ── wire format ──────────────────────────────────────────────────────────

  companion object {
    /** STM1 mesh blob: magic, vCount, iCount, flags, positions, [normals],
     *  [colors], indices. */
    fun encodeStm1(
      positions: FloatArray,
      normals: FloatArray = FloatArray(0),
      indices: IntArray = IntArray(0),
      colors: ByteArray? = null,
    ): ByteArray {
      val hasNormals = normals.isNotEmpty()
      val hasColors = colors != null && colors.isNotEmpty()
      val flags = (if (hasNormals) 0x1 else 0x0) or (if (hasColors) 0x2 else 0x0)
      val size = 16 + positions.size * 4 + (if (hasNormals) normals.size * 4 else 0) +
          (if (hasColors) colors.size else 0) + indices.size * 4
      val buf = ByteBuffer.allocate(size).order(ByteOrder.LITTLE_ENDIAN)
      buf.putInt(0x53544D31) // 'STM1'
      buf.putInt(positions.size / 3)
      buf.putInt(indices.size)
      buf.putInt(flags)
      for (f in positions) buf.putFloat(f)
      if (hasNormals) for (f in normals) buf.putFloat(f)
      if (hasColors) buf.put(colors)
      for (i in indices) buf.putInt(i)
      return buf.array()
    }

    /**
     * STC1 point-cloud blob: magic, pCount, flags (bit0 = has RGBA colours),
     * positions, then colours (4 bytes/point, matching MeshCodec.decodeCloud).
     */
    fun encodeStc1(positions: FloatArray, colors: ByteArray? = null): ByteArray {
      val hasColors = colors != null && colors.isNotEmpty()
      val size = 12 + positions.size * 4 + (if (hasColors) colors.size else 0)
      val buf = ByteBuffer.allocate(size).order(ByteOrder.LITTLE_ENDIAN)
      buf.putInt(0x53544331) // 'STC1'
      buf.putInt(positions.size / 3)
      buf.putInt(if (hasColors) 0x1 else 0x0)
      for (f in positions) buf.putFloat(f)
      if (hasColors) buf.put(colors)
      return buf.array()
    }
  }
}
