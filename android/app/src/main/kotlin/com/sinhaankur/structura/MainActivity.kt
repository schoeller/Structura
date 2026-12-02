package com.sinhaankur.structura

import android.content.Intent
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.plugins.FlutterPlugin

/// The Android entry point — and where the native capture plugin gets **connected**.
///
/// Without this, the `structura/capture` MethodChannel has no handler on the
/// Android side, so every call from Dart fails with a MissingPluginException and
/// nothing captures. `configureFlutterEngine` is the hook Flutter gives us to wire
/// a hand-written plugin against the engine's messenger.
///
/// `flutter create .` generates the rest of the Android host (Gradle, manifest,
/// the default MainActivity). This file replaces that default MainActivity with
/// one that registers our ARCore-Depth capture plugin.
class MainActivity : FlutterActivity() {
    /// Folder-picking results are forwarded to this plugin (request code
    /// [ReviewBundlePlugin.REQUEST_OPEN_DOCUMENT_TREE] is owned by it).
    private var reviewBundlePlugin: ReviewBundlePlugin? = null

    /// Kept for the Activity lifecycle: nothing else pauses/resumes the ARCore
    /// session when the app is backgrounded/foregrounded.
    private var capturePlugin: StructuraCapturePlugin? = null

    /// Keep the screen on while a capture session is open (start → finish/
    /// cancel/session close): a long scan must not let the phone lock itself
    /// mid-capture. Uses FLAG_KEEP_SCREEN_ON on this window — no WakeLock, no
    /// permission. Called from the plugin's GL-thread session acks (and the
    /// platform thread), so the flag change hops to the UI thread that owns
    /// the window.
    fun setKeepScreenOn(on: Boolean) {
        runOnUiThread {
            if (on) window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            else window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // Register auto-discovered plugins (share_plus, gal, etc.).
        // (GeneratedPluginRegistrant is invoked by the framework in v2 embedding.)

        // Wire OUR capture plugin to the engine's messenger.
        val plugin = StructuraCapturePlugin(this)
        plugin.register(flutterEngine.dartExecutor.binaryMessenger)
        capturePlugin = plugin

        // Wire the review-bundle plugin: app/device info + SAF zip export.
        reviewBundlePlugin = ReviewBundlePlugin(this).also {
            it.register(flutterEngine.dartExecutor.binaryMessenger)
        }

        // The live AR depth view the capture screen embeds. Registered through
        // the plugin binding — the documented path to the platform-view registry.
        flutterEngine.plugins.add(object : FlutterPlugin {
            override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
                binding.platformViewRegistry
                    .registerViewFactory("structura/ar_view", ArDepthViewFactory(this@MainActivity, plugin))
            }

            override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
                // The app engine is going away entirely — now it is safe to
                // stop the fusion worker thread.
                plugin.fusion.shutdown()
            }
        })
    }

    /// The SAF folder picker started by ReviewBundlePlugin reports back here.
    /// Super is called first (it routes to the embedding delegates), then the
    /// plugin consumes exactly the request code it owns.
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (reviewBundlePlugin?.handleActivityResult(requestCode, resultCode, data) == true) return
    }

    /// App backgrounded: pause the AR session through the plugin's lifecycle
    /// seam — the same mechanism as a user pause, so an explicit user pause is
    /// never overridden (see StructuraCapturePlugin.onHostActivityPaused).
    override fun onPause() {
        super.onPause()
        capturePlugin?.onHostActivityPaused()
    }

    /// App foregrounded: the lifecycle resumes the session ONLY when it owns
    /// the pause; a user pause stands until the user resumes (see
    /// StructuraCapturePlugin.onHostActivityResumed).
    override fun onResume() {
        super.onResume()
        capturePlugin?.onHostActivityResumed()
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        reviewBundlePlugin = null
        capturePlugin = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
