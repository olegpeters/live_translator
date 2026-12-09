package de.jetapps.auditorium

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.util.Log

/**
 * Foreground service (type "microphone") that keeps mic capture alive while the app is in the
 * background or the screen is off. Android stops background microphone access otherwise.
 */
class TranslationForegroundService : Service() {

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // Android 14+ throws (and kills the app) when a microphone-type service starts without
        // RECORD_AUDIO or while the app is not eligible. Without it there is nothing to keep alive.
        if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            Log.w(TAG, "RECORD_AUDIO not granted, not starting foreground service")
            state = "failed"
            lastError = "RECORD_AUDIO not granted"
            stopSelf()
            return START_NOT_STICKY
        }
        val notification = buildNotification()
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE)
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
            state = "running"
            lastError = null
        } catch (e: RuntimeException) {
            // SecurityException / ForegroundServiceStartNotAllowedException: translation still
            // works in the foreground, only background capture is lost.
            Log.w(TAG, "Could not start foreground service", e)
            state = "failed"
            lastError = "${e.javaClass.simpleName}: ${e.message}"
            stopSelf()
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        if (state == "running") state = "stopped"
        super.onDestroy()
    }

    private fun buildNotification(): Notification {
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            manager.createNotificationChannel(
                NotificationChannel(CHANNEL_ID, getString(R.string.notification_channel_name), NotificationManager.IMPORTANCE_LOW)
            )
        }
        val openApp = PendingIntent.getActivity(
            this, 0,
            Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        return builder
            .setContentTitle(getString(R.string.notification_title))
            .setContentText(getString(R.string.notification_text))
            .setSmallIcon(R.drawable.ic_stat_auditorium)
            .setOngoing(true)
            .setContentIntent(openApp)
            .build()
    }

    companion object {
        private const val TAG = "TranslationFgService"
        private const val CHANNEL_ID = "live_translation"
        private const val NOTIFICATION_ID = 4711

        /** "stopped", "starting", "running" or "failed" (see [lastError]); reported to the app log. */
        @Volatile var state = "stopped"
            private set
        @Volatile var lastError: String? = null
            private set

        /** State of the service and of the notification it shows (for the app log). */
        fun status(context: Context): Map<String, Any?> {
            val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            val appNotifications = Build.VERSION.SDK_INT < Build.VERSION_CODES.N || manager.areNotificationsEnabled()
            val channelEnabled = Build.VERSION.SDK_INT < Build.VERSION_CODES.O ||
                manager.getNotificationChannel(CHANNEL_ID)?.importance != NotificationManager.IMPORTANCE_NONE
            return mapOf(
                "state" to state,
                "error" to lastError,
                "notificationsEnabled" to appNotifications,
                "channelEnabled" to channelEnabled,
            )
        }

        fun start(context: Context) {
            state = "starting"
            lastError = null
            val intent = Intent(context, TranslationForegroundService::class.java)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        }

        fun stop(context: Context) {
            if (state != "running") state = "stopped"
            context.stopService(Intent(context, TranslationForegroundService::class.java))
        }
    }
}
