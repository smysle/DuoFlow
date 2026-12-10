package dev.margbug.mydouyin.tv.player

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
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import dev.margbug.mydouyin.tv.MainActivity
import dev.margbug.mydouyin.tv.R
import java.lang.ref.WeakReference

/**
 * Lightweight foreground service keeping pure-audio Ximalaya playback alive when the screen turns
 * off or the user switches away from [MainActivity] (#463).
 */
class AudioPlaybackService : Service() {

    internal interface ControlBridge {
        fun togglePlayPause()
        fun stopFromNotification()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> {
                activeBridge?.get()?.stopFromNotification()
                stopForegroundCompat()
                stopSelf()
                return START_NOT_STICKY
            }
            ACTION_TOGGLE_PLAY_PAUSE -> {
                activeBridge?.get()?.togglePlayPause()
                return START_NOT_STICKY
            }
            else -> {
                ensureChannel()
                val title = intent?.getStringExtra(EXTRA_TITLE).orEmpty().ifBlank { DEFAULT_TITLE }
                val subtitle = intent?.getStringExtra(EXTRA_SUBTITLE).orEmpty().ifBlank { DEFAULT_SUBTITLE }
                val isPlaying = intent?.getBooleanExtra(EXTRA_IS_PLAYING, true) ?: true
                val notification = buildNotification(title, subtitle, isPlaying)
                startForegroundCompat(notification)
                return START_NOT_STICKY
            }
        }
    }

    override fun onDestroy() {
        stopForegroundCompat()
        super.onDestroy()
    }

    private fun ensureChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
        if (manager.getNotificationChannel(CHANNEL_ID) != null) return
        val channel = NotificationChannel(
            CHANNEL_ID,
            CHANNEL_NAME,
            NotificationManager.IMPORTANCE_LOW,
        ).apply {
            setSound(null, null)
            enableVibration(false)
            setShowBadge(false)
        }
        manager.createNotificationChannel(channel)
    }

    internal fun buildNotification(title: String, subtitle: String, isPlaying: Boolean): Notification {
        val immutableFlag = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0
        val piFlags = PendingIntent.FLAG_UPDATE_CURRENT or immutableFlag

        val contentIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val contentPending = PendingIntent.getActivity(this, REQ_CONTENT, contentIntent, piFlags)

        val toggleIntent = Intent(this, AudioPlaybackService::class.java).setAction(ACTION_TOGGLE_PLAY_PAUSE)
        val togglePending = PendingIntent.getService(this, REQ_TOGGLE, toggleIntent, piFlags)

        val stopIntent = Intent(this, AudioPlaybackService::class.java).setAction(ACTION_STOP)
        val stopPending = PendingIntent.getService(this, REQ_STOP, stopIntent, piFlags)

        // API 22 SystemUI cannot reliably inflate vector drawables as status bar small icons.
        val smallIcon = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            R.drawable.mode_ximalaya
        } else {
            R.mipmap.ic_launcher
        }
        val playPauseIcon = if (isPlaying) android.R.drawable.ic_media_pause else android.R.drawable.ic_media_play
        val playPauseLabel = if (isPlaying) "暂停" else "播放"

        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(smallIcon)
            .setContentTitle(title)
            .setContentText(subtitle)
            .setContentIntent(contentPending)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setCategory(NotificationCompat.CATEGORY_TRANSPORT)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .addAction(playPauseIcon, playPauseLabel, togglePending)
            .addAction(android.R.drawable.ic_menu_close_clear_cancel, "停止", stopPending)
            .build()
    }

    private fun startForegroundCompat(notification: Notification) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK)
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    private fun stopForegroundCompat() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            @Suppress("DEPRECATION")
            stopForeground(true)
        }
    }

    companion object {
        const val CHANNEL_ID = "ximalaya_audio_playback"
        const val CHANNEL_NAME = "喜马拉雅后台播放"
        const val NOTIFICATION_ID = 46301

        const val ACTION_UPDATE = "dev.margbug.mydouyin.tv.action.AUDIO_UPDATE"
        const val ACTION_TOGGLE_PLAY_PAUSE = "dev.margbug.mydouyin.tv.action.AUDIO_TOGGLE"
        const val ACTION_STOP = "dev.margbug.mydouyin.tv.action.AUDIO_STOP"

        const val EXTRA_TITLE = "extra_title"
        const val EXTRA_SUBTITLE = "extra_subtitle"
        const val EXTRA_IS_PLAYING = "extra_is_playing"

        private const val DEFAULT_TITLE = "喜马拉雅"
        private const val DEFAULT_SUBTITLE = "正在后台播放"
        private const val REQ_CONTENT = 1
        private const val REQ_TOGGLE = 2
        private const val REQ_STOP = 3

        @Volatile
        private var activeBridge: WeakReference<ControlBridge>? = null

        internal fun attach(bridge: ControlBridge) {
            activeBridge = WeakReference(bridge)
        }

        internal fun detach(bridge: ControlBridge) {
            if (activeBridge?.get() === bridge) {
                activeBridge = null
            }
        }

        internal fun startOrUpdate(context: Context, title: String, subtitle: String, isPlaying: Boolean): Boolean {
            val intent = Intent(context, AudioPlaybackService::class.java).apply {
                action = ACTION_UPDATE
                putExtra(EXTRA_TITLE, title)
                putExtra(EXTRA_SUBTITLE, subtitle)
                putExtra(EXTRA_IS_PLAYING, isPlaying)
            }
            return runCatching {
                ContextCompat.startForegroundService(context, intent)
                true
            }.getOrDefault(false)
        }

        internal fun stop(context: Context) {
            runCatching {
                context.stopService(Intent(context, AudioPlaybackService::class.java))
            }
        }
    }
}
