package com.katyurua.playerxreader

import android.content.Context
import android.media.audiofx.Equalizer
import android.media.audiofx.LoudnessEnhancer
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.PlaybackParameters
import androidx.media3.common.Player
import androidx.media3.common.Tracks
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.audio.AudioSink
import androidx.media3.exoplayer.audio.DefaultAudioSink
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.pow
import kotlin.math.roundToInt
import kotlin.math.sin

/**
 * 原生 AndroidX Media3 (ExoPlayer) 纯音频播放处理器。
 *
 * - 专为 Android 10+ 后台稳定播放优化：大缓冲 DefaultLoadControl、C.WAKE_MODE_NETWORK、
 *   原生 AudioFocus 管理与耳机拔出自动暂停（setHandleAudioBecomingNoisy）。
 * - 响度增益：负增益通过 ExoPlayer.volume 线性衰减，正增益通过 LoudnessEnhancer 硬件/系统级增益放大。
 * - Gapless 无缝切歌：维护 2 曲目滑动播放队列，由 ExoPlayer 原生采样级无缝衔接。
 * - 淡入淡出 / 交叉淡化：
 *   - crossfadeMs > 0 时按需创建第二个 ExoPlayer 执行等功率（sin/cos）交叉淡入淡出；
 *   - fadeOnPlayPauseMs > 0 时对播放/暂停执行微淡入淡出防止爆音。
 * - 音频链路详情：实时提取当前音频轨 Format（编码、采样率、位深、声道、码率、AudioSession）回传 Flutter。
 */
