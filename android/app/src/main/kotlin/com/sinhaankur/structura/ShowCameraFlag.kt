package com.sinhaankur.structura

/**
 * Pure holder for the `setShowCamera` switch — whether the live camera image
 * is drawn at all ([ArDepthRenderer.drawCameraBackground]). Default FALSE:
 * the capture view starts as ONE neutral dark grey
 * ([ArDepthRenderer.HIDDEN_CAMERA_COLOR_RGB]) and the image only returns when
 * the user switches it on, so a flag-off frame never shows the camera.
 * Tracking, depth collection and the world-point preview are unaffected —
 * only the image pass is skipped. [resetForNewStart] is what the plugin's
 * `start` runs (a new capture never inherits a stale flag; the Dart side
 * re-sends the persisted choice right after start returns). @Volatile:
 * written on the platform thread, read by the GL thread every frame.
 * JVM-tested ([ShowCameraFlagTest]) — the plugin itself needs an Activity.
 */
internal class ShowCameraFlag {
    @Volatile private var value = false

    /** The GL thread's per-frame read: draw the camera image, or clear? */
    val enabled: Boolean get() = value

    /** The `setShowCamera` channel method's write side. */
    fun set(enabled: Boolean) {
        value = enabled
    }

    /** A new start re-arms the default: HIDDEN unless Dart re-sends ON. */
    fun resetForNewStart() {
        value = false
    }

    companion object {
        /** Channel method name — the Dart side must spell it identically. */
        const val METHOD = "setShowCamera"

        /** The boolean argument key of [METHOD]. */
        const val ARG_ENABLED = "enabled"

        /**
         * Strict parse of the method's single argument: anything but a
         * Boolean is null — the plugin answers `invalid-argument` and leaves
         * the flag unchanged (a malformed toggle must not flip the image).
         */
        fun parseArgument(raw: Any?): Boolean? = raw as? Boolean
    }
}
