package dev.sone.sone

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.android.FlutterSurfaceView
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

class MainActivity : AudioServiceActivity() {
    companion object {
        private const val CHANNEL = "dev.sone.sone/android_storage"
        private const val REQUEST_CODE_AUDIO = 1001
        private const val REQUEST_CODE_IMAGE = 1002
        private const val MAX_PICKED_IMAGE_BYTES = 24 * 1024 * 1024
    }

    private var pendingPermissionResult: MethodChannel.Result? = null
    private var pendingImageResult: MethodChannel.Result? = null
    private var refreshRate: FlutterRefreshRate? = null
    private var audioDeletion: AndroidAudioDeletion? = null
    private var sleepTimer: AndroidSleepTimer? = null
    private var updateChannel: MethodChannel? = null

    override fun onFlutterSurfaceViewCreated(flutterSurfaceView: FlutterSurfaceView) {
        super.onFlutterSurfaceViewCreated(flutterSurfaceView)
        refreshRate?.dispose()
        refreshRate = FlutterRefreshRate(window, flutterSurfaceView).also { it.start() }
    }

    override fun onPostResume() {
        super.onPostResume()
        refreshRate?.resume()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        refreshRate?.onWindowFocusChanged(hasFocus)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        updateChannel?.setMethodCallHandler(null)
        updateChannel = null
        sleepTimer?.close()
        sleepTimer = null
        refreshRate?.dispose()
        refreshRate = null
        audioDeletion?.close()
        audioDeletion = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onDestroy() {
        sleepTimer?.close()
        sleepTimer = null
        refreshRate?.dispose()
        refreshRate = null
        audioDeletion?.close()
        audioDeletion = null
        super.onDestroy()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        sleepTimer?.handleNewIntent(intent)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        updateChannel = AndroidUpdateInstaller.register(this, flutterEngine.dartExecutor.binaryMessenger)
        sleepTimer?.close()
        sleepTimer = AndroidSleepTimer(this, flutterEngine.dartExecutor.binaryMessenger)
        audioDeletion?.close()
        audioDeletion = AndroidAudioDeletion(this)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "requestAudioPermission" -> handleAudioPermission(result)
                    "pickImage" -> handlePickImage(result)
                    "requestAudioDeletion" -> {
                        val deletion = audioDeletion
                        if (deletion == null) result.success(emptyList<String>())
                        else deletion.request(call.arguments, result)
                    }
                    "shareAudioFile" -> AndroidAudioShare.share(
                        this,
                        call.argument<String>("path"),
                        call.argument<String>("title"),
                        call.argument<String>("artist"),
                        result,
                    )
                    else -> result.notImplemented()
                }
            }
    }

    private fun handlePickImage(result: MethodChannel.Result) {
        if (pendingImageResult != null) {
            result.success(null)
            return
        }
        val intent = Intent(Intent.ACTION_GET_CONTENT).apply {
            type = "image/*"
            addCategory(Intent.CATEGORY_OPENABLE)
        }
        pendingImageResult = result
        try {
            @Suppress("DEPRECATION")
            startActivityForResult(Intent.createChooser(intent, null), REQUEST_CODE_IMAGE)
        } catch (_: Exception) {
            pendingImageResult = null
            result.success(null)
        }
    }

    private fun requiredAudioPermission(): String =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            Manifest.permission.READ_MEDIA_AUDIO
        } else {
            Manifest.permission.READ_EXTERNAL_STORAGE
        }

    private fun handleAudioPermission(result: MethodChannel.Result) {
        val audioPermission = requiredAudioPermission()
        val audioGranted = ContextCompat.checkSelfPermission(this, audioPermission) ==
            PackageManager.PERMISSION_GRANTED
        val needNotifications = Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) !=
            PackageManager.PERMISSION_GRANTED

        if (audioGranted && !needNotifications) {
            result.success(true)
            return
        }
        if (pendingPermissionResult != null) {
            result.success(audioGranted)
            return
        }
        pendingPermissionResult = result
        val permissions = buildList {
            if (!audioGranted) add(audioPermission)
            if (needNotifications) add(Manifest.permission.POST_NOTIFICATIONS)
        }.toTypedArray()
        ActivityCompat.requestPermissions(this, permissions, REQUEST_CODE_AUDIO)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        if (sleepTimer?.onRequestPermissionsResult(requestCode) == true) return
        if (requestCode == REQUEST_CODE_AUDIO) {
            val granted = ContextCompat.checkSelfPermission(
                this,
                requiredAudioPermission(),
            ) == PackageManager.PERMISSION_GRANTED
            pendingPermissionResult?.success(granted)
            pendingPermissionResult = null
            return
        }
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }

    @Suppress("DEPRECATION")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (audioDeletion?.onActivityResult(requestCode, resultCode) == true) return
        if (requestCode == REQUEST_CODE_IMAGE) {
            val result = pendingImageResult
            pendingImageResult = null
            val uri: Uri? = if (resultCode == Activity.RESULT_OK) data?.data else null
            if (result == null) return
            if (uri == null) {
                result.success(null)
                return
            }
            Thread {
                val outPath = copyPickedImage(uri)
                runOnUiThread { result.success(outPath) }
            }.start()
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    private fun copyPickedImage(uri: Uri): String? {
        return try {
            val input = contentResolver.openInputStream(uri) ?: return null
            val target = File(cacheDir, "picked_cover_${System.currentTimeMillis()}.img")
            input.use { stream ->
                target.outputStream().use { out ->
                    val buffer = ByteArray(16 * 1024)
                    var total = 0
                    while (true) {
                        val read = stream.read(buffer)
                        if (read <= 0) break
                        total += read
                        if (total > MAX_PICKED_IMAGE_BYTES) {
                            target.delete()
                            return null
                        }
                        out.write(buffer, 0, read)
                    }
                }
            }
            target.absolutePath
        } catch (_: Exception) {
            null
        }
    }
}
