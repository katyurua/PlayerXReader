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
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaMetadata
import android.media.session.MediaSession
import android.media.session.PlaybackState
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.util.Log
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.atomic.AtomicInteger

class PlaybackForegroundService : Service() {

    companion object {
        private const val TAG = "PlayerXReaderBg"
        const val CHANNEL_ID = "playerxreader_playback"
        const val NOTIFICATION_ID = 20261201

        const val ACTION_UPDATE = "com.katyurua.playerxreader.action.UPDATE"
        const val ACTION_UPDATE_PROGRESS = "com.katyurua.playerxreader.action.UPDATE_PROGRESS"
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
        const val EXTRA_MANAGE_AUDIO_FOCUS = "manageAudioFocus"

        private val mainHandler = Handler(Looper.getMainLooper())
        private val seqGen = AtomicInteger(0)
        val pendingCommands = ConcurrentLinkedQueue<String>()
        val pendingLogs = ConcurrentLinkedQueue<String>()

        var onMediaCommand: ((String) -> Unit)? = null
        var onDebugLog: ((String) -> Unit)? = null

        fun enqueueLog(msg: String) {
            Log.d(TAG, msg)
            pendingLogs.add(msg)
            while (pendingLogs.size > 50) pendingLogs.poll()
            mainHandler.post { onDebugLog?.invoke(msg) }
        }

        fun enqueueCommand(cmd: String) {
            val seq = seqGen.incrementAndGet()
            val payload = "$seq|$cmd"
            enqueueLog("enqueueCommand: $payload (hasListener=${onMediaCommand != null})")
            pendingCommands.add(payload)
            while (pendingCommands.size > 30) pendingCommands.poll()
            mainHandler.post { onMediaCommand?.invoke(payload) }
        }

        fun handleExternalAction(context: Context, action: String) {
            enqueueLog("MediaControlReceiver: $action")
            when (action) {
                ACTION_PLAY_PAUSE -> enqueueCommand("playPause")
                ACTION_PREV -> enqueueCommand("previous")
                ACTION_NEXT -> enqueueCommand("next")
                ACTION_STOP -> {
                    enqueueCommand("stop")
                    context.stopService(Intent(context, PlaybackForegroundService::class.java))
                }
            }
        }
    }

    private var mediaSession: MediaSession? = null
    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null
    private var audioManager: AudioManager? = null
    private var audioFocusRequest: AudioFocusRequest? = null
    private var currentTitle: String = "PlayerXReader"
    private var currentSubtitle: String = "正在播放"
    private var isPlaying: Boolean = false
    private var positionMs: Long = 0L
    private var durationMs: Long = 0L
    private var currentArtwork: Bitmap? = null

