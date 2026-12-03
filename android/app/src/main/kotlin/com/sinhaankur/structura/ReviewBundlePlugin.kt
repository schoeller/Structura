package com.sinhaankur.structura

import android.app.Activity
import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract
import android.util.Log
import com.google.ar.core.ArCoreApk
import com.google.ar.core.Config
import com.google.ar.core.Session
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.IOException

/**
 * Pure file-name helpers behind the review-bundle export, kept free of any
 * Android/Flutter class so the JVM tests can exercise them directly.
 */
object BundleNaming {
    /** Used when Dart sends a blank/missing suggestedName. */
    const val DEFAULT_NAME = "structura-review.zip"

    /**
     * Reduce a caller-supplied file name to a single, provider-safe segment:
     * path parts stripped, characters outside the common safe set replaced
     * with "_", and a `.zip` extension guaranteed (case-insensitive check).
     */
    fun sanitizeZipName(raw: String?): String {
        var name = (raw ?: "").trim()
        name = name.substringAfterLast('/').substringAfterLast('\\')
        name = name.replace(Regex("[^A-Za-z0-9._ ()-]"), "_").trim()
        if (name.isEmpty()) return DEFAULT_NAME
        if (!name.endsWith(".zip", ignoreCase = true)) name = "$name.zip"
        return name
    }

    /**
     * First non-colliding variant of [suggested] against [existingNames]
     * (compared case-insensitively — Android mounts are frequently FAT/exFAT,
     * where "Scan.zip" and "SCAN.zip" collide): `name.zip`, then
     * `name-1.zip`, `name-2.zip`, … If [existingNames] is empty the suggested
     * name passes through.
     */
    fun nonCollidingName(suggested: String, existingNames: Set<String>): String {
        if (existingNames.none { it.equals(suggested, ignoreCase = true) }) return suggested
        val dot = suggested.lastIndexOf('.')
        val base = if (dot > 0) suggested.substring(0, dot) else suggested
        val ext = if (dot > 0) suggested.substring(dot) else ""
        var n = 1
        while (n < 10_000) {
            val candidate = "$base-$n$ext"
            if (existingNames.none { it.equals(candidate, ignoreCase = true) }) return candidate
            n++
        }
        return suggested // unreachable in practice; provider will dedupe anyway
    }
}

/**
 * Review-bundle bridge — the `structura/review_bundle` MethodChannel.
 *
 * Two responsibilities, deliberately split from [StructuraCapturePlugin] so
 * the capture channel stays focused on AR session work:
 *
 *  1. `appInfo` — a Map<String, String> of app/device facts for the bundle's
 *     manifest (app name/version/build, manufacturer/model, Android release/
 *     SDK, installed ARCore version, and the depth capability label derived
 *     exactly like `querySupport` on the capture channel).
 *  2. `exportReviewBundle` — saves ONE zip into a folder the user picks via
 *     ACTION_OPEN_DOCUMENT_TREE (Storage Access Framework). By design NO
 *     persistable permission is taken and no storage permission is requested:
 *     the folder is re-picked on every export. The user's pick is consumed
 *     immediately, the bytes are written to a document created inside it, and
 *     the channel resolves with {folderName, fileName} — null if the user
 *     cancelled, or a PlatformException "exportFailed" on any failure.
 *
 * Activity results reach this plugin the classic way: [MainActivity] overrides
 * `onActivityResult` and forwards every result here; [handleActivityResult]
 * consumes exactly the [REQUEST_OPEN_DOCUMENT_TREE] code owned by this plugin.
 */
class ReviewBundlePlugin(private val activity: Activity) : MethodChannel.MethodCallHandler {

    private val mainHandler = Handler(Looper.getMainLooper())

    // Single in-flight export. All three fields are touched ONLY on the
    // platform thread (onMethodCall and onActivityResult both arrive there),
    // so no locking is needed. The zip bytes live in a field only for the
    // picker's lifetime; they are released as soon as the result arrives.
    private var pendingResult: MethodChannel.Result? = null
    private var pendingBytes: ByteArray? = null
    private var pendingName: String? = null

