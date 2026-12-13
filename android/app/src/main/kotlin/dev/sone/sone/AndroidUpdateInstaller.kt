package dev.sone.sone

import android.app.Activity
import android.content.ClipData
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.content.pm.Signature
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.core.content.FileProvider
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

class AndroidUpdateFileProvider : FileProvider()

internal object AndroidUpdateInstaller {
    private const val CHANNEL = "dev.sone.sone/updates"
    private const val CACHE_SUBDIRECTORY = "sone-updates"
    private const val APK_MIME_TYPE = "application/vnd.android.package-archive"
    private val apkName = Regex("[a-f0-9]{64}\\.apk")
    private val partialName = Regex("[a-f0-9]{64}\\.apk\\.part")
    private val started = AtomicBoolean()
    private val worker = Executors.newSingleThreadExecutor()

    fun register(activity: Activity, messenger: BinaryMessenger): MethodChannel {
        val context = activity.applicationContext
        if (started.compareAndSet(false, true)) {
            worker.execute {
                // Clean up interrupted downloads and already-installed / obsolete APKs.
                runCatching {
                    pruneUpdateCache(context)
                }
            }
        }
        return MethodChannel(messenger, CHANNEL).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "getUpdateDirectory" -> worker.execute {
                        try {
                            result.success(updateDirectory(context).absolutePath)
                        } catch (_: Exception) {
                            result.error("update_directory", null, null)
                        }
                    }
                    "installUpdate" -> install(
                        activity,
                        call.argument<String>("path"),
                        call.argument<String>("version"),
                        result,
                    )
                    else -> result.notImplemented()
                }
            }
        }
    }

    private fun install(activity: Activity, path: String?, version: String?, result: MethodChannel.Result) {
        worker.execute {
            try {
                if (path == null || version.isNullOrEmpty()) throw InvalidApk()
                val context = activity.applicationContext
                val file = requirePrivateApk(context, path)
                validateApk(context, file, version)
                val needsPermission = Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                    !context.packageManager.canRequestPackageInstalls()
                val intent = if (needsPermission) {
                    Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.fromParts("package", context.packageName, null))
                } else {
                    packageInstallerIntent(context, file)
                }
                activity.runOnUiThread {
                    try {
                        if (activity.isFinishing || activity.isDestroyed || !activity.hasWindowFocus()) {
                            throw IOException("Update confirmation requires the foreground app.")
                        }
                        activity.startActivity(intent)
                        result.success(if (needsPermission) "permissionNeeded" else "opened")
                    } catch (_: Exception) {
                        result.error("installer_failed", null, null)
                    }
                }
            } catch (_: InvalidApk) {
                result.error("invalid_apk", null, null)
            } catch (_: IncompatibleSignature) {
                result.error("incompatible_signature", null, null)
            } catch (_: Exception) {
                result.error("installer_failed", null, null)
            }
        }
    }

    @Suppress("DEPRECATION") // minSdk 24: use legacy signatures and versionCode before API 28.
    private fun pruneUpdateCache(context: Context) {
        val dir = updateDirectory(context)
        val manager = context.packageManager
        val signingFlags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            PackageManager.GET_SIGNING_CERTIFICATES
        } else {
            PackageManager.GET_SIGNATURES
        }
        val installed = manager.getPackageInfo(context.packageName, signingFlags)
        val installedVersion = versionCode(installed)
        val installedSigners = currentSigners(installed)

        dir.listFiles()?.forEach { file ->
            runCatching {
                when {
                    partialName.matches(file.name) -> file.delete()
                    apkName.matches(file.name) && file.isFile -> {
                        val archive = manager.getPackageArchiveInfo(file.path, signingFlags)
                        val keepPendingUpdate = archive != null &&
                            archive.packageName == context.packageName &&
                            versionCode(archive) > installedVersion &&
                            installedSigners.isNotEmpty() &&
                            currentSigners(archive) == installedSigners
                        if (!keepPendingUpdate) {
                            file.delete()
                        }
                    }
                }
            }
        }
    }

    private fun updateDirectory(context: Context): File {
        val path = File(context.cacheDir.canonicalFile, CACHE_SUBDIRECTORY)
        if (path.canonicalFile != path || (!path.isDirectory && !path.mkdir())) {
            throw IOException("Could not access the private update cache.")
        }
        return path
    }

    private fun requirePrivateApk(context: Context, path: String): File {
        val requested = File(path)
        val canonical = requested.canonicalFile
        if (requested != canonical || canonical.parentFile != updateDirectory(context) ||
            !apkName.matches(canonical.name) || !canonical.isFile || canonical.length() == 0L
        ) {
            throw InvalidApk()
        }
        return canonical
    }

    @Suppress("DEPRECATION") // minSdk 24: use legacy signatures and versionCode before API 28.
    private fun validateApk(context: Context, apk: File, version: String) {
        val manager = context.packageManager
        val signingFlags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            PackageManager.GET_SIGNING_CERTIFICATES
        } else {
            PackageManager.GET_SIGNATURES
        }
        val archive = manager.getPackageArchiveInfo(apk.path, signingFlags) ?: throw InvalidApk()
        val installed = manager.getPackageInfo(context.packageName, signingFlags)
        if (archive.packageName != context.packageName || archive.versionName != version ||
            versionCode(archive) <= versionCode(installed)
        ) {
            throw InvalidApk()
        }
        val current = currentSigners(installed)
        if (current.isEmpty() || current != currentSigners(archive)) throw IncompatibleSignature()
    }

    @Suppress("DEPRECATION")
    private fun versionCode(info: PackageInfo): Long = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
        info.longVersionCode
    } else {
        info.versionCode.toLong()
    }

    @Suppress("DEPRECATION")
    private fun currentSigners(info: PackageInfo): Set<Signature> = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
        info.signingInfo?.apkContentsSigners?.toSet().orEmpty()
    } else {
        info.signatures?.toSet().orEmpty()
    }

    @Suppress("DEPRECATION")
    private fun packageInstallerIntent(context: Context, apk: File): Intent {
        val uri = FileProvider.getUriForFile(context, "${context.packageName}.updates", apk)
        val intent = Intent(Intent.ACTION_INSTALL_PACKAGE).apply {
            setDataAndType(uri, APK_MIME_TYPE)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            clipData = ClipData.newRawUri("Sone update", uri)
        }
        val handler = context.packageManager.queryIntentActivities(
            intent,
            PackageManager.MATCH_DEFAULT_ONLY or PackageManager.MATCH_SYSTEM_ONLY,
        ).firstOrNull()?.activityInfo ?: throw IOException("No system APK installer is available.")
        return intent.setComponent(ComponentName(handler.packageName, handler.name))
    }

    private class InvalidApk : Exception()
    private class IncompatibleSignature : Exception()
}
