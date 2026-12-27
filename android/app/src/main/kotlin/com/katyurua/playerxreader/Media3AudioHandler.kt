package com.katyurua.playerxreader

import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.PlaybackParameters
import androidx.media3.common.Player
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.ExoPlayer
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File

/**
 * 原生 AndroidX Media3 (ExoPlayer) 纯音频播放处理器。
 *
 * - 专为 Android 10+ 后台稳定播放优化：大缓冲 DefaultLoadControl、C.WAKE_MODE_NETWORK、
 *   原生 AudioFocus 管理与耳机拔出自动暂停（setHandleAudioBecomingNoisy）。
 * - 仅在音频播放时按需创建 ExoPlayer，释放时不占任何视频解码/Surface 资源。
 * - 视频播放继续保持在 mpv (media_kit) 上运行，互不干扰。
 */
class Media3AudioHandler(
    private val context: Context,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler {

    companion object {
        private const val TAG = "PlayerXReaderM3"
        const val CHANNEL = "com.katyurua.playerxreader/media3_audio"
        private const val POSITION_INTERVAL_MS = 250L
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val channel = MethodChannel(messenger, CHANNEL)
    private var player: ExoPlayer? = null
    private var completedSent = false
    private var positionTimerRunning = false

    private val positionRunnable = object : Runnable {
        override fun run() {
            val p = player ?: run {
                positionTimerRunning = false
                return
            }
            if (p.isPlaying) {
                emitState(p)
                mainHandler.postDelayed(this, POSITION_INTERVAL_MS)
            } else {
                positionTimerRunning = false
            }
        }
    }

    init {
        channel.setMethodCallHandler(this)
    }

    private fun logMsg(msg: String) {
        Log.d(TAG, msg)
        PlaybackForegroundService.enqueueLog("[Media3] $msg")
    }

    private fun ensurePlayer(): ExoPlayer {
        player?.let { return it }
        val loadControl = DefaultLoadControl.Builder()
            .setBufferDurationsMs(
                /* minBufferMs = */ 30_000,
                /* maxBufferMs = */ 120_000,
                /* bufferForPlaybackMs = */ 1_500,
                /* bufferForPlaybackAfterRebufferMs = */ 3_000,
            )
            .setPrioritizeTimeOverSizeThresholds(true)
            .build()

        val audioAttrs = AudioAttributes.Builder()
            .setUsage(C.USAGE_MEDIA)
            .setContentType(C.AUDIO_CONTENT_TYPE_MUSIC)
            .build()

        val exo = ExoPlayer.Builder(context)
            .setLoadControl(loadControl)
            .setAudioAttributes(audioAttrs, /* handleAudioFocus = */ true)
            .setHandleAudioBecomingNoisy(true)
            .setWakeMode(C.WAKE_MODE_NETWORK)
            .build()

        exo.addListener(object : Player.Listener {
            override fun onPlaybackStateChanged(playbackState: Int) {
                logMsg("onPlaybackStateChanged: state=$playbackState pos=${exo.currentPosition} dur=${exo.duration}")
                if (playbackState == Player.STATE_ENDED) {
                    if (!completedSent) {
                        completedSent = true
                        emitState(exo)
                        channel.invokeMethod("onCompleted", null)
                    }
                } else {
                    if (playbackState == Player.STATE_READY) {
                        completedSent = false
                    }
                    emitState(exo)
                }
            }

            override fun onIsPlayingChanged(isPlaying: Boolean) {
                logMsg("onIsPlayingChanged: isPlaying=$isPlaying playWhenReady=${exo.playWhenReady} suppression=${exo.playbackSuppressionReason} pos=${exo.currentPosition}")
                emitState(exo)
                if (isPlaying) {
                    startPositionTicker()
                } else {
                    stopPositionTicker()
                }
            }

            override fun onPlaybackSuppressionReasonChanged(playbackSuppressionReason: Int) {
                logMsg("onPlaybackSuppressionReasonChanged: reason=$playbackSuppressionReason")
            }

            override fun onPlayerError(error: PlaybackException) {
                logMsg("onPlayerError: code=${error.errorCodeName} msg=${error.message}")
                channel.invokeMethod("onError", "${error.errorCodeName}: ${error.message ?: "unknown"}")
                emitState(exo)
            }
        })

        player = exo
        logMsg("ExoPlayer initialized (Media3, WAKE_MODE_NETWORK, minBuf=30s, maxBuf=120s)")
        return exo
    }

    private fun startPositionTicker() {
        if (positionTimerRunning) return
        positionTimerRunning = true
        mainHandler.postDelayed(positionRunnable, POSITION_INTERVAL_MS)
    }

    private fun stopPositionTicker() {
        positionTimerRunning = false
        mainHandler.removeCallbacks(positionRunnable)
    }

    private fun emitState(p: ExoPlayer) {
        val rawDur = p.duration
        val durMs = if (rawDur == C.TIME_UNSET || rawDur < 0L) 0L else rawDur
        val posMs = p.currentPosition.coerceAtLeast(0L)
        val map = mapOf(
            "playing" to p.isPlaying,
            "buffering" to (p.playbackState == Player.STATE_BUFFERING),
            "completed" to (p.playbackState == Player.STATE_ENDED),
            "positionMs" to posMs,
            "durationMs" to durMs,
        )
        channel.invokeMethod("onStateChanged", map)
    }

    private fun parseMediaUri(raw: String): Uri {
        return if (raw.startsWith("http://", ignoreCase = true) ||
            raw.startsWith("https://", ignoreCase = true) ||
            raw.startsWith("content://", ignoreCase = true) ||
            raw.startsWith("file://", ignoreCase = true)
        ) {
            Uri.parse(raw)
        } else {
            Uri.fromFile(File(raw))
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        mainHandler.post {
            when (call.method) {
                "open" -> {
                    val uriStr = call.argument<String>("uri")
                    if (uriStr.isNullOrEmpty()) {
                        result.error("INVALID_URI", "URI is empty", null)
                        return@post
                    }
                    val startPosMs = (call.argument<Number>("startPosMs"))?.toLong() ?: 0L
                    val playWhenReady = call.argument<Boolean>("playWhenReady") ?: true
                    val volume = (call.argument<Number>("volume"))?.toFloat()
                    val speed = (call.argument<Number>("speed"))?.toFloat()

                    completedSent = false
                    val exo = ensurePlayer()
                    val uri = parseMediaUri(uriStr)
                    logMsg("open: uri=$uri startPosMs=$startPosMs playWhenReady=$playWhenReady")
                    exo.setMediaItem(MediaItem.fromUri(uri), startPosMs.coerceAtLeast(0L))
                    if (volume != null) {
                        exo.volume = volume.coerceIn(0f, 1f)
                    }
                    if (speed != null) {
                        exo.playbackParameters = PlaybackParameters(speed.coerceIn(0.25f, 4.0f))
                    }
                    exo.playWhenReady = playWhenReady
                    exo.prepare()
                    emitState(exo)
                    result.success(null)
                }

                "play" -> {
                    player?.let {
                        it.play()
                        emitState(it)
                    }
                    result.success(null)
                }

                "pause" -> {
                    player?.let {
                        it.pause()
                        emitState(it)
                    }
                    result.success(null)
                }

                "togglePlayPause" -> {
                    player?.let {
                        if (it.isPlaying) {
                            it.pause()
                        } else {
                            it.play()
                        }
                        emitState(it)
                    }
                    result.success(null)
                }

                "seek" -> {
                    val posMs = (call.argument<Number>("positionMs"))?.toLong() ?: 0L
                    player?.let {
                        completedSent = false
                        it.seekTo(posMs.coerceAtLeast(0L))
                        emitState(it)
                    }
                    result.success(null)
                }

                "setVolume" -> {
                    val v = (call.argument<Number>("volume"))?.toFloat() ?: 1.0f
                    player?.volume = v.coerceIn(0f, 1f)
                    result.success(null)
                }

                "setSpeed" -> {
                    val s = (call.argument<Number>("speed"))?.toFloat() ?: 1.0f
                    player?.playbackParameters = PlaybackParameters(s.coerceIn(0.25f, 4.0f))
                    result.success(null)
                }

                "getState" -> {
                    val p = player
                    if (p == null) {
                        result.success(
                            mapOf(
                                "playing" to false,
                                "buffering" to false,
                                "completed" to false,
                                "positionMs" to 0L,
                                "durationMs" to 0L,
                            ),
                        )
                    } else {
                        val rawDur = p.duration
                        result.success(
                            mapOf(
                                "playing" to p.isPlaying,
                                "buffering" to (p.playbackState == Player.STATE_BUFFERING),
                                "completed" to (p.playbackState == Player.STATE_ENDED),
                                "positionMs" to p.currentPosition.coerceAtLeast(0L),
                                "durationMs" to (if (rawDur == C.TIME_UNSET || rawDur < 0L) 0L else rawDur),
                            ),
                        )
                    }
                }

                "stop" -> {
                    stopPositionTicker()
                    player?.let {
                        logMsg("stop")
                        it.stop()
                        it.clearMediaItems()
                        emitState(it)
                    }
                    result.success(null)
                }

                "release" -> {
                    releasePlayer()
                    result.success(null)
                }

                else -> result.notImplemented()
            }
        }
    }

    private fun releasePlayer() {
        stopPositionTicker()
        player?.let {
            logMsg("release ExoPlayer")
            it.stop()
            it.release()
        }
        player = null
        completedSent = false
    }

    fun dispose() {
        mainHandler.post {
            releasePlayer()
            channel.setMethodCallHandler(null)
        }
    }
}
