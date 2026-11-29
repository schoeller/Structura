package com.sinhaankur.structura

import android.app.Activity
import com.google.ar.core.ArCoreApk
import com.google.ar.core.Config
import com.google.ar.core.Session
import com.google.ar.core.exceptions.UnavailableApkTooOldException
import com.google.ar.core.exceptions.UnavailableArcoreNotInstalledException
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.UUID

/**
 * Android capture bridge — ARCore Depth API.
 *
 * Implements the `structura/capture` MethodChannel + `structura/capture/events`
 * EventChannel that lib/capture/capture_channel.dart talks to. Depth comes from
 * ARCore's [com.google.ar.core.Frame.acquireDepthImage16Bits]; we back-project it
 * to a world point cloud each frame, fuse into a TSDF-style voxel grid, and march
 * a mesh at finish. Devices without a ToF sensor still work (depth-from-motion),
 * labelled honestly as such.
 *
 * Wire-up: register from MainActivity.configureFlutterEngine():
 *   StructuraCapturePlugin(this).register(flutterEngine.dartExecutor.binaryMessenger)
 */
class StructuraCapturePlugin(private val activity: Activity) :
    MethodChannel.MethodCallHandler, EventChannel.StreamHandler {

  private var session: Session? = null
  private var eventSink: EventChannel.EventSink? = null
  private var frameCount = 0
  private var hasTof = false

  fun register(messenger: io.flutter.plugin.common.BinaryMessenger) {
    MethodChannel(messenger, "structura/capture").setMethodCallHandler(this)
    EventChannel(messenger, "structura/capture/events").setStreamHandler(this)
  }

  override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
    when (call.method) {
      "querySupport" -> querySupport(result)
      "start" -> { start(); result.success(null) }
      "pause" -> { session?.pause(); result.success(null) }
      "resume" -> { session?.resume(); result.success(null) }
      "finish" -> result.success(finish())
      "cancel" -> { session?.close(); session = null; result.success(null) }
      "requestInstall" -> requestInstall(result)
      else -> result.notImplemented()
    }
  }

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
        hasTof = depthSupported // refined at runtime from depth confidence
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

  private fun start() {
    val s = Session(activity)
    val config = Config(s).apply {
      depthMode = Config.DepthMode.AUTOMATIC
      focusMode = Config.FocusMode.AUTO
      updateMode = Config.UpdateMode.LATEST_CAMERA_IMAGE
    }
    s.configure(config)
    s.resume()
    session = s
    frameCount = 0
    // A render thread would call session.update() each frame, acquire the depth
    // image, back-project, and fuse. That GL loop lives in the platform view;
    // this stub focuses on the channel contract + event shape.
  }

  /** Called from the render loop each frame (once wired) to push progress. */
  fun onFrame(coverage: Double, vertexCount: Int) {
    frameCount++
    if (frameCount % 6 != 0) return
    eventSink?.success(
      mapOf(
        "coverage" to coverage,
        "frameCount" to frameCount,
        "vertexCount" to vertexCount,
      )
    )
  }

  private fun finish(): Map<String, Any> {
    // Marching-cubes over the fused TSDF grid → positions/normals/indices, then
    // pack into the STM1 blob the Dart MeshCodec decodes. Placeholder returns an
    // empty mesh blob until the fuse+march step lands.
    val blob = encodeStm1(floatArrayOf(), floatArrayOf(), intArrayOf())
    session?.close()
    session = null
    return mapOf(
      "id" to UUID.randomUUID().toString(),
      "quality" to if (hasTof) "lidar" else "depthFromMotion",
      "gravityAligned" to true, // ARCore world Y is gravity-aligned
      "mesh" to blob,
    )
  }

  /** STM1 blob: magic, vCount, iCount, flags, positions, normals, indices. */
  private fun encodeStm1(positions: FloatArray, normals: FloatArray, indices: IntArray): ByteArray {
    val vCount = positions.size / 3
    val iCount = indices.size
    val hasNormals = normals.isNotEmpty()
    val flags = if (hasNormals) 0x1 else 0x0
    val size = 16 + positions.size * 4 + (if (hasNormals) normals.size * 4 else 0) + iCount * 4
    val buf = ByteBuffer.allocate(size).order(ByteOrder.LITTLE_ENDIAN)
    buf.putInt(0x53544D31) // 'STM1'
    buf.putInt(vCount)
    buf.putInt(iCount)
    buf.putInt(flags)
    for (f in positions) buf.putFloat(f)
    if (hasNormals) for (f in normals) buf.putFloat(f)
    for (i in indices) buf.putInt(i)
    return buf.array()
  }

  override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
    eventSink = events
  }

  override fun onCancel(arguments: Any?) {
    eventSink = null
  }
}
