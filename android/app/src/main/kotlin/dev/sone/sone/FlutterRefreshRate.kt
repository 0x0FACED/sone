package dev.sone.sone

import android.content.Intent
import android.hardware.display.DisplayManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.Display
import android.view.Surface
import android.view.SurfaceHolder
import android.view.Window
import io.flutter.embedding.android.FlutterSurfaceView
import kotlin.math.roundToInt

/**
 * Coordinates surface frame-rate hints and OEM refresh-rate overrides so Flutter
 * renders at the display's highest supported refresh rate (e.g. 120 Hz on HyperOS).
 */
internal class FlutterRefreshRate(
    private val window: Window,
    private val view: FlutterSurfaceView,
) : SurfaceHolder.Callback, DisplayManager.DisplayListener {
    private val displayManager: DisplayManager? =
        view.context.getSystemService(DisplayManager::class.java)
    private var started = false
    private var disposed = false
    private var lastSurfaceFps = 0f
    private var lastPowerKeeperFps: Int? = null

    fun start() {
        if (disposed || started) return
        started = true
        view.holder.addCallback(this)
        displayManager?.registerDisplayListener(this, Handler(Looper.getMainLooper()))
        apply(forcePowerKeeper = true)
    }

    fun resume() {
        if (disposed) return
        apply(forcePowerKeeper = true)
    }

    fun onWindowFocusChanged(hasFocus: Boolean) {
        if (hasFocus && !disposed) {
            apply(forcePowerKeeper = true)
        }
    }

    fun dispose() {
        if (disposed) return
        disposed = true
        if (started) {
            view.holder.removeCallback(this)
            displayManager?.unregisterDisplayListener(this)
            started = false
        }
    }

    override fun surfaceCreated(holder: SurfaceHolder) {
        apply(forcePowerKeeper = false)
    }

    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
        apply(forcePowerKeeper = false)
    }

    override fun surfaceDestroyed(holder: SurfaceHolder) {
        lastSurfaceFps = 0f
    }

    override fun onDisplayAdded(displayId: Int) = Unit

    override fun onDisplayRemoved(displayId: Int) = Unit

    override fun onDisplayChanged(displayId: Int) {
        if (!disposed) {
            apply(forcePowerKeeper = false)
        }
    }

    private fun apply(forcePowerKeeper: Boolean) {
        if (disposed) return
        val display = resolveDisplay() ?: return
        val active = display.mode
        val preferred =
            display.supportedModes
                .filter {
                    it.physicalWidth == active.physicalWidth &&
                        it.physicalHeight == active.physicalHeight
                }
                .maxByOrNull { it.refreshRate }
                ?: display.supportedModes.maxByOrNull { it.refreshRate }
                ?: return

        val attrs = window.attributes
        if (attrs.preferredDisplayModeId != preferred.modeId) {
            attrs.preferredDisplayModeId = preferred.modeId
            window.attributes = attrs
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val surface = view.holder.surface
            if (surface != null && surface.isValid && lastSurfaceFps != preferred.refreshRate) {
                try {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                        surface.setFrameRate(
                            preferred.refreshRate,
                            Surface.FRAME_RATE_COMPATIBILITY_DEFAULT,
                            Surface.CHANGE_FRAME_RATE_ONLY_IF_SEAMLESS,
                        )
                    } else {
                        surface.setFrameRate(
                            preferred.refreshRate,
                            Surface.FRAME_RATE_COMPATIBILITY_DEFAULT,
                        )
                    }
                    lastSurfaceFps = preferred.refreshRate
                } catch (t: Throwable) {
                    Log.w(TAG, "setFrameRate failed: ${t.message}")
                }
            }
        }

        requestPowerKeeperRate(preferred.refreshRate, force = forcePowerKeeper)
    }

    private fun resolveDisplay(): Display? {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            view.display?.let { return it }
            window.decorView.display?.let { return it }
        }
        return displayManager?.getDisplay(Display.DEFAULT_DISPLAY)
    }

    private fun requestPowerKeeperRate(refreshRate: Float, force: Boolean) {
        val fps = refreshRate.roundToInt()
        if (fps <= 60) return
        if (!force && lastPowerKeeperFps == fps) return
        lastPowerKeeperFps = fps
        try {
            val intent =
                Intent(ACTION_JOYOSE_OVERRIDE_REFRESH_RATE)
                    .setPackage(PACKAGE_POWERKEEPER)
                    .addFlags(Intent.FLAG_RECEIVER_REGISTERED_ONLY)
                    .putExtra(EXTRA_OVERRIDE_PKG_NAME, view.context.packageName)
                    .putExtra(EXTRA_OVERRIDE_FRESHRATE, fps)
            view.context.sendBroadcast(intent)
        } catch (t: Throwable) {
            Log.w(TAG, "PowerKeeper refresh rate broadcast skipped: ${t.message}")
        }
    }

    companion object {
        private const val TAG = "SoneRefreshRate"
        private const val ACTION_JOYOSE_OVERRIDE_REFRESH_RATE =
            "com.xiaomi.joyose.OVERRIDE_GAME_FRESHRATE"
        private const val PACKAGE_POWERKEEPER = "com.miui.powerkeeper"
        private const val EXTRA_OVERRIDE_PKG_NAME = "override_pkg_name"
        private const val EXTRA_OVERRIDE_FRESHRATE = "override_freshrate"
    }
}
