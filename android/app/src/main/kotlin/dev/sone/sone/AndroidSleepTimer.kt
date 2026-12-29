package dev.sone.sone

import android.Manifest
import android.app.Activity
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.os.Build
import android.os.SystemClock
import android.text.format.DateFormat
import android.view.View
import android.widget.RemoteViews
import androidx.core.app.ActivityCompat
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.Date

internal class AndroidSleepTimer(
    private val activity: Activity,
    messenger: BinaryMessenger,
) {
    companion object {
        private const val CHANNEL = "dev.sone.sone/sleep_timer"
        private const val LEGACY_NOTIFICATION_CHANNEL_ID = "sone_sleep_timer"
        private const val NOTIFICATION_CHANNEL_ID = "sone_sleep_timer_v2"
        private const val NOTIFICATION_ID = 4102
        private const val ACTION_OPEN_PLAYER = "dev.sone.sone.ACTION_OPEN_SLEEP_TIMER_PLAYER"
        private const val ACTION_CANCEL_TIMER = "dev.sone.sone.ACTION_CANCEL_SLEEP_TIMER"
        const val REQUEST_CODE_NOTIFICATIONS = 1003
    }

    private data class PendingNotification(
        val deadlineEpochMs: Long?,
        val title: String,
        val body: String,
        val cancelLabel: String,
    )

    private val appContext = activity.applicationContext
    private val notificationManager =
        appContext.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
    private val methodChannel = MethodChannel(messenger, CHANNEL)
    private var pendingOpenPlayer = false
    private var pendingNotification: PendingNotification? = null
    private var permissionRequestedThisSession = false
    private var receiverRegistered = false
    private var closed = false

    private val cancelReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (closed || intent?.action != ACTION_CANCEL_TIMER) return
            pendingNotification = null
            notificationManager.cancel(NOTIFICATION_ID)
            activity.runOnUiThread {
                if (!closed) {
                    methodChannel.invokeMethod("cancelSleepTimer", null)
                }
            }
        }
    }

    init {
        ensureNotificationChannel()
        registerCancelReceiver()
        if (activity.intent?.action == ACTION_OPEN_PLAYER) {
            activity.intent.action = null
            pendingOpenPlayer = true
        }
        methodChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "showCountdown" -> {
                    val deadlineMs = (call.argument<Number>("deadlineEpochMs"))?.toLong()
                    val title = call.argument<String>("title") ?: "Sleep timer"
                    val body = call.argument<String>("body") ?: ""
                    val cancelLabel = call.argument<String>("cancelLabel") ?: "Turn off"
                    if (deadlineMs != null) {
                        showOrRequestPermission(
                            PendingNotification(
                                deadlineEpochMs = deadlineMs,
                                title = title,
                                body = body,
                                cancelLabel = cancelLabel,
                            ),
                        )
                    }
                    result.success(null)
                }
                "showEndOfTrack" -> {
                    val title = call.argument<String>("title") ?: "Sleep timer"
                    val body = call.argument<String>("body") ?: ""
                    val cancelLabel = call.argument<String>("cancelLabel") ?: "Turn off"
                    showOrRequestPermission(
                        PendingNotification(
                            deadlineEpochMs = null,
                            title = title,
                            body = body,
                            cancelLabel = cancelLabel,
                        ),
                    )
                    result.success(null)
                }
                "cancel" -> {
                    pendingNotification = null
                    notificationManager.cancel(NOTIFICATION_ID)
                    result.success(null)
                }
                "consumePendingOpenPlayer" -> {
                    val pending = pendingOpenPlayer
                    pendingOpenPlayer = false
                    result.success(pending)
                }
                else -> result.notImplemented()
            }
        }
    }

    fun handleNewIntent(intent: Intent?) {
        if (closed || intent?.action != ACTION_OPEN_PLAYER) return
        intent.action = null
        pendingOpenPlayer = true
        activity.runOnUiThread {
            if (closed || !pendingOpenPlayer) return@runOnUiThread
            methodChannel.invokeMethod(
                "openPlayer",
                null,
                object : MethodChannel.Result {
                    override fun success(result: Any?) {
                        pendingOpenPlayer = false
                    }

                    override fun error(code: String, message: String?, details: Any?) {}

                    override fun notImplemented() {}
                },
            )
        }
    }

    fun onRequestPermissionsResult(requestCode: Int): Boolean {
        if (requestCode != REQUEST_CODE_NOTIFICATIONS) return false
        val pending = pendingNotification
        pendingNotification = null
        if (!closed && pending != null && hasNotificationPermission()) {
            postNotification(pending)
        }
        return true
    }

    fun close() {
        if (closed) return
        closed = true
        pendingNotification = null
        notificationManager.cancel(NOTIFICATION_ID)
        methodChannel.setMethodCallHandler(null)
        if (receiverRegistered) {
            runCatching { appContext.unregisterReceiver(cancelReceiver) }
            receiverRegistered = false
        }
    }

    private fun registerCancelReceiver() {
        val filter = IntentFilter(ACTION_CANCEL_TIMER)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            appContext.registerReceiver(cancelReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("UnspecifiedRegisterReceiverFlag")
            appContext.registerReceiver(cancelReceiver, filter)
        }
        receiverRegistered = true
    }

    private fun ensureNotificationChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        notificationManager.deleteNotificationChannel(LEGACY_NOTIFICATION_CHANNEL_ID)
        val existing = notificationManager.getNotificationChannel(NOTIFICATION_CHANNEL_ID)
        if (existing != null) return
        val channel = NotificationChannel(
            NOTIFICATION_CHANNEL_ID,
            "Sleep timer",
            NotificationManager.IMPORTANCE_DEFAULT,
        ).apply {
            setShowBadge(false)
            enableLights(false)
            enableVibration(false)
            setSound(null, null)
        }
        notificationManager.createNotificationChannel(channel)
    }

    private fun hasNotificationPermission(): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU ||
            ContextCompat.checkSelfPermission(
                appContext,
                Manifest.permission.POST_NOTIFICATIONS,
            ) == PackageManager.PERMISSION_GRANTED

    private fun showOrRequestPermission(notification: PendingNotification) {
        if (hasNotificationPermission()) {
            pendingNotification = null
            postNotification(notification)
            return
        }
        pendingNotification = notification
        if (!permissionRequestedThisSession && Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            permissionRequestedThisSession = true
            ActivityCompat.requestPermissions(
                activity,
                arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                REQUEST_CODE_NOTIFICATIONS,
            )
        }
    }

    private fun postNotification(notification: PendingNotification) {
        val openIntent = Intent(appContext, MainActivity::class.java).apply {
            action = ACTION_OPEN_PLAYER
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val openPendingIntent = PendingIntent.getActivity(
            appContext,
            0,
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val cancelIntent = Intent(ACTION_CANCEL_TIMER).apply {
            setPackage(appContext.packageName)
        }
        val cancelPendingIntent = PendingIntent.getBroadcast(
            appContext,
            1,
            cancelIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val deadlineMs = notification.deadlineEpochMs
        val effectiveDeadlineMs = deadlineMs?.let { maxOf(it, System.currentTimeMillis()) }
        val resolvedBody = if (effectiveDeadlineMs != null) {
            val formattedTime = DateFormat.getTimeFormat(appContext).format(Date(effectiveDeadlineMs))
            notification.body.replace("{time}", formattedTime)
        } else {
            notification.body
        }

        val contentView = RemoteViews(appContext.packageName, R.layout.notification_sleep_timer).apply {
            setTextViewText(R.id.sleep_timer_title, notification.title)
            setTextViewText(R.id.sleep_timer_subtitle, resolvedBody)
            setTextViewText(R.id.sleep_timer_cancel, notification.cancelLabel)
            setOnClickPendingIntent(R.id.sleep_timer_cancel, cancelPendingIntent)
            if (effectiveDeadlineMs != null) {
                val remainingMs = maxOf(effectiveDeadlineMs - System.currentTimeMillis(), 0L)
                val base = SystemClock.elapsedRealtime() + remainingMs
                setViewVisibility(R.id.sleep_timer_chronometer, View.VISIBLE)
                setChronometerCountDown(R.id.sleep_timer_chronometer, true)
                setChronometer(R.id.sleep_timer_chronometer, base, null, true)
            } else {
                setChronometer(R.id.sleep_timer_chronometer, SystemClock.elapsedRealtime(), null, false)
                setViewVisibility(R.id.sleep_timer_chronometer, View.GONE)
            }
        }

        val builder = NotificationCompat.Builder(appContext, NOTIFICATION_CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_sone)
            .setContentTitle(notification.title)
            .setContentText(resolvedBody)
            .setContentIntent(openPendingIntent)
            .setCustomContentView(contentView)
            .setCustomBigContentView(contentView)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setCategory(NotificationCompat.CATEGORY_STATUS)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)

        if (effectiveDeadlineMs != null) {
            builder
                .setWhen(effectiveDeadlineMs)
                .setShowWhen(true)
                .setUsesChronometer(true)
                .setChronometerCountDown(true)
        } else {
            builder
                .setShowWhen(false)
                .setUsesChronometer(false)
        }

        notificationManager.notify(NOTIFICATION_ID, builder.build())
    }
}