    fun register(messenger: BinaryMessenger) {
        MethodChannel(messenger, CHANNEL).setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "appInfo" -> appInfo(result)
            "exportReviewBundle" -> exportReviewBundle(call, result)
            else -> result.notImplemented()
        }
    }

    // ── appInfo ──────────────────────────────────────────────────────────────

    /**
     * Answers with Map<String, String>. The depth label needs ARCore
     * availability, which can be UNKNOWN_CHECKING right after process start —
     * so, exactly like `querySupport`, the answer is delivered from the async
     * availability callback rather than the sync misreporting variant.
     */
    private fun appInfo(result: MethodChannel.Result) {
        val context: Context = activity
        val info = linkedMapOf<String, String>(
            "appName" to appName(context),
            "appVersion" to appVersion(context),
            "appBuild" to appBuild(context),
            "deviceManufacturer" to Build.MANUFACTURER,
            "deviceModel" to Build.MODEL,
            "androidRelease" to Build.VERSION.RELEASE,
            "androidSdk" to Build.VERSION.SDK_INT.toString(),
            "arcoreVersion" to arcoreVersion(context),
        )
        ArCoreApk.getInstance().checkAvailabilityAsync(context) { availability ->
            info["supportedDepthApi"] = depthApiLabel(activity, availability)
            result.success(info)
        }
    }

    /**
     * Same derivation as StructuraCapturePlugin.querySupport: ARCore does not
     * expose ToF-vs-LiDAR at query time, so genuine depth support is honestly
     * labelled "depthFromMotion". Unsupported capability → "unsupported";
     * anything undetermined (checking/timeout/install errors) → "unknown".
     */
    private fun depthApiLabel(activity: Activity, availability: ArCoreApk.Availability): String {
        if (!availability.isSupported) {
            return if (availability == ArCoreApk.Availability.UNSUPPORTED_DEVICE_NOT_CAPABLE) {
                "unsupported"
            } else {
                "unknown"
            }
        }
        return try {
            val session = Session(activity)
            try {
                val depthSupported = session.isDepthModeSupported(Config.DepthMode.AUTOMATIC)
                if (depthSupported) "depthFromMotion" else "unsupported"
            } finally {
                // One-shot probe session: closed on EVERY path out of the
                // query — a throw here used to leak it.
                try { session.close() } catch (_: Throwable) {}
            }
        } catch (t: Throwable) {
            "unknown"
        }
    }

    /** Manifest label ("Structura"), falling back to the hardcoded name. */
    private fun appName(context: Context): String = try {
        context.packageManager.getApplicationLabel(context.applicationInfo)
            .toString().trim().ifBlank { "Structura" }
    } catch (t: Throwable) {
        "Structura"
    }

    /**
     * Version name/code come from PackageManager, not BuildConfig: AGP 8 no
     * longer generates BuildConfig by default, and PackageManager reads the
     * exact same manifest values the old fields exposed.
     */
    private fun appVersion(context: Context): String =
        try { packageInfo(context).versionName?.takeIf { it.isNotBlank() } ?: "unknown" }
        catch (t: Throwable) { "unknown" }

    private fun appBuild(context: Context): String = try {
        val info = packageInfo(context)
        val code = if (Build.VERSION.SDK_INT >= 28) {
            info.longVersionCode
        } else {
            @Suppress("DEPRECATION")
            info.versionCode.toLong()
        }
        code.toString()
    } catch (t: Throwable) {
        "unknown"
    }

    private fun packageInfo(context: Context): PackageInfo {
        val pm = context.packageManager
        return if (Build.VERSION.SDK_INT >= 33) {
            pm.getPackageInfo(context.packageName, PackageManager.PackageInfoFlags.of(0))
        } else {
            @Suppress("DEPRECATION")
            pm.getPackageInfo(context.packageName, 0)
        }
    }

    /**
     * Installed Google Play Services for AR version (this IS the ARCore
     * runtime — the SDK has no getClientARCoreVersion() API). Package
     * visibility on API 30+ is covered by the <queries> declaration the
     * ARCore AAR itself merges into the manifest, so no manifest edit here.
     */
    private fun arcoreVersion(context: Context): String = try {
        val pm = context.packageManager
        val info = if (Build.VERSION.SDK_INT >= 33) {
            pm.getPackageInfo(ARCORE_PACKAGE, PackageManager.PackageInfoFlags.of(0))
        } else {
            @Suppress("DEPRECATION")
            pm.getPackageInfo(ARCORE_PACKAGE, 0)
        }
        info.versionName?.takeIf { it.isNotBlank() }
            ?: (if (Build.VERSION.SDK_INT >= 28) info.longVersionCode
                else @Suppress("DEPRECATION") info.versionCode.toLong()).toString()
    } catch (t: Throwable) {
        "unknown"
    }

    // ── exportReviewBundle ───────────────────────────────────────────────────

    /**
     * Launches the folder picker. The zip write itself happens in
     * [handleActivityResult] → [writeBundle] once the user has chosen.
     */
    private fun exportReviewBundle(call: MethodCall, result: MethodChannel.Result) {
        val bytes = call.argument<ByteArray>("bytes")
        if (bytes == null) {
            result.error("exportFailed", "Missing 'bytes' (Uint8List) argument.", null)
            return
        }
        if (pendingResult != null) {
            result.error("exportFailed", "An export is already in progress — wait for it to settle.", null)
            return
        }
        pendingResult = result
        pendingBytes = bytes
        pendingName = BundleNaming.sanitizeZipName(call.argument<String>("suggestedName"))
        try {
            val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
            @Suppress("DEPRECATION") // FlutterActivity is not a ComponentActivity; classic forwarding is the pattern here
            activity.startActivityForResult(intent, REQUEST_OPEN_DOCUMENT_TREE)
        } catch (t: Throwable) {
            val failed = pendingResult
            pendingResult = null
            pendingBytes = null
            pendingName = null
            failed?.error("exportFailed", "${t.javaClass.simpleName}: ${t.message}", null)
        }
    }

    /**
     * [MainActivity.onActivityResult] forwards every activity result here.
     * Returns true only when the request code belongs to this plugin —
     * whether or not an export was actually pending (a late result after
     * engine teardown must be consumed, never leaked to other handlers).
     */
    fun handleActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQUEST_OPEN_DOCUMENT_TREE) return false
        val result = pendingResult ?: return true
        val bytes = pendingBytes
        val suggested = pendingName ?: BundleNaming.DEFAULT_NAME
        pendingResult = null
        pendingBytes = null
        pendingName = null

        // Cancel / dismissal / no tree picked: resolve null, not an error.
        if (resultCode != Activity.RESULT_OK || data?.data == null || bytes == null) {
            result.success(null)
            return true
        }
        val treeUri = data.data!!

        // Copy off the platform thread: the zip can be hundreds of MB.
        Thread {
            val outcome = runCatching { writeBundle(activity.contentResolver, treeUri, suggested, bytes) }
            mainHandler.post {
                outcome.fold(
                    onSuccess = { result.success(it) },
                    onFailure = {
                        Log.w(TAG, "export failed: ${it.message}")
                        result.error("exportFailed", it.message ?: "${it.javaClass.simpleName} while writing the bundle.", null)
                    },
                )
            }
        }.start()
        return true
    }

    /**
     * Creates `suggested` inside the picked tree (colliding names become
     * name-1.zip, name-2.zip, …) and copies [bytes] into it. On any failure
     * the half-written document is deleted so no corrupt zip is left behind.
     */
    private fun writeBundle(
        resolver: ContentResolver,
        treeUri: Uri,
        suggested: String,
        bytes: ByteArray,
    ): Map<String, String> {
        val rootDocId = DocumentsContract.getTreeDocumentId(treeUri)
        val parentDocUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, rootDocId)
        val fileName = BundleNaming.nonCollidingName(suggested, existingChildNames(resolver, treeUri))
        val docUri = DocumentsContract.createDocument(resolver, parentDocUri, MIME_ZIP, fileName)
            ?: throw IOException("The selected folder refused to create \"$fileName\".")
        try {
            resolver.openOutputStream(docUri)?.use { out ->
                out.write(bytes)
                out.flush()
            } ?: throw IOException("The selected folder can't be written to.")
        } catch (t: Throwable) {
            try { DocumentsContract.deleteDocument(resolver, docUri) } catch (_: Throwable) {}
            throw IOException("Could not write \"$fileName\" into the selected folder: ${t.message}", t)
        }
        return mapOf(
            "folderName" to (displayNameOf(resolver, treeUri) ?: rootDocId),
            "fileName" to (displayNameOf(resolver, docUri) ?: fileName),
        )
    }

    /** Lowercased child names of the tree's root; empty set if unqueryable. */
    private fun existingChildNames(resolver: ContentResolver, treeUri: Uri): Set<String> = try {
        val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(
            treeUri, DocumentsContract.getTreeDocumentId(treeUri))
        val names = mutableSetOf<String>()
        resolver.query(childrenUri, arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME), null, null, null)
            ?.use { c -> while (c.moveToNext()) c.getString(0)?.let { names.add(it.lowercase()) } }
        names
    } catch (t: Throwable) {
        // The provider will dedupe by itself if we couldn't pre-check.
        emptySet()
    }

    /** Best-effort display name of a tree/document URI ("Downloads", …). */
    private fun displayNameOf(resolver: ContentResolver, uri: Uri): String? = try {
        resolver.query(uri, arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME), null, null, null)
            ?.use { c -> if (c.moveToFirst()) c.getString(0) else null }
    } catch (t: Throwable) {
        null
    }

    companion object {
        private const val TAG = "ReviewBundle"
        const val CHANNEL = "structura/review_bundle"
        const val REQUEST_OPEN_DOCUMENT_TREE = 7201
        private const val MIME_ZIP = "application/zip"
        private const val ARCORE_PACKAGE = "com.google.ar.core"
    }
}
