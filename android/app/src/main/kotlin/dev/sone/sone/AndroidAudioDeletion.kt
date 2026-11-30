package dev.sone.sone

import android.Manifest
import android.app.Activity
import android.app.RecoverableSecurityException
import android.content.ContentUris
import android.content.IntentSender
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger

/** Authorizes only exact, indexed audio items; never requests storage permissions. */
internal class AndroidAudioDeletion(private val activity: Activity) {
    companion object {
        // Never reuse a code in this process: a late result must not approve a newer request.
        private val nextRequestCode = AtomicInteger(0x4000)
        private const val MAX_DELETE_ITEMS = 2000
        private const val QUERY_CHUNK_SIZE = 200
    }

    private data class AudioItem(
        val uri: Uri,
        val canonicalPath: String,
        val inputPaths: Set<String>,
    )

    private class Operation(val result: MethodChannel.Result) {
        var items: List<AudioItem> = emptyList()
        var nextIndex = 0
        var active: List<AudioItem> = emptyList()
        var requestCode: Int? = null
        val deleted = linkedSetOf<String>()
    }

    private data class Prompt(val items: List<AudioItem>, val sender: IntentSender)
    private data class DeleteOutcome(val deleted: Boolean, val sender: IntentSender? = null)

    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private var pending: Operation? = null
    private var closed = false

    fun request(arguments: Any?, result: MethodChannel.Result) {
        val paths = (arguments as? List<*>)?.filterIsInstance<String>()?.toSet().orEmpty()
        if (closed || pending != null || paths.isEmpty() ||
            Build.VERSION.SDK_INT < Build.VERSION_CODES.Q || !hasAudioPermission()
        ) {
            result.success(emptyList<String>())
            return
        }
        val operation = Operation(result)
        pending = operation
        background(operation, { resolveAudioItems(paths) }) { items ->
            operation.items = items
            advance(operation)
        }
    }

    fun close() {
        if (closed) return
        closed = true
        pending?.let { finish(it) }
        worker.shutdownNow()
    }

    fun onActivityResult(requestCode: Int, resultCode: Int): Boolean {
        val operation = pending ?: return false
        if (operation.requestCode != requestCode) return false
        operation.requestCode = null
        if (resultCode != Activity.RESULT_OK) {
            // Do not follow a cancellation with more confirmation dialogs.
            finish(operation)
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            // createDeleteRequest completes deletion before delivering RESULT_OK.
            background(operation, {
                operation.active.filter { confirmedAbsent(it) }
            }) { deleted ->
                deleted.forEach { operation.deleted.addAll(it.inputPaths) }
                advance(operation)
            }
        } else {
            // Android Q grants authorization; retry the exact delete only once.
            val item = operation.active.single()
            background(operation, { deleteOnQ(item, allowAuthorization = false) }) { outcome ->
                if (outcome.deleted) operation.deleted.addAll(item.inputPaths)
                advance(operation)
            }
        }
        return true
    }