    override fun onCreate() {
        super.onCreate()
        enqueueLog("Service.onCreate (SDK=${Build.VERSION.SDK_INT})")
        createNotificationChannel()
        initMediaSession()
        audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
        val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
        wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "PlayerXReader::BgPlayback")
        wakeLock?.setReferenceCounted(false)
        try {
            val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
            val wifiMode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                WifiManager.WIFI_MODE_FULL_LOW_LATENCY
            } else {
                @Suppress("DEPRECATION")
                WifiManager.WIFI_MODE_FULL_HIGH_PERF
            }
            wifiLock = wm.createWifiLock(wifiMode, "PlayerXReader::BgWifi")
            wifiLock?.setReferenceCounted(false)
        } catch (t: Throwable) {
            enqueueLog("WifiLock init failed: ${t.message}")
        }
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

    @Suppress("DEPRECATION")
    private fun initMediaSession() {
        val session = MediaSession(this, "PlayerXReaderSession")
        session.setFlags(
            MediaSession.FLAG_HANDLES_MEDIA_BUTTONS or
                MediaSession.FLAG_HANDLES_TRANSPORT_CONTROLS
        )
        session.setCallback(object : MediaSession.Callback() {
            override fun onPlay() {
                enqueueLog("MediaSession.onPlay")
                enqueueCommand("play")
            }

            override fun onPause() {
                enqueueLog("MediaSession.onPause")
                enqueueCommand("pause")
            }

            override fun onSkipToNext() {
                enqueueLog("MediaSession.onSkipToNext")
                enqueueCommand("next")
            }

            override fun onSkipToPrevious() {
                enqueueLog("MediaSession.onSkipToPrevious")
                enqueueCommand("previous")
            }

            override fun onSeekTo(pos: Long) {
                enqueueLog("MediaSession.onSeekTo: $pos")
                positionMs = pos.coerceAtLeast(0L)
                updatePlaybackState()
                enqueueCommand("seek:$pos")
            }

            override fun onStop() {
                enqueueLog("MediaSession.onStop")
                enqueueCommand("stop")
                stopForegroundCompat()
                stopSelf()
            }
        }, mainHandler)
        session.isActive = true
        mediaSession = session
    }

    private fun updateAudioFocus(playing: Boolean) {
        val am = audioManager ?: return
        if (playing) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                if (audioFocusRequest == null) {
                    val attrs = AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_MEDIA)
                        .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
                        .build()
                    audioFocusRequest = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
                        .setAudioAttributes(attrs)
                        .setOnAudioFocusChangeListener { focusChange ->
                            if (focusChange == AudioManager.AUDIOFOCUS_LOSS ||
                                focusChange == AudioManager.AUDIOFOCUS_LOSS_TRANSIENT) {
                                enqueueCommand("pause")
                            }
                        }
                        .build()
                }
                audioFocusRequest?.let { am.requestAudioFocus(it) }
            }
        }
    }

    private fun abandonServiceAudioFocus() {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                audioFocusRequest?.let {
                    audioManager?.abandonAudioFocusRequest(it)
                    audioFocusRequest = null
                }
            }
        } catch (_: Throwable) {
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_PLAY_PAUSE -> {
                enqueueCommand("playPause")
                return START_NOT_STICKY
            }
            ACTION_PREV -> {
                enqueueCommand("previous")
                return START_NOT_STICKY
            }
            ACTION_NEXT -> {
                enqueueCommand("next")
                return START_NOT_STICKY
            }
            ACTION_STOP -> {
                enqueueCommand("stop")
                stopForegroundCompat()
                stopSelf()
                return START_NOT_STICKY
            }
            ACTION_UPDATE_PROGRESS -> {
                isPlaying = intent.getBooleanExtra(EXTRA_IS_PLAYING, isPlaying)
                if (intent.hasExtra(EXTRA_POSITION_MS)) {
                    positionMs = intent.getLongExtra(EXTRA_POSITION_MS, positionMs).coerceAtLeast(0L)
                }
                val prevDur = durationMs
                if (intent.hasExtra(EXTRA_DURATION_MS)) {
                    durationMs = intent.getLongExtra(EXTRA_DURATION_MS, durationMs).coerceAtLeast(0L)
                }
                updatePlaybackState()
                if (durationMs != prevDur && durationMs > 0L) {
                    updateMediaMetadata()
                }
                return START_NOT_STICKY
            }
            ACTION_UPDATE, null -> {
                var manageAudioFocus = true
                if (intent != null) {
                    currentTitle = intent.getStringExtra(EXTRA_TITLE) ?: currentTitle
                    currentSubtitle = intent.getStringExtra(EXTRA_SUBTITLE) ?: currentSubtitle
                    isPlaying = intent.getBooleanExtra(EXTRA_IS_PLAYING, isPlaying)
                    manageAudioFocus = intent.getBooleanExtra(EXTRA_MANAGE_AUDIO_FOCUS, true)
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
                if (manageAudioFocus) {
                    updateAudioFocus(isPlaying)
                } else {
                    abandonServiceAudioFocus()
                }
                updatePlaybackState()
                updateMediaMetadata()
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
                if (wifiLock?.isHeld == false) {
                    wifiLock?.acquire()
                }
            } else {
                if (wakeLock?.isHeld == true) {
                    wakeLock?.release()
                }
                if (wifiLock?.isHeld == true) {
                    wifiLock?.release()
                }
            }
        } catch (_: Throwable) {
        }
    }

    private fun updatePlaybackState() {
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
    }

    private fun updateMediaMetadata() {
        val session = mediaSession ?: return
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

    private fun broadcastPendingIntent(action: String, requestCode: Int): PendingIntent {
        val i = Intent(this, MediaControlReceiver::class.java).apply {
            this.action = action
        }
        val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        } else {
            PendingIntent.FLAG_UPDATE_CURRENT
        }
        return PendingIntent.getBroadcast(this, requestCode, i, flags)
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
            .setDeleteIntent(broadcastPendingIntent(ACTION_STOP, 5))
            .setOngoing(isPlaying)
            .setOnlyAlertOnce(true)
            .setVisibility(Notification.VISIBILITY_PUBLIC)

        currentArtwork?.let { builder.setLargeIcon(it) }

        builder.addAction(
            Notification.Action.Builder(
                android.R.drawable.ic_media_previous,
                "上一个",
                broadcastPendingIntent(ACTION_PREV, 1)
            ).build()
        )
        builder.addAction(
            Notification.Action.Builder(
                if (isPlaying) android.R.drawable.ic_media_pause else android.R.drawable.ic_media_play,
                if (isPlaying) "暂停" else "播放",
                broadcastPendingIntent(ACTION_PLAY_PAUSE, 2)
            ).build()
        )
        builder.addAction(
            Notification.Action.Builder(
                android.R.drawable.ic_media_next,
                "下一个",
                broadcastPendingIntent(ACTION_NEXT, 3)
            ).build()
        )
        builder.addAction(
            Notification.Action.Builder(
                android.R.drawable.ic_menu_close_clear_cancel,
                "关闭",
                broadcastPendingIntent(ACTION_STOP, 4)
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
        enqueueLog("Service.onDestroy")
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                audioFocusRequest?.let { audioManager?.abandonAudioFocusRequest(it) }
            }
        } catch (_: Throwable) {
        }
        try {
            if (wakeLock?.isHeld == true) {
                wakeLock?.release()
            }
        } catch (_: Throwable) {
        }
        try {
            if (wifiLock?.isHeld == true) {
                wifiLock?.release()
            }
        } catch (_: Throwable) {
        }
        try {
            mediaSession?.setPlaybackState(
                PlaybackState.Builder()
                    .setState(PlaybackState.STATE_STOPPED, 0L, 0f)
                    .build()
            )
        } catch (_: Throwable) {
        }
        mediaSession?.isActive = false
        mediaSession?.release()
        mediaSession = null
        stopForegroundCompat()
        try {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            nm?.cancel(NOTIFICATION_ID)
        } catch (_: Throwable) {
        }
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null
}
