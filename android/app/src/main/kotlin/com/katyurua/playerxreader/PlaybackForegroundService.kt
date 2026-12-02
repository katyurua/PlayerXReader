package com.katyurua.playerxreader

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.media.MediaMetadata
import android.media.session.MediaSession
import android.media.session.PlaybackState
import android.os.Build
import android.os.IBinder
import android.os.PowerManager

class PlaybackForegroundService : Service() {

    companion object {
        const val CHANNEL_ID = "playerxreader_playback"
        const val NOTIFICATION_ID = 20261201

        const val ACTION_UPDATE = "com.katyurua.playerxreader.action.UPDATE"
        const val ACTION_PLAY_PAUSE = "com.katyurua.playerxreader.action.PLAY_PAUSE"
        const val ACTION_PREV = "com.katyurua.playerxreader.action.PREV"
        const val ACTION_NEXT = "com.katyurua.playerxreader.action.NEXT"
        const val ACTION_STOP = "com.katyurua.playerxreader.action.STOP"

        const val EXTRA_TITLE = "title"
        const val EXTRA_SUBTITLE = "subtitle"
        const val EXTRA_IS_PLAYING = "isPlaying"
        const val EXTRA_POSITION_MS = "positionMs"
        const val EXTRA_DURATION_MS = "durationMs"
        const val EXTRA_ARTWORK = "artwork"

        var onMediaCommand: ((String) -> Unit)? = null
    }

    private var mediaSession: MediaSession? = null
    private var wakeLock: PowerManager.WakeLock? = null
    private var currentTitle: String = "PlayerXReader"
    private var currentSubtitle: String = "正在播放"
    private var isPlaying: Boolean = false
    private var positionMs: Long = 0L
    private var durationMs: Long = 0L
    private var currentArtwork: Bitmap? = null

