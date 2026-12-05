package com.justunknown.just_video_engine

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.SystemClock
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import kotlin.math.roundToInt

/**
 * Keeps exports running while the app is in the background: a foreground
 * service with a progress notification, alive while any export runs.
 */
class ExportService : Service() {

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val notification = build(this, intent?.getStringExtra(EXTRA_TITLE) ?: "Exporting", 0.0)
        try {
            when {
                Build.VERSION.SDK_INT >= 35 ->
                    startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROCESSING)
                Build.VERSION.SDK_INT >= 29 ->
                    startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
                else -> startForeground(NOTIFICATION_ID, notification)
            }
        } catch (e: Exception) {
            // Not allowed right now (e.g. started from the background): the
            // export still runs, just without the guarantee.
            Log.w(TAG, "Could not start the export service", e)
            stopSelf()
        }
        if (active == 0) stopSelf()
        return START_NOT_STICKY
    }

    @Suppress("DEPRECATION")
    override fun onDestroy() {
        if (Build.VERSION.SDK_INT >= 24) stopForeground(STOP_FOREGROUND_REMOVE) else stopForeground(true)
        super.onDestroy()
    }

    companion object {
        private const val TAG = "JveExportService"
        private const val CHANNEL = "jve_export"
        private const val NOTIFICATION_ID = 0x4A58
        private const val EXTRA_TITLE = "title"

        @Volatile private var active = 0
        @Volatile private var lastUpdate = 0L

        fun started(context: Context, title: String) {
            active++
            ensureChannel(context)
            val intent = Intent(context, ExportService::class.java).putExtra(EXTRA_TITLE, title)
            runCatching {
                if (Build.VERSION.SDK_INT >= 26) context.startForegroundService(intent) else context.startService(intent)
            }.onFailure { Log.w(TAG, "Export service unavailable", it) }
        }

        fun progress(context: Context, title: String, value: Double) {
            val now = SystemClock.elapsedRealtime()
            if (now - lastUpdate < 500 || active == 0) return
            lastUpdate = now
            runCatching { NotificationManagerCompat.from(context).notify(NOTIFICATION_ID, build(context, title, value)) }
        }

        fun finished(context: Context) {
            active = (active - 1).coerceAtLeast(0)
            if (active == 0) {
                runCatching { context.stopService(Intent(context, ExportService::class.java)) }
                runCatching { NotificationManagerCompat.from(context).cancel(NOTIFICATION_ID) }
            }
        }

        private fun ensureChannel(context: Context) {
            if (Build.VERSION.SDK_INT < 26) return
            val manager = context.getSystemService(NotificationManager::class.java) ?: return
            if (manager.getNotificationChannel(CHANNEL) != null) return
            manager.createNotificationChannel(
                NotificationChannel(CHANNEL, "Exports", NotificationManager.IMPORTANCE_LOW).apply {
                    description = "Progress of video exports"
                },
            )
        }

        private fun build(context: Context, title: String, progress: Double) =
            NotificationCompat.Builder(context, CHANNEL)
                .setSmallIcon(android.R.drawable.stat_sys_upload)
                .setContentTitle("Exporting “$title”")
                .setContentText("${(progress * 100).roundToInt()}%")
                .setProgress(100, (progress * 100).roundToInt(), progress <= 0.0)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .setSilent(true)
                .setContentIntent(
                    context.packageManager.getLaunchIntentForPackage(context.packageName)?.let {
                        android.app.PendingIntent.getActivity(context, 0, it, android.app.PendingIntent.FLAG_IMMUTABLE)
                    },
                )
                .build()
    }
}