    private fun advance(operation: Operation) {
        if (pending !== operation) return
        if (operation.nextIndex >= operation.items.size || !hasAudioPermission()) {
            finish(operation)
            return
        }
        val batchSize = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) MAX_DELETE_ITEMS else 1
        val end = minOf(operation.nextIndex + batchSize, operation.items.size)
        operation.active = operation.items.subList(operation.nextIndex, end)
        operation.nextIndex = end
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            background(operation, {
                try {
                    val items = operation.active.filter { matches(it) }
                    if (items.isEmpty()) null else Prompt(
                        items,
                        MediaStore.createDeleteRequest(
                            activity.contentResolver,
                            items.map { it.uri },
                        ).intentSender,
                    )
                } catch (_: Exception) {
                    null
                }
            }) { prompt ->
                if (prompt == null) {
                    advance(operation)
                } else {
                    operation.active = prompt.items
                    launch(operation, prompt.sender)
                }
            }
        } else {
            val item = operation.active.single()
            background(operation, { deleteOnQ(item, allowAuthorization = true) }) { outcome ->
                if (outcome.deleted) operation.deleted.addAll(item.inputPaths)
                if (outcome.sender != null) launch(operation, outcome.sender) else advance(operation)
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun launch(operation: Operation, sender: IntentSender) {
        val code = nextRequestCode.getAndIncrement()
        if (code > 0xffff) {
            finish(operation)
            return
        }
        operation.requestCode = code
        try {
            activity.startIntentSenderForResult(sender, code, null, 0, 0, 0)
        } catch (_: Exception) {
            operation.requestCode = null
            advance(operation)
        }
    }

    private fun finish(operation: Operation) {
        if (pending !== operation) return
        pending = null
        operation.result.success(operation.deleted.toList())
    }

    private fun <T> background(operation: Operation, work: () -> T, complete: (T) -> Unit) {
        worker.execute {
            val value = work()
            main.post {
                if (!closed && pending === operation) complete(value)
            }
        }
    }

    private fun hasAudioPermission(): Boolean {
        val permission = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            Manifest.permission.READ_MEDIA_AUDIO
        } else {
            Manifest.permission.READ_EXTERNAL_STORAGE
        }
        return activity.checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED
    }

    private fun canonicalAudioPath(path: String): String? = try {
        val file = File(path)
        if (!file.isAbsolute || path.contains('\u0000') || file.isDirectory) null
        else file.canonicalPath
    } catch (_: Exception) {
        null
    }

    @Suppress("DEPRECATION")
    private fun resolveAudioItems(paths: Set<String>): List<AudioItem> {
        val inputsByCanonicalPath = linkedMapOf<String, MutableSet<String>>()
        for (path in paths) {
            val canonical = canonicalAudioPath(path) ?: continue
            inputsByCanonicalPath.getOrPut(canonical) { linkedSetOf() }.add(path)
        }
        if (inputsByCanonicalPath.isEmpty()) return emptyList()
        val volumes = try {
            MediaStore.getExternalVolumeNames(activity)
        } catch (_: Exception) {
            return emptyList()
        }
        val candidates = linkedSetOf<String>()
        candidates.addAll(inputsByCanonicalPath.keys)
        inputsByCanonicalPath.values.forEach { candidates.addAll(it) }
        val found = linkedMapOf<String, AudioItem>()
        val ambiguous = hashSetOf<String>()
        for (volume in volumes) {
            val collection = MediaStore.Audio.Media.getContentUri(volume)
            for (chunk in candidates.chunked(QUERY_CHUNK_SIZE)) {
                try {
                    activity.contentResolver.query(
                        collection,
                        arrayOf(MediaStore.Audio.Media._ID, MediaStore.Audio.Media.DATA),
                        "${MediaStore.Audio.Media.DATA} IN (${chunk.joinToString(",") { "?" }})",
                        chunk.toTypedArray(),
                        null,
                    )?.use { cursor ->
                        while (cursor.moveToNext()) {
                            val canonical = canonicalAudioPath(cursor.getString(1) ?: continue) ?: continue
                            val inputs = inputsByCanonicalPath[canonical] ?: continue
                            val id = cursor.getLong(0)
                            if (id <= 0) continue
                            val uri = ContentUris.withAppendedId(collection, id)
                            val previous = found[canonical]
                            if (previous != null && previous.uri != uri) ambiguous.add(canonical)
                            found[canonical] = AudioItem(uri, canonical, inputs)
                        }
                    }
                } catch (_: Exception) {
                    // Unavailable volumes or unreadable rows stay failed, not deleted.
                }
            }
        }
        return found.filterKeys { it !in ambiguous }.values.toList()
    }

    @Suppress("DEPRECATION")
    private fun matches(item: AudioItem): Boolean = try {
        activity.contentResolver.query(
            item.uri,
            arrayOf(MediaStore.Audio.Media.DATA),
            null,
            null,
            null,
        )?.use { cursor ->
            cursor.moveToFirst() &&
                canonicalAudioPath(cursor.getString(0) ?: "") == item.canonicalPath
        } == true
    } catch (_: Exception) {
        false
    }

    private fun confirmedAbsent(item: AudioItem): Boolean = try {
        hasAudioPermission() && activity.contentResolver.query(
            item.uri,
            arrayOf(MediaStore.Audio.Media._ID),
            null,
            null,
            null,
        )?.use { cursor ->
            !cursor.moveToFirst() && !File(item.canonicalPath).exists()
        } == true
    } catch (_: Exception) {
        false
    }

    private fun deleteOnQ(item: AudioItem, allowAuthorization: Boolean): DeleteOutcome {
        if (!hasAudioPermission() || !matches(item)) return DeleteOutcome(false)
        return try {
            val removed = activity.contentResolver.delete(item.uri, null, null)
            DeleteOutcome(removed > 0 && confirmedAbsent(item))
        } catch (error: RecoverableSecurityException) {
            if (allowAuthorization) DeleteOutcome(false, error.userAction.actionIntent.intentSender)
            else DeleteOutcome(false)
        } catch (_: Exception) {
            DeleteOutcome(false)
        }
    }
}