    override fun onCreate() {
        super.onCreate()
        createNotificationChannel()
        initMediaSession()
        val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
        wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "PlayerXReader::BgPlayback")
        wakeLock?.setReferenceCounted(false)
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            val existing = nm.getNotificationChannel(CHANNEL_ID)
            if (existing == null) {
                val ch = NotificationChannel(
                    CHANNEL_ID,
                    "后台媒体播放",
                    NotificationManager.IMPORTANCE_LOW
                ).apply {
                    description = "控制后台音频与视频播放"
                    setShowBadge(false)
                }
                nm.createNotificationChannel(ch)
            }
        }
    }

    private fun initMediaSession() {
        val session = MediaSession(this, "PlayerXReaderSession")
        session.setCallback(object : MediaSession.Callback() {
            override fun onPlay() {
                onMediaCommand?.invoke("play")
            }

            override fun onPause() {
                onMediaCommand?.invoke("pause")
            }

            override fun onSkipToNext() {
                onMediaCommand?.invoke("next")
            }

            override fun onSkipToPrevious() {
                onMediaCommand?.invoke("previous")
            }

            override fun onSeekTo(pos: Long) {
                positionMs = pos.coerceAtLeast(0L)
                updateMediaSessionState()
                onMediaCommand?.invoke("seek:$pos")
            }

            override fun onStop() {
                onMediaCommand?.invoke("stop")
                stopSelf()
            }
        })
        session.isActive = true
        mediaSession = session
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_PLAY_PAUSE -> {
                onMediaCommand?.invoke("playPause")
                return START_NOT_STICKY
            }
            ACTION_PREV -> {
                onMediaCommand?.invoke("previous")
                return START_NOT_STICKY
            }
            ACTION_NEXT -> {
                onMediaCommand?.invoke("next")
                return START_NOT_STICKY
            }
            ACTION_STOP -> {
                onMediaCommand?.invoke("stop")
                stopForegroundCompat()
                stopSelf()
                return START_NOT_STICKY
            }
            ACTION_UPDATE, null -> {
                if (intent != null) {
                    currentTitle = intent.getStringExtra(EXTRA_TITLE) ?: currentTitle
                    currentSubtitle = intent.getStringExtra(EXTRA_SUBTITLE) ?: currentSubtitle
                    isPlaying = intent.getBooleanExtra(EXTRA_IS_PLAYING, isPlaying)
                    if (intent.hasExtra(EXTRA_POSITION_MS)) {
                        positionMs = intent.getLongExtra(EXTRA_POSITION_MS, positionMs).coerceAtLeast(0L)
                    }
                    if (intent.hasExtra(EXTRA_DURATION_MS)) {
                        durationMs = intent.getLongExtra(EXTRA_DURATION_MS, durationMs).coerceAtLeast(0L)
                    }
                    if (intent.hasExtra(EXTRA_ARTWORK)) {
                        val artBytes = intent.getByteArrayExtra(EXTRA_ARTWORK)
                        currentArtwork = if (artBytes != null && artBytes.isNotEmpty()) {
                            BitmapFactory.decodeByteArray(artBytes, 0, artBytes.size)
                        } else {
                            null
                        }
                    }
                }
                updateWakeLock()
                updateMediaSessionState()
                val notification = buildNotification()
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    startForeground(
                        NOTIFICATION_ID,
                        notification,
                        ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK
                    )
                } else {
                    startForeground(NOTIFICATION_ID, notification)
                }
            }
        }
        return START_NOT_STICKY
    }

    private fun updateWakeLock() {
        try {
            if (isPlaying) {
                if (wakeLock?.isHeld == false) {
                    wakeLock?.acquire(4 * 60 * 60 * 1000L)
                }
            } else {
                if (wakeLock?.isHeld == true) {
                    wakeLock?.release()
                }
            }
        } catch (_: Throwable) {
        }
    }

    private fun updateMediaSessionState() {
        val session = mediaSession ?: return
        val actions = PlaybackState.ACTION_PLAY_PAUSE or
            PlaybackState.ACTION_PLAY or
            PlaybackState.ACTION_PAUSE or
            PlaybackState.ACTION_SKIP_TO_PREVIOUS or
            PlaybackState.ACTION_SKIP_TO_NEXT or
            PlaybackState.ACTION_SEEK_TO or
            PlaybackState.ACTION_STOP

        val state = PlaybackState.Builder()
            .setActions(actions)
            .setState(
                if (isPlaying) PlaybackState.STATE_PLAYING else PlaybackState.STATE_PAUSED,
                positionMs,
                if (isPlaying) 1.0f else 0.0f
            )
            .build()
        session.setPlaybackState(state)

        val metaBuilder = MediaMetadata.Builder()
            .putString(MediaMetadata.METADATA_KEY_TITLE, currentTitle)
            .putString(MediaMetadata.METADATA_KEY_ARTIST, currentSubtitle)
        if (durationMs > 0L) {
            metaBuilder.putLong(MediaMetadata.METADATA_KEY_DURATION, durationMs)
        }
        currentArtwork?.let {
            metaBuilder.putBitmap(MediaMetadata.METADATA_KEY_ALBUM_ART, it)
        }
        session.setMetadata(metaBuilder.build())
    }

    private fun actionPendingIntent(action: String, requestCode: Int): PendingIntent {
        val i = Intent(this, PlaybackForegroundService::class.java).apply {
            this.action = action
        }
        val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        } else {
            PendingIntent.FLAG_UPDATE_CURRENT
        }
        return PendingIntent.getService(this, requestCode, i, flags)
    }

    private fun buildNotification(): Notification {
        val launchIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val contentPiFlags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        } else {
            PendingIntent.FLAG_UPDATE_CURRENT
        }
        val contentPi = PendingIntent.getActivity(this, 0, launchIntent, contentPiFlags)

        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }

        builder
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(currentTitle)
            .setContentText(currentSubtitle)
            .setContentIntent(contentPi)
            .setOngoing(isPlaying)
            .setOnlyAlertOnce(true)
            .setVisibility(Notification.VISIBILITY_PUBLIC)

        currentArtwork?.let { builder.setLargeIcon(it) }

        builder.addAction(
            Notification.Action.Builder(
                android.R.drawable.ic_media_previous,
                "上一个",
                actionPendingIntent(ACTION_PREV, 1)
            ).build()
        )
        builder.addAction(
            Notification.Action.Builder(
                if (isPlaying) android.R.drawable.ic_media_pause else android.R.drawable.ic_media_play,
                if (isPlaying) "暂停" else "播放",
                actionPendingIntent(ACTION_PLAY_PAUSE, 2)
            ).build()
        )
        builder.addAction(
            Notification.Action.Builder(
                android.R.drawable.ic_media_next,
                "下一个",
                actionPendingIntent(ACTION_NEXT, 3)
            ).build()
        )
        builder.addAction(
            Notification.Action.Builder(
                android.R.drawable.ic_menu_close_clear_cancel,
                "关闭",
                actionPendingIntent(ACTION_STOP, 4)
            ).build()
        )

        val style = Notification.MediaStyle()
            .setMediaSession(mediaSession?.sessionToken)
            .setShowActionsInCompactView(0, 1, 2)
        builder.setStyle(style)

        return builder.build()
    }

    private fun stopForegroundCompat() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            @Suppress("DEPRECATION")
            stopForeground(true)
        }
    }

    override fun onDestroy() {
        try {
            if (wakeLock?.isHeld == true) {
                wakeLock?.release()
            }
        } catch (_: Throwable) {
        }
        mediaSession?.isActive = false
        mediaSession?.release()
        mediaSession = null
        stopForegroundCompat()
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null
}
