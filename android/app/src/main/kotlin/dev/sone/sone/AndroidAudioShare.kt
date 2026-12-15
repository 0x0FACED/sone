package dev.sone.sone

import android.app.Activity
import android.content.ClipData
import android.content.Intent
import androidx.core.content.FileProvider
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.Executors

class AndroidShareFileProvider : FileProvider()

internal object AndroidAudioShare {
    private const val SHARE_SUBDIRECTORY = "shared_tracks"
    private const val MAX_STALE_MS = 60L * 60L * 1000L
    private const val MAX_KEEP_FILES = 4
    private val worker = Executors.newSingleThreadExecutor()

    fun share(
        activity: Activity,
        path: String?,
        title: String?,
        artist: String?,
        result: MethodChannel.Result,
    ) {
        if (path.isNullOrEmpty() || path.contains('\u0000')) {
            result.success(false)
            return
        }
        worker.execute {
            try {
                val source = File(path)
                if (!source.isAbsolute || !source.isFile || !source.canRead()) {
                    activity.runOnUiThread { result.success(false) }
                    return@execute
                }
                val shareDir = File(activity.cacheDir, SHARE_SUBDIRECTORY).apply { mkdirs() }
                pruneOldShares(shareDir)
                val ext = source.extension.lowercase()
                val fileName = buildShareFileName(source.nameWithoutExtension, ext, title, artist)
                val target = File(shareDir, fileName)
                source.inputStream().use { input ->
                    target.outputStream().use { output ->
                        input.copyTo(output)
                    }
                }
                val uri = FileProvider.getUriForFile(
                    activity,
                    "${activity.packageName}.share",
                    target,
                )
                val intent = Intent(Intent.ACTION_SEND).apply {
                    type = mimeTypeForExtension(ext)
                    putExtra(Intent.EXTRA_STREAM, uri)
                    clipData = ClipData.newRawUri(null, uri)
                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                }
                val chooser = Intent.createChooser(intent, null)
                activity.runOnUiThread {
                    try {
                        if (activity.isFinishing || activity.isDestroyed) {
                            result.success(false)
                        } else {
                            activity.startActivity(chooser)
                            result.success(true)
                        }
                    } catch (_: Exception) {
                        result.success(false)
                    }
                }
            } catch (_: Exception) {
                activity.runOnUiThread { result.success(false) }
            }
        }
    }

    private fun pruneOldShares(dir: File) {
        val now = System.currentTimeMillis()
        val files = dir.listFiles()?.filter { it.isFile }?.sortedByDescending { it.lastModified() }.orEmpty()
        files.forEachIndexed { index, file ->
            if (index >= MAX_KEEP_FILES || now - file.lastModified() > MAX_STALE_MS) {
                file.delete()
            }
        }
    }

    private fun buildShareFileName(
        fallbackStem: String,
        ext: String,
        title: String?,
        artist: String?,
    ): String {
        val cleanTitle = title?.trim().orEmpty()
        val cleanArtist = artist?.trim().orEmpty()
        val rawStem = when {
            cleanArtist.isNotEmpty() && cleanTitle.isNotEmpty() -> "$cleanArtist - $cleanTitle"
            cleanTitle.isNotEmpty() -> cleanTitle
            fallbackStem.isNotBlank() -> fallbackStem
            else -> "track"
        }
        val sanitized = rawStem
            .replace(Regex("[/\\\\:*?\"<>|\\x00-\\x1F]"), "_")
            .trim()
            .take(100)
            .ifEmpty { "track" }
        return if (ext.isEmpty()) sanitized else "$sanitized.$ext"
    }

    private fun mimeTypeForExtension(ext: String): String = when (ext) {
        "mp3" -> "audio/mpeg"
        "flac" -> "audio/flac"
        "ogg" -> "audio/ogg"
        "opus" -> "audio/opus"
        "m4a" -> "audio/mp4"
        "aac" -> "audio/aac"
        "wav" -> "audio/wav"
        else -> "audio/*"
    }
}
