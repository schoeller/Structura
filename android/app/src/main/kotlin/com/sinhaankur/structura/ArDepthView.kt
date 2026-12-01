package com.sinhaankur.structura

import android.app.Activity
import android.content.Context
import android.opengl.GLSurfaceView
import android.view.View
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory

/**
 * Registers the `structura/ar_view` platform view type: a GLSurfaceView running
 * [ArDepthRenderer] (ARCore camera background + depth PiP + fusion feed).
 *
 * Flutter embeds it with `AndroidView(viewType: 'structura/ar_view')` on the
 * capture screen. One view per capture session; dispose closes the session.
 */
class ArDepthViewFactory(
  private val activity: Activity,
  private val plugin: StructuraCapturePlugin,
) : PlatformViewFactory(StandardMessageCodec.INSTANCE) {

  override fun create(context: Context, viewId: Int, args: Any?): PlatformView =
      ArDepthView(activity, plugin)
}

class ArDepthView(
  activity: Activity,
  private val plugin: StructuraCapturePlugin,
) : PlatformView {

  private val glView = GLSurfaceView(activity)
  private val renderer: ArDepthRenderer

  init {
    glView.setEGLContextClientVersion(2)
    // Explicit RGBA8 + 16-bit depth: the inset point preview depth-tests, so a
    // depth attachment is required (the default chooser usually provides one,
    // but never rely on "usually" for rendering correctness).
    glView.setEGLConfigChooser(8, 8, 8, 0, 16, 0)
    glView.preserveEGLContextOnPause = true
    renderer = ArDepthRenderer(activity, plugin, glView)
    glView.setRenderer(renderer)
    glView.renderMode = GLSurfaceView.RENDERMODE_CONTINUOUSLY
    // GLSurfaceView only starts its render thread in onResume() — and inside a
    // Flutter platform view NOTHING calls the Android lifecycle for us. Without
    // this the renderer never draws a single frame (black surface).
    glView.onResume()
  }

  override fun getView(): View = glView

  override fun dispose() {
    // Route session teardown onto the GL thread, then pause the surface.
    renderer.shutdown()
  }
}