class Media3AudioHandler(
    private val context: Context,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler {

    companion object {
        private const val TAG = "PlayerXReaderM3"
        const val CHANNEL = "com.katyurua.playerxreader/media3_audio"
        private const val POSITION_INTERVAL_MS = 250L
        private const val FADE_TICK_MS = 30L
        private const val MIN_GAIN_DB = -24f
        private const val MAX_GAIN_DB = 18f
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val channel = MethodChannel(messenger, CHANNEL)

    private var player: ExoPlayer? = null
    private var primaryListener: Player.Listener? = null
    private var loudnessEnhancer: LoudnessEnhancer? = null
    private var equalizer: Equalizer? = null
    private var eqEnabled: Boolean = false
    private val eqBandLevelsMb = mutableMapOf<Int, Int>()
    private var peqEnabled: Boolean = false
    private var peqPreampDb: Double = 0.0
    private var peqFilters: List<ParametricEqAudioProcessor.FilterSpec> = emptyList()
    private val peqProcessors = mutableListOf<ParametricEqAudioProcessor>()
    private var activeGainDb: Float = 0f
    private var activeFadeFactor: Float = 1f
    private var activeMediaId: String? = null
    private var activeUri: String? = null
    private var activeStartPosMs: Long = 0L
    private var openSeq: Long = 0L
    private var activeSpeed: Float = 1.0f

    // Gapless 预队列状态
    private var gaplessEnabled: Boolean = true
    private var crossfadeMs: Int = 0
    private var fadeOnPlayPauseMs: Int = 120
    private var pendingNextUri: String? = null
    private var pendingNextMediaId: String? = null
    private var pendingNextGainDb: Float = 0f

    // 交叉淡入淡出状态
    private var outgoingPlayer: ExoPlayer? = null
    private var outgoingEnhancer: LoudnessEnhancer? = null
    private var outgoingGainDb: Float = 0f
    private var crossfadeRunning: Boolean = false
    private var crossfadeStartMs: Long = 0L
    private var crossfadeDurationMs: Long = 0L

    // 播放/暂停微淡入淡出状态
    private var ppFadeRunning: Boolean = false
    private var ppFadeStartMs: Long = 0L
    private var ppFadeDurationMs: Long = 0L
    private var ppFadeFrom: Float = 1f
    private var ppFadeTo: Float = 1f
    private var ppPauseOnEnd: Boolean = false

    private var completedSent = false
    private var positionTimerRunning = false
    private var lastEmittedFormatKey: String = ""

    private val positionRunnable = object : Runnable {
        override fun run() {
            val p = player ?: run {
                positionTimerRunning = false
                return
            }
            if (p.isPlaying) {
                emitState(p)
                maybeStartCrossfade(p)
                mainHandler.postDelayed(this, POSITION_INTERVAL_MS)
            } else {
                positionTimerRunning = false
            }
        }
    }

    private val crossfadeRunnable = object : Runnable {
        override fun run() {
            if (!crossfadeRunning) return
            val elapsed = System.currentTimeMillis() - crossfadeStartMs
            val t = if (crossfadeDurationMs <= 0L) 1f else (elapsed.toFloat() / crossfadeDurationMs.toFloat()).coerceIn(0f, 1f)
            val outFactor = cos(t * PI / 2.0).toFloat().coerceIn(0f, 1f)
            val inFactor = sin(t * PI / 2.0).toFloat().coerceIn(0f, 1f)

            outgoingPlayer?.let { out ->
                applyGainAndFade(out, outgoingGainDb, outFactor, outgoingEnhancer)
            }
            activeFadeFactor = inFactor
            player?.let { act ->
                applyGainAndFade(act, activeGainDb, inFactor, loudnessEnhancer)
            }

            if (t >= 1f) {
                crossfadeRunning = false
                activeFadeFactor = 1f
                player?.let { act ->
                    applyGainAndFade(act, activeGainDb, 1f, loudnessEnhancer)
                }
                releaseOutgoingPlayer()
                logMsg("crossfade complete: activeMediaId=$activeMediaId gainDb=$activeGainDb")
            } else {
                mainHandler.postDelayed(this, FADE_TICK_MS)
            }
        }
    }

    private val ppFadeRunnable = object : Runnable {
        override fun run() {
            if (!ppFadeRunning) return
            val p = player ?: run {
                ppFadeRunning = false
                return
            }
            val elapsed = System.currentTimeMillis() - ppFadeStartMs
            val t = if (ppFadeDurationMs <= 0L) 1f else (elapsed.toFloat() / ppFadeDurationMs.toFloat()).coerceIn(0f, 1f)
            val factor = (ppFadeFrom + (ppFadeTo - ppFadeFrom) * t).coerceIn(0f, 1f)
            activeFadeFactor = factor
            applyGainAndFade(p, activeGainDb, factor, loudnessEnhancer)

            if (t >= 1f) {
                ppFadeRunning = false
                if (ppPauseOnEnd) {
                    ppPauseOnEnd = false
                    p.pause()
                    activeFadeFactor = 1f
                    applyGainAndFade(p, activeGainDb, 1f, loudnessEnhancer)
                    emitState(p)
                }
            } else {
                mainHandler.postDelayed(this, FADE_TICK_MS)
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

    @androidx.annotation.OptIn(UnstableApi::class)
    private fun createExoPlayer(): ExoPlayer {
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

        val eqProcessor = ParametricEqAudioProcessor().apply {
            updateProfile(peqEnabled, peqPreampDb, peqFilters)
        }
        peqProcessors.add(eqProcessor)
        if (peqProcessors.size > 4) {
            peqProcessors.removeAt(0)
        }

        val renderersFactory = object : DefaultRenderersFactory(context) {
            override fun buildAudioSink(
                context: Context,
                enableFloatOutput: Boolean,
                enableAudioTrackPlaybackParams: Boolean,
            ): AudioSink {
                return DefaultAudioSink.Builder(context)
                    .setEnableFloatOutput(enableFloatOutput)
                    .setEnableAudioTrackPlaybackParams(enableAudioTrackPlaybackParams)
                    .setAudioProcessors(arrayOf(eqProcessor))
                    .build()
            }
        }

        return ExoPlayer.Builder(context, renderersFactory)
            .setLoadControl(loadControl)
            .setAudioAttributes(audioAttrs, /* handleAudioFocus = */ true)
            .setHandleAudioBecomingNoisy(true)
            .setWakeMode(C.WAKE_MODE_NETWORK)
            .build()
    }

    private fun buildPrimaryListener(exo: ExoPlayer): Player.Listener {
        return object : Player.Listener {
            override fun onPlaybackStateChanged(playbackState: Int) {
                if (player !== exo) return
                logMsg("onPlaybackStateChanged: state=$playbackState pos=${exo.currentPosition} dur=${exo.duration} mediaId=$activeMediaId")
                if (playbackState == Player.STATE_ENDED) {
                    if (!completedSent) {
                        completedSent = true
                        emitState(exo)
                        channel.invokeMethod("onCompleted", null)
                    }
                } else {
                    if (playbackState == Player.STATE_READY) {
                        completedSent = false
                        emitAudioFormat(exo)
                    }
                    emitState(exo)
                }
            }

            override fun onIsPlayingChanged(isPlaying: Boolean) {
                if (player !== exo) return
                logMsg("onIsPlayingChanged: isPlaying=$isPlaying playWhenReady=${exo.playWhenReady} suppression=${exo.playbackSuppressionReason} pos=${exo.currentPosition}")
                emitState(exo)
                if (isPlaying) {
                    startPositionTicker()
                } else {
                    stopPositionTicker()
                }
            }

            override fun onPlaybackSuppressionReasonChanged(playbackSuppressionReason: Int) {
                if (player !== exo) return
                logMsg("onPlaybackSuppressionReasonChanged: reason=$playbackSuppressionReason")
            }

            override fun onAudioSessionIdChanged(audioSessionId: Int) {
                if (player !== exo) return
                logMsg("onAudioSessionIdChanged: sessionId=$audioSessionId gainDb=$activeGainDb")
                rebindPrimaryEnhancer(audioSessionId)
                applyGainAndFade(exo, activeGainDb, activeFadeFactor, loudnessEnhancer)
                emitAudioFormat(exo, force = true)
            }

            override fun onTracksChanged(tracks: Tracks) {
                if (player !== exo) return
                emitAudioFormat(exo)
            }

            override fun onMediaItemTransition(mediaItem: MediaItem?, reason: Int) {
                if (player !== exo) return
                val nextId = mediaItem?.mediaId
                logMsg("onMediaItemTransition: reason=$reason mediaId=$nextId prev=$activeMediaId")
                if (reason == Player.MEDIA_ITEM_TRANSITION_REASON_AUTO) {
                    completedSent = false
                    activeMediaId = nextId
                    if (nextId != null && nextId == pendingNextMediaId) {
                        activeGainDb = pendingNextGainDb.coerceIn(MIN_GAIN_DB, MAX_GAIN_DB)
                        pendingNextUri = null
                        pendingNextMediaId = null
                        pendingNextGainDb = 0f
                        applyGainAndFade(exo, activeGainDb, activeFadeFactor, loudnessEnhancer)
                        logMsg("gapless auto transition applied next gain: mediaId=$nextId gainDb=$activeGainDb")
                    }
                    // 清理已播完的旧队列项，保持滑动窗口最多 2 项
                    while (exo.currentMediaItemIndex > 0) {
                        exo.removeMediaItem(0)
                    }
                    emitAudioFormat(exo, force = true)
                    emitState(exo)
                    channel.invokeMethod(
                        "onMediaItemTransition",
                        mapOf(
                            "mediaId" to nextId,
                            "reason" to "auto",
                        ),
                    )
                }
            }

            override fun onPlayerError(error: PlaybackException) {
                if (player !== exo) return
                logMsg("onPlayerError: seq=$openSeq mediaId=$activeMediaId uri=$activeUri code=${error.errorCodeName} msg=${error.message}")
                channel.invokeMethod("onError", "${error.errorCodeName}: ${error.message ?: "unknown"}")
                emitState(exo)
            }
        }
    }

    private fun ensurePlayer(): ExoPlayer {
        player?.let { return it }
        val exo = createExoPlayer()
        val listener = buildPrimaryListener(exo)
        exo.addListener(listener)
        player = exo
        primaryListener = listener
        rebindPrimaryEnhancer(exo.audioSessionId)
        logMsg("ExoPlayer initialized (Media3, WAKE_MODE_NETWORK, minBuf=30s, maxBuf=120s, gapless=$gaplessEnabled, crossfadeMs=$crossfadeMs)")
        return exo
    }

    private fun createEnhancerForSession(sessionId: Int): LoudnessEnhancer? {
        if (sessionId == C.AUDIO_SESSION_ID_UNSET || sessionId <= 0) return null
        return try {
            LoudnessEnhancer(sessionId)
        } catch (e: Throwable) {
            logMsg("LoudnessEnhancer init failed (sessionId=$sessionId): ${e.message}")
            null
        }
    }

    private fun releaseEnhancer(enhancer: LoudnessEnhancer?) {
        if (enhancer == null) return
        try {
            enhancer.release()
        } catch (_: Throwable) {
        }
    }

    private fun releaseEqualizer(eq: Equalizer?) {
        if (eq == null) return
        try {
            eq.release()
        } catch (_: Throwable) {
        }
    }

    private fun createEqualizerForSession(sessionId: Int): Equalizer? {
        if (sessionId == C.AUDIO_SESSION_ID_UNSET || sessionId <= 0) return null
        return try {
            Equalizer(0, sessionId).apply {
                val range = bandLevelRange
                val minMb = range[0].toInt()
                val maxMb = range[1].toInt()
                val n = numberOfBands.toInt()
                for (i in 0 until n) {
                    val saved = eqBandLevelsMb[i]
                    if (saved != null) {
                        setBandLevel(i.toShort(), saved.coerceIn(minMb, maxMb).toShort())
                    }
                }
                enabled = eqEnabled
            }
        } catch (e: Throwable) {
            logMsg("Equalizer init failed (sessionId=$sessionId): ${e.message}")
            null
        }
    }

    private fun buildEqualizerInfo(): Map<String, Any?> {
        val eq = equalizer
        if (eq == null) {
            return mapOf(
                "supported" to false,
                "enabled" to eqEnabled,
                "minBandLevelMb" to -1500,
                "maxBandLevelMb" to 1500,
                "bands" to emptyList<Map<String, Any>>(),
                "presets" to emptyList<String>(),
            )
        }
        return try {
            val range = eq.bandLevelRange
            val n = eq.numberOfBands.toInt()
            val bands = (0 until n).map { i ->
                mapOf(
                    "index" to i,
                    "centerFreqHz" to (eq.getCenterFreq(i.toShort()) / 1000),
                    "levelMb" to eq.getBandLevel(i.toShort()).toInt(),
                )
            }
            val presetCount = eq.numberOfPresets.toInt()
            val presets = (0 until presetCount).map { i ->
                eq.getPresetName(i.toShort()) ?: "Preset $i"
            }
            mapOf(
                "supported" to true,
                "enabled" to eqEnabled,
                "minBandLevelMb" to range[0].toInt(),
                "maxBandLevelMb" to range[1].toInt(),
                "bands" to bands,
                "presets" to presets,
            )
        } catch (e: Throwable) {
            logMsg("buildEqualizerInfo failed: ${e.message}")
            mapOf(
                "supported" to false,
                "enabled" to eqEnabled,
                "minBandLevelMb" to -1500,
                "maxBandLevelMb" to 1500,
                "bands" to emptyList<Map<String, Any>>(),
                "presets" to emptyList<String>(),
            )
        }
    }

    private fun rebindPrimaryEnhancer(sessionId: Int) {
        releaseEnhancer(loudnessEnhancer)
        loudnessEnhancer = createEnhancerForSession(sessionId)
        releaseEqualizer(equalizer)
        equalizer = createEqualizerForSession(sessionId)
    }

    /**
     * 应用响度增益（dB）与淡入淡出系数（0..1）：
     * - 负增益：通过 ExoPlayer.volume = 10^(gainDb/20) * fadeFactor 精确衰减；
     * - 正增益：ExoPlayer.volume = fadeFactor，同时启用 LoudnessEnhancer(targetGain = gainDb * 100 mB)。
     */
    private fun applyGainAndFade(
        p: ExoPlayer,
        rawGainDb: Float,
        fadeFactor: Float,
        enhancer: LoudnessEnhancer?,
    ) {
        val gainDb = rawGainDb.coerceIn(MIN_GAIN_DB, MAX_GAIN_DB)
        val fade = fadeFactor.coerceIn(0f, 1f)
        if (gainDb < -0.01f) {
            val linear = 10.0.pow(gainDb.toDouble() / 20.0).toFloat().coerceIn(0f, 1f)
            p.volume = (linear * fade).coerceIn(0f, 1f)
            if (enhancer != null) {
                try {
                    enhancer.setTargetGain(0)
                    enhancer.enabled = false
                } catch (_: Throwable) {
                }
            }
        } else if (gainDb > 0.01f) {
            p.volume = fade
            if (enhancer != null) {
                val targetMb = (gainDb * 100f).roundToInt().coerceIn(0, (MAX_GAIN_DB * 100f).roundToInt())
                try {
                    enhancer.setTargetGain(targetMb)
                    if (!enhancer.enabled) enhancer.enabled = true
                } catch (e: Throwable) {
                    logMsg("LoudnessEnhancer setTargetGain($targetMb mB) failed: ${e.message}")
                }
            }
        } else {
            p.volume = fade
            if (enhancer != null) {
                try {
                    enhancer.setTargetGain(0)
                    enhancer.enabled = false
                } catch (_: Throwable) {
                }
            }
        }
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

    private fun stopCrossfade() {
        crossfadeRunning = false
        mainHandler.removeCallbacks(crossfadeRunnable)
        releaseOutgoingPlayer()
    }

    private fun releaseOutgoingPlayer() {
        releaseEnhancer(outgoingEnhancer)
        outgoingEnhancer = null
        outgoingPlayer?.let {
            try {
                it.stop()
                it.release()
            } catch (_: Throwable) {
            }
        }
        outgoingPlayer = null
    }

    private fun stopPlayPauseFade() {
        ppFadeRunning = false
        ppPauseOnEnd = false
        mainHandler.removeCallbacks(ppFadeRunnable)
    }

    private fun startPlayPauseFade(from: Float, to: Float, durationMs: Int, pauseOnEnd: Boolean) {
        stopPlayPauseFade()
        if (durationMs <= 0) {
            activeFadeFactor = to
            player?.let { applyGainAndFade(it, activeGainDb, to, loudnessEnhancer) }
            if (pauseOnEnd) {
                player?.pause()
                activeFadeFactor = 1f
                player?.let { applyGainAndFade(it, activeGainDb, 1f, loudnessEnhancer) }
            }
            return
        }
        ppFadeRunning = true
        ppFadeStartMs = System.currentTimeMillis()
        ppFadeDurationMs = durationMs.toLong()
        ppFadeFrom = from
        ppFadeTo = to
        ppPauseOnEnd = pauseOnEnd
        mainHandler.post(ppFadeRunnable)
    }

    private fun maybeStartCrossfade(current: ExoPlayer) {
        if (crossfadeRunning || crossfadeMs <= 0) return
        val nextUri = pendingNextUri ?: return
        val nextId = pendingNextMediaId ?: return
        val dur = current.duration
        if (dur == C.TIME_UNSET || dur <= crossfadeMs + 1500L) return
        val remaining = dur - current.currentPosition
        if (remaining > crossfadeMs.toLong() || remaining <= 120L) return

        beginCrossfade(current, nextUri, nextId, pendingNextGainDb, crossfadeMs)
    }

    private fun beginCrossfade(
        current: ExoPlayer,
        nextUriStr: String,
        nextMediaId: String,
        nextGainDb: Float,
        fadeMs: Int,
    ) {
        stopPlayPauseFade()
        releaseOutgoingPlayer()

        val prevListener = primaryListener
        if (prevListener != null) {
            current.removeListener(prevListener)
        }

        // 将当前播放器转为淡出实例
        outgoingPlayer = current
        outgoingEnhancer = loudnessEnhancer
        outgoingGainDb = activeGainDb
        loudnessEnhancer = null
        primaryListener = null

        // 创建并启动淡入新实例
        val incoming = createExoPlayer()
        val incomingListener = buildPrimaryListener(incoming)
        incoming.addListener(incomingListener)
        player = incoming
        primaryListener = incomingListener
        activeMediaId = nextMediaId
        activeGainDb = nextGainDb.coerceIn(MIN_GAIN_DB, MAX_GAIN_DB)
        activeFadeFactor = 0f
        completedSent = false
        pendingNextUri = null
        pendingNextMediaId = null
        pendingNextGainDb = 0f

        rebindPrimaryEnhancer(incoming.audioSessionId)
        val uri = parseMediaUri(nextUriStr)
        val mediaItem = MediaItem.Builder().setUri(uri).setMediaId(nextMediaId).build()
        incoming.setMediaItem(mediaItem, 0L)
        incoming.playbackParameters = PlaybackParameters(activeSpeed)
        applyGainAndFade(incoming, activeGainDb, 0f, loudnessEnhancer)
        incoming.playWhenReady = true
        incoming.prepare()

        crossfadeRunning = true
        crossfadeStartMs = System.currentTimeMillis()
        crossfadeDurationMs = fadeMs.toLong()
        mainHandler.post(crossfadeRunnable)
        startPositionTicker()

        logMsg("crossfade started: nextMediaId=$nextMediaId fadeMs=$fadeMs outGain=$outgoingGainDb inGain=$activeGainDb")
        channel.invokeMethod(
            "onMediaItemTransition",
            mapOf(
                "mediaId" to nextMediaId,
                "reason" to "crossfade",
            ),
        )
        emitState(incoming)
    }

    private fun syncGaplessQueue(exo: ExoPlayer) {
        // 移除当前项之后的旧预队列项
        val curIdx = exo.currentMediaItemIndex
        while (exo.mediaItemCount > curIdx + 1) {
            exo.removeMediaItem(exo.mediaItemCount - 1)
        }
        if (!gaplessEnabled || crossfadeMs > 0) return
        val nextUriStr = pendingNextUri ?: return
        val nextId = pendingNextMediaId ?: return
        val nextItem = MediaItem.Builder()
            .setUri(parseMediaUri(nextUriStr))
            .setMediaId(nextId)
            .build()
        exo.addMediaItem(curIdx + 1, nextItem)
        logMsg("gapless queued next: mediaId=$nextId gainDb=$pendingNextGainDb uri=$nextUriStr")
    }

    private fun extractSelectedAudioFormat(p: ExoPlayer): Format? {
        for (group in p.currentTracks.groups) {
            if (group.type == C.TRACK_TYPE_AUDIO && group.isSelected) {
                for (i in 0 until group.length) {
                    if (group.isTrackSelected(i)) {
                        return group.getTrackFormat(i)
                    }
                }
            }
        }
        return null
    }

    private fun pcmEncodingToBitDepth(pcmEncoding: Int): Int {
        return when (pcmEncoding) {
            C.ENCODING_PCM_8BIT -> 8
            C.ENCODING_PCM_16BIT -> 16
            C.ENCODING_PCM_24BIT, C.ENCODING_PCM_24BIT_BIG_ENDIAN -> 24
            C.ENCODING_PCM_32BIT, C.ENCODING_PCM_32BIT_BIG_ENDIAN -> 32
            C.ENCODING_PCM_FLOAT -> 32
            else -> 0
        }
    }

    private fun pcmEncodingLabel(pcmEncoding: Int): String {
        return when (pcmEncoding) {
            C.ENCODING_PCM_8BIT -> "8-bit PCM"
            C.ENCODING_PCM_16BIT -> "16-bit PCM"
            C.ENCODING_PCM_24BIT, C.ENCODING_PCM_24BIT_BIG_ENDIAN -> "24-bit PCM"
            C.ENCODING_PCM_32BIT, C.ENCODING_PCM_32BIT_BIG_ENDIAN -> "32-bit PCM"
            C.ENCODING_PCM_FLOAT -> "32-bit float"
            else -> ""
        }
    }

    private fun buildAudioFormatMap(p: ExoPlayer?): Map<String, Any?> {
        if (p == null) {
            return mapOf(
                "mimeType" to "",
                "codecs" to "",
                "sampleRate" to 0,
                "channelCount" to 0,
                "bitDepth" to 0,
                "pcmEncoding" to "",
                "bitrate" to 0,
                "audioSessionId" to 0,
                "appliedGainDb" to activeGainDb.toDouble(),
                "loudnessEnhancerActive" to false,
                "gaplessEnabled" to gaplessEnabled,
                "crossfadeMs" to crossfadeMs,
                "fadeOnPlayPauseMs" to fadeOnPlayPauseMs,
            )
        }
        val f = extractSelectedAudioFormat(p)
        val mime = f?.sampleMimeType ?: ""
        val codecs = f?.codecs ?: ""
        val sampleRate = if (f != null && f.sampleRate != Format.NO_VALUE) f.sampleRate else 0
        val channels = if (f != null && f.channelCount != Format.NO_VALUE) f.channelCount else 0
        val pcmEnc = f?.pcmEncoding ?: Format.NO_VALUE
        val bitDepth = pcmEncodingToBitDepth(pcmEnc)
        val pcmLabel = pcmEncodingLabel(pcmEnc)
        val bitrate = when {
            f == null -> 0
            f.bitrate != Format.NO_VALUE && f.bitrate > 0 -> f.bitrate
            f.averageBitrate != Format.NO_VALUE && f.averageBitrate > 0 -> f.averageBitrate
            f.peakBitrate != Format.NO_VALUE && f.peakBitrate > 0 -> f.peakBitrate
            else -> 0
        }
        val enhancerActive = loudnessEnhancer?.let {
            try {
                it.enabled
            } catch (_: Throwable) {
                false
            }
        } ?: false
        return mapOf(
            "mimeType" to mime,
            "codecs" to codecs,
            "sampleRate" to sampleRate,
            "channelCount" to channels,
            "bitDepth" to bitDepth,
            "pcmEncoding" to pcmLabel,
            "bitrate" to bitrate,
            "audioSessionId" to p.audioSessionId,
            "appliedGainDb" to activeGainDb.toDouble(),
            "loudnessEnhancerActive" to enhancerActive,
            "gaplessEnabled" to gaplessEnabled,
            "crossfadeMs" to crossfadeMs,
            "fadeOnPlayPauseMs" to fadeOnPlayPauseMs,
        )
    }

    private fun emitAudioFormat(p: ExoPlayer, force: Boolean = false) {
        val map = buildAudioFormatMap(p)
        val key = "${map["mimeType"]}|${map["sampleRate"]}|${map["channelCount"]}|${map["bitDepth"]}|${map["bitrate"]}|${map["audioSessionId"]}|${map["appliedGainDb"]}|${map["loudnessEnhancerActive"]}"
        if (!force && key == lastEmittedFormatKey) return
        lastEmittedFormatKey = key
        logMsg("audioFormat: mime=${map["mimeType"]} codecs=${map["codecs"]} sr=${map["sampleRate"]}Hz ch=${map["channelCount"]} bits=${map["bitDepth"]} (${map["pcmEncoding"]}) bitrate=${map["bitrate"]}bps session=${map["audioSessionId"]} gain=${map["appliedGainDb"]}dB enhancer=${map["loudnessEnhancerActive"]}")
        channel.invokeMethod("onAudioFormatChanged", map)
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
            "mediaId" to (activeMediaId ?: ""),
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
                    val gainDb = (call.argument<Number>("gainDb"))?.toFloat() ?: activeGainDb
                    val speed = (call.argument<Number>("speed"))?.toFloat()
                    val mediaId = call.argument<String>("mediaId") ?: uriStr
                    val optGapless = call.argument<Boolean>("gaplessEnabled")
                    val optCrossfadeMs = (call.argument<Number>("crossfadeMs"))?.toInt()
                    val optFadePpMs = (call.argument<Number>("fadeOnPlayPauseMs"))?.toInt()

                    if (optGapless != null) gaplessEnabled = optGapless
                    if (optCrossfadeMs != null) crossfadeMs = optCrossfadeMs.coerceIn(0, 12000)
                    if (optFadePpMs != null) fadeOnPlayPauseMs = optFadePpMs.coerceIn(0, 1500)

                    stopCrossfade()
                    stopPlayPauseFade()
                    completedSent = false
                    pendingNextUri = null
                    pendingNextMediaId = null
                    pendingNextGainDb = 0f

                    // 若上一个实例曾进入致命错误态，彻底重建 ExoPlayer，防止无法再次起播
                    val prevPlayer = player
                    if (prevPlayer != null && prevPlayer.playerError != null) {
                        logMsg("open: 检测到上次 playerError=${prevPlayer.playerError?.errorCodeName}，重建 ExoPlayer 实例")
                        releasePlayer()
                    }
                    val exo = ensurePlayer()
                    openSeq++
                    val prevMediaId = activeMediaId
                    val prevState = exo.playbackState
                    activeMediaId = mediaId
                    activeUri = uriStr
                    activeStartPosMs = startPosMs.coerceAtLeast(0L)
                    activeGainDb = gainDb.coerceIn(MIN_GAIN_DB, MAX_GAIN_DB)
                    activeFadeFactor = if (playWhenReady && fadeOnPlayPauseMs > 0) 0f else 1f
                    if (speed != null) {
                        activeSpeed = speed.coerceIn(0.25f, 4.0f)
                        exo.playbackParameters = PlaybackParameters(activeSpeed)
                    }

                    val uri = parseMediaUri(uriStr)
                    val mediaItem = MediaItem.Builder().setUri(uri).setMediaId(mediaId).build()
                    logMsg("open: seq=$openSeq prevMediaId=$prevMediaId prevState=$prevState mediaId=$mediaId uri=$uri startPosMs=$startPosMs playWhenReady=$playWhenReady gainDb=$activeGainDb gapless=$gaplessEnabled crossfadeMs=$crossfadeMs fadePpMs=$fadeOnPlayPauseMs")
                    exo.stop()
                    exo.setMediaItem(mediaItem, activeStartPosMs)
                    applyGainAndFade(exo, activeGainDb, activeFadeFactor, loudnessEnhancer)
                    exo.playWhenReady = playWhenReady
                    exo.prepare()
                    if (playWhenReady && fadeOnPlayPauseMs > 0) {
                        startPlayPauseFade(0f, 1f, fadeOnPlayPauseMs, pauseOnEnd = false)
                    }
                    emitState(exo)
                    result.success(null)
                }

                "setNextMediaItem" -> {
                    val uriStr = call.argument<String>("uri")
                    val mediaId = call.argument<String>("mediaId")
                    val gainDb = (call.argument<Number>("gainDb"))?.toFloat() ?: 0f
                    if (uriStr.isNullOrEmpty() || mediaId.isNullOrEmpty()) {
                        pendingNextUri = null
                        pendingNextMediaId = null
                        pendingNextGainDb = 0f
                        player?.let { syncGaplessQueue(it) }
                        result.success(null)
                        return@post
                    }
                    pendingNextUri = uriStr
                    pendingNextMediaId = mediaId
                    pendingNextGainDb = gainDb.coerceIn(MIN_GAIN_DB, MAX_GAIN_DB)
                    player?.let { syncGaplessQueue(it) }
                    result.success(null)
                }

                "configurePlaybackOptions" -> {
                    val optGapless = call.argument<Boolean>("gaplessEnabled")
                    val optCrossfadeMs = (call.argument<Number>("crossfadeMs"))?.toInt()
                    val optFadePpMs = (call.argument<Number>("fadeOnPlayPauseMs"))?.toInt()
                    if (optGapless != null) gaplessEnabled = optGapless
                    if (optCrossfadeMs != null) crossfadeMs = optCrossfadeMs.coerceIn(0, 12000)
                    if (optFadePpMs != null) fadeOnPlayPauseMs = optFadePpMs.coerceIn(0, 1500)
                    logMsg("configurePlaybackOptions: gapless=$gaplessEnabled crossfadeMs=$crossfadeMs fadePpMs=$fadeOnPlayPauseMs")
                    player?.let {
                        syncGaplessQueue(it)
                        emitAudioFormat(it, force = true)
                    }
                    result.success(null)
                }

                "setLoudnessGain" -> {
                    val gainDb = (call.argument<Number>("gainDb"))?.toFloat() ?: 0f
                    activeGainDb = gainDb.coerceIn(MIN_GAIN_DB, MAX_GAIN_DB)
                    player?.let {
                        applyGainAndFade(it, activeGainDb, activeFadeFactor, loudnessEnhancer)
                        logMsg("setLoudnessGain: gainDb=$activeGainDb dB (enhancer=${loudnessEnhancer != null && activeGainDb > 0.01f})")
                        emitAudioFormat(it, force = true)
                    }
                    result.success(null)
                }

                "getAudioFormat" -> {
                    result.success(buildAudioFormatMap(player))
                }

                "play" -> {
                    resumeOrRecoverPlay()
                    result.success(null)
                }

                "pause" -> {
                    player?.let {
                        if (fadeOnPlayPauseMs > 0 && it.isPlaying) {
                            startPlayPauseFade(activeFadeFactor, 0f, fadeOnPlayPauseMs, pauseOnEnd = true)
                        } else {
                            stopPlayPauseFade()
                            it.pause()
                            emitState(it)
                        }
                    }
                    result.success(null)
                }

                "togglePlayPause" -> {
                    player?.let {
                        if (it.isPlaying) {
                            if (fadeOnPlayPauseMs > 0) {
                                startPlayPauseFade(activeFadeFactor, 0f, fadeOnPlayPauseMs, pauseOnEnd = true)
                            } else {
                                stopPlayPauseFade()
                                it.pause()
                                emitState(it)
                            }
                        } else {
                            resumeOrRecoverPlay()
                        }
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
                    activeFadeFactor = v.coerceIn(0f, 1f)
                    player?.let {
                        applyGainAndFade(it, activeGainDb, activeFadeFactor, loudnessEnhancer)
                    }
                    result.success(null)
                }

                "setSpeed" -> {
                    val s = (call.argument<Number>("speed"))?.toFloat() ?: 1.0f
                    activeSpeed = s.coerceIn(0.25f, 4.0f)
                    player?.playbackParameters = PlaybackParameters(activeSpeed)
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
                                "mediaId" to "",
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
                                "mediaId" to (activeMediaId ?: ""),
                            ),
                        )
                    }
                }

                "stop" -> {
                    val expectedMediaId = call.argument<String>("expectedMediaId")
                    if (!expectedMediaId.isNullOrEmpty() &&
                        !activeMediaId.isNullOrEmpty() &&
                        expectedMediaId != activeMediaId
                    ) {
                        logMsg("ignore stale stop: expectedMediaId=$expectedMediaId activeMediaId=$activeMediaId seq=$openSeq")
                        result.success(null)
                        return@post
                    }
                    stopPositionTicker()
                    stopCrossfade()
                    stopPlayPauseFade()
                    pendingNextUri = null
                    pendingNextMediaId = null
                    pendingNextGainDb = 0f
                    activeMediaId = null
                    activeUri = null
                    activeStartPosMs = 0L
                    player?.let {
                        logMsg("stop: seq=$openSeq expectedMediaId=$expectedMediaId")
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

                "getEqualizerInfo" -> {
                    if (equalizer == null) {
                        val sid = player?.audioSessionId ?: C.AUDIO_SESSION_ID_UNSET
                        equalizer = createEqualizerForSession(sid)
                    }
                    result.success(buildEqualizerInfo())
                }

                "setEqualizerEnabled" -> {
                    eqEnabled = (call.arguments as? Boolean) ?: false
                    try {
                        equalizer?.enabled = eqEnabled
                    } catch (e: Throwable) {
                        logMsg("setEqualizerEnabled failed: ${e.message}")
                    }
                    result.success(null)
                }

                "setEqualizerBandLevel" -> {
                    val args = call.arguments as? Map<*, *>
                    val band = (args?.get("band") as? Number)?.toInt() ?: 0
                    val levelMb = (args?.get("levelMb") as? Number)?.toInt() ?: 0
                    eqBandLevelsMb[band] = levelMb
                    try {
                        equalizer?.let { eq ->
                            val range = eq.bandLevelRange
                            val clamped = levelMb.coerceIn(range[0].toInt(), range[1].toInt())
                            eq.setBandLevel(band.toShort(), clamped.toShort())
                        }
                    } catch (e: Throwable) {
                        logMsg("setEqualizerBandLevel failed: ${e.message}")
                    }
                    result.success(null)
                }

                "setEqualizerPreset" -> {
                    val presetIdx = (call.arguments as? Number)?.toInt() ?: 0
                    try {
                        equalizer?.let { eq ->
                            if (presetIdx in 0 until eq.numberOfPresets.toInt()) {
                                eq.usePreset(presetIdx.toShort())
                                eqBandLevelsMb.clear()
                                for (i in 0 until eq.numberOfBands.toInt()) {
                                    eqBandLevelsMb[i] = eq.getBandLevel(i.toShort()).toInt()
                                }
                            }
                        }
                    } catch (e: Throwable) {
                        logMsg("setEqualizerPreset failed: ${e.message}")
                    }
                    result.success(buildEqualizerInfo())
                }

                "resetEqualizer" -> {
                    eqBandLevelsMb.clear()
                    try {
                        equalizer?.let { eq ->
                            for (i in 0 until eq.numberOfBands.toInt()) {
                                eq.setBandLevel(i.toShort(), 0.toShort())
                                eqBandLevelsMb[i] = 0
                            }
                        }
                    } catch (e: Throwable) {
                        logMsg("resetEqualizer failed: ${e.message}")
                    }
                    result.success(buildEqualizerInfo())
                }

                "setParametricEq" -> {
                    val args = call.arguments as? Map<*, *>
                    val enabled = args?.get("enabled") == true
                    val preampDb = (args?.get("preampDb") as? Number)?.toDouble() ?: 0.0
                    val rawFilters = args?.get("filters") as? List<*>
                    val parsed = mutableListOf<ParametricEqAudioProcessor.FilterSpec>()
                    if (rawFilters != null) {
                        for (item in rawFilters) {
                            val fm = item as? Map<*, *> ?: continue
                            val type = (fm["type"] as? String) ?: "PK"
                            val freqHz = (fm["freqHz"] as? Number)?.toDouble() ?: continue
                            val gainDb = (fm["gainDb"] as? Number)?.toDouble() ?: 0.0
                            val q = (fm["q"] as? Number)?.toDouble() ?: 1.41
                            parsed.add(
                                ParametricEqAudioProcessor.FilterSpec(
                                    type = type,
                                    freqHz = freqHz,
                                    gainDb = gainDb,
                                    q = q,
                                ),
                            )
                        }
                    }
                    peqEnabled = enabled
                    peqPreampDb = preampDb
                    peqFilters = parsed
                    for (proc in peqProcessors) {
                        proc.updateProfile(peqEnabled, peqPreampDb, peqFilters)
                    }
                    logMsg("setParametricEq: enabled=$peqEnabled preamp=${peqPreampDb}dB filters=${peqFilters.size} procs=${peqProcessors.size}")
                    result.success(null)
                }

                "clearParametricEq" -> {
                    peqEnabled = false
                    peqPreampDb = 0.0
                    peqFilters = emptyList()
                    for (proc in peqProcessors) {
                        proc.clearProfile()
                    }
                    logMsg("clearParametricEq")
                    result.success(null)
                }

                else -> result.notImplemented()
            }
        }
    }

    private fun resumeOrRecoverPlay() {
        var exo = player
        if (exo == null || exo.playerError != null) {
            val savedUri = activeUri
            val savedId = activeMediaId
            if (!savedUri.isNullOrEmpty()) {
                logMsg("resumeOrRecoverPlay: playerError=${exo?.playerError?.errorCodeName}，重建并恢复 mediaId=$savedId")
                val savedPos = exo?.currentPosition?.coerceAtLeast(0L) ?: activeStartPosMs
                val savedGain = activeGainDb
                releasePlayer()
                exo = ensurePlayer()
                activeUri = savedUri
                activeMediaId = savedId
                activeStartPosMs = savedPos
                activeGainDb = savedGain
                val item = MediaItem.Builder()
                    .setUri(parseMediaUri(savedUri))
                    .setMediaId(savedId ?: savedUri)
                    .build()
                exo.setMediaItem(item, savedPos)
                exo.prepare()
            } else if (exo == null) {
                return
            }
        }
        val activeExo = exo ?: return
        if (activeExo.playbackState == Player.STATE_IDLE) {
            if (activeExo.mediaItemCount > 0) {
                logMsg("resumeOrRecoverPlay: 处于 STATE_IDLE，补调 prepare() mediaId=$activeMediaId")
                activeExo.prepare()
            } else {
                val savedUri = activeUri
                if (!savedUri.isNullOrEmpty()) {
                    val savedId = activeMediaId ?: savedUri
                    logMsg("resumeOrRecoverPlay: 队列为空但存在 activeUri，重建 MediaItem 并 prepare() mediaId=$savedId")
                    val item = MediaItem.Builder()
                        .setUri(parseMediaUri(savedUri))
                        .setMediaId(savedId)
                        .build()
                    activeExo.setMediaItem(item, activeStartPosMs.coerceAtLeast(0L))
                    activeExo.prepare()
                }
            }
        } else if (activeExo.playbackState == Player.STATE_ENDED) {
            completedSent = false
            activeExo.seekTo(0L)
        }
        if (fadeOnPlayPauseMs > 0) {
            activeFadeFactor = 0f
            applyGainAndFade(activeExo, activeGainDb, 0f, loudnessEnhancer)
            activeExo.play()
            startPlayPauseFade(0f, 1f, fadeOnPlayPauseMs, pauseOnEnd = false)
        } else {
            activeFadeFactor = 1f
            applyGainAndFade(activeExo, activeGainDb, 1f, loudnessEnhancer)
            activeExo.play()
        }
        emitState(activeExo)
    }

    private fun releasePlayer() {
        stopPositionTicker()
        stopCrossfade()
        stopPlayPauseFade()
        releaseEnhancer(loudnessEnhancer)
        loudnessEnhancer = null
        releaseEqualizer(equalizer)
        equalizer = null
        peqProcessors.clear()
        primaryListener = null
        pendingNextUri = null
        pendingNextMediaId = null
        pendingNextGainDb = 0f
        activeMediaId = null
        activeGainDb = 0f
        activeFadeFactor = 1f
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
