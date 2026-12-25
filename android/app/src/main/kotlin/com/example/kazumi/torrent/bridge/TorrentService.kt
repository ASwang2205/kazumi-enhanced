package com.example.kazumi.torrent

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder

/** BT uses a dataSync service only for user-requested network activity. */
class TorrentService : Service() {
    private lateinit var runtime: TorrentRuntime

    override fun onCreate() {
        super.onCreate()
        runtime = TorrentRuntime.get(this)
        val manager = getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(NotificationChannel(CHANNEL, "BT 下载", NotificationManager.IMPORTANCE_LOW))
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == PAUSE) {
            runtime.userPauseAll()
            stopSelf()
            return START_NOT_STICKY
        }
        try {
            val notification = notification()
            if (Build.VERSION.SDK_INT >= 29) {
                startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
            runtime.setForeground(true)
        } catch (_: RuntimeException) {
            runtime.setForeground(false)
            stopSelf()
            return START_NOT_STICKY
        }
        return START_STICKY
    }

    private fun notification(): Notification {
        // Do not put torrent names, locators or file paths in notifications.
        val launch = packageManager.getLaunchIntentForPackage(packageName)?.let {
            PendingIntent.getActivity(this, 0, it, PendingIntent.FLAG_IMMUTABLE)
        }
        val pause = PendingIntent.getService(this, 1, Intent(this, TorrentService::class.java).setAction(PAUSE), PendingIntent.FLAG_IMMUTABLE)
        return Notification.Builder(this, CHANNEL)
            .setSmallIcon(android.R.drawable.stat_sys_download)
            .setContentTitle("Kazumi · BT 任务")
            .setContentText("正在处理下载或等待允许的网络")
            .setContentIntent(launch)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setOnlyAlertOnce(true)
            .setOngoing(true)
            .addAction(Notification.Action.Builder(null, "暂停全部", pause).build())
            .build()
    }

    // Android 15+ limits the total time allotted to dataSync foreground services.
    override fun onTimeout(startId: Int, fgsType: Int) {
        runtime.suspendForSystem()
        stopSelf()
    }

    override fun onDestroy() {
        runtime.setForeground(false)
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    companion object {
        private const val CHANNEL = "enhanced_torrent"
        private const val NOTIFICATION_ID = 76933
        private const val PAUSE = "com.example.kazumi.torrent.PAUSE"

        fun request(context: Context) {
            context.startForegroundService(Intent(context, TorrentService::class.java))
        }

        fun end(context: Context) {
            context.stopService(Intent(context, TorrentService::class.java))
        }
    }
}
