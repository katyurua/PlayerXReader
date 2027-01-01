package com.katyurua.playerxreader

import android.content.Context
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.Surface
import android.view.SurfaceView
import android.view.View
import java.lang.ref.WeakReference
import `is`.xyz.mpv.MPVLib
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.Locale
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.abs

/**
 * Native bridge wrapping upstream `mpv-android` (`is.xyz.mpv.MPVLib`).
 *
 * Provides:
 * - Zero-copy hardware Surface attachment via [attachSurface] / [detachSurface]
 * - MethodChannel `com.katyurua.playerxreader/mpv` for playback, tracks, properties, and batch stats
 * - EventChannel `com.katyurua.playerxreader/mpv_events` for position, duration, playing, buffering,
 *   completion, video dimensions, and track-list updates
 */
class MpvPlayerHandler(
    private val appContext: Context,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler, EventChannel.StreamHandler, MPVLib.EventObserver, MPVLib.LogObserver {

    companion object {
        private const val TAG = "MpvPlayerHandler"
        private const val METHOD_CHANNEL = "com.katyurua.playerxreader/mpv"
        private const val EVENT_CHANNEL = "com.katyurua.playerxreader/mpv_events"
        const val VIEW_TYPE = "com.katyurua.playerxreader/mpv_surface"
        private const val LARGE_BUFFER_THRESHOLD_SAMPLES = 4800 // ~100ms @ 48kHz
        private const val RAMP_MIN_DELTA = 0.45
        private const val RAMP_STEP_INTERVAL_MS = 45L
        private val DEVICE_BUFFER_REGEX = Regex("""device buffer:\s*(\d+)\s*samples""", RegexOption.IGNORE_CASE)
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val workerExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "mpv-bridge-worker").apply { isDaemon = true }
    }
    private val lock = Any()
    private val speedProbeGen = AtomicLong(0L)

    @Volatile
    private var lastDeviceBufferSamples: Int = 0

    @Volatile
    private var lastAppliedSpeed: Double = 1.0

    private val methodChannel = MethodChannel(messenger, METHOD_CHANNEL)
    private val eventChannel = EventChannel(messenger, EVENT_CHANNEL)
    private var eventSink: EventChannel.EventSink? = null

    @Volatile
    private var isInitialized: Boolean = false

    @Volatile
    private var surfaceAttached: Boolean = false

    @Volatile
    private var voInUse: String = "gpu"

    @Volatile
    private var lastWidth: Int = 0

    @Volatile
    private var lastHeight: Int = 0

    @Volatile
    private var lastSurfaceWidth: Int = 0

    @Volatile
    private var lastSurfaceHeight: Int = 0

    @Volatile
    private var lastPause: Boolean = true

    @Volatile
    private var lastPausedForCache: Boolean = false

    @Volatile
    private var lastCoreIdle: Boolean = true

    @Volatile
    private var lastEofReached: Boolean = false

    @Volatile
    private var fileLoading: Boolean = false

    private var pendingLoadCommand: Array<String>? = null

    @Volatile
    private var activeSurfaceViewRef: WeakReference<SurfaceView>? = null

    @Volatile
    private var lastEmittedPosMs: Long = -1L

    @Volatile
    private var tracksRefreshScheduled: Boolean = false

    private val tracksRefreshRunnable = Runnable {
        tracksRefreshScheduled = false
        workerExecutor.execute {
            val snapshot = synchronized(lock) { readTracksSnapshot() }
            emitEvent("tracks", snapshot)
        }
    }

    init {
        methodChannel.setMethodCallHandler(this)
        eventChannel.setStreamHandler(this)
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        eventSink = events
    }

    override fun onCancel(arguments: Any?) {
        eventSink = null
    }

    private fun emitEvent(type: String, value: Any?) {
        mainHandler.post {
            eventSink?.success(mapOf("type" to type, "value" to value))
        }
    }

    private fun emitBufferingState() {
        val buffering = fileLoading || lastPausedForCache || (lastCoreIdle && !lastPause)
        emitEvent("buffering", buffering)
    }

    private fun ensureMpvConfigAssets(): File {
        val configDir = File(appContext.filesDir, "mpv")
        if (!configDir.exists()) configDir.mkdirs()
        val caFile = File(configDir, "cacert.pem")
        if (!caFile.exists()) {
            try {
                appContext.assets.open("cacert.pem").use { input ->
                    caFile.outputStream().use { output ->
                        input.copyTo(output)
                    }
                }
            } catch (e: Throwable) {
                Log.w(TAG, "Failed to copy cacert.pem: ${e.message}")
            }
        }
        return configDir
    }

    private fun initializeInternal(options: Map<*, *>?) {
        synchronized(lock) {
            if (isInitialized) {
                return
            }
            val configDir = ensureMpvConfigAssets()
            val cacheDir = File(appContext.cacheDir, "mpv")
            if (!cacheDir.exists()) cacheDir.mkdirs()

            MPVLib.create(appContext)
            MPVLib.setOptionString("config", "yes")
            MPVLib.setOptionString("config-dir", configDir.absolutePath)
            MPVLib.setOptionString("gpu-shader-cache-dir", cacheDir.absolutePath)
            MPVLib.setOptionString("icc-cache-dir", cacheDir.absolutePath)

            val caFile = File(configDir, "cacert.pem")
            if (caFile.exists()) {
                MPVLib.setOptionString("tls-verify", "yes")
                MPVLib.setOptionString("tls-ca-file", caFile.absolutePath)
            }

            // Performance-first defaults for mpv-android zero-copy SurfaceView rendering
            val hwdec = (options?.get("hwdec") as? String)
                ?: "mediacodec,mediacodec-copy,auto-safe"
            voInUse = (options?.get("vo") as? String) ?: "gpu"
            MPVLib.setOptionString("vo", voInUse)
            MPVLib.setOptionString("gpu-context", "android")
            MPVLib.setOptionString("opengl-es", "yes")
            MPVLib.setOptionString("ao", "aaudio,audiotrack")
            MPVLib.setOptionString("hwdec", hwdec)
            MPVLib.setOptionString("hwdec-codecs", "all")
            MPVLib.setOptionString("hr-seek", "no")
            // Keep audio buffer tight and keep scaletempo2 permanently in the filter chain
            // so switching speed (e.g. long-press 1x -> 2x -> 1x) doesn't stall video on
            // the old-speed AudioTrack buffer or rebuild the audio filter graph dynamically.
            MPVLib.setOptionString("audio-buffer", "0.05")
            MPVLib.setOptionString("audio-wait-open", "0")
            MPVLib.setOptionString("af", "scaletempo2")
            MPVLib.setOptionString("demuxer-seekable-cache", "yes")
            MPVLib.setOptionString("cache-pause-wait", "0.1")
            MPVLib.setOptionString("ytdl", "no")
            MPVLib.setOptionString("keep-open", "no")

            // Scale subtitles with the actual video frame instead of locking them
            // to a fixed 720p virtual height (sub-scale-by-window=no shrinks landscape
            // subs) or the full window height (which makes portrait subs huge).
            MPVLib.setOptionString("sub-scale-by-window", "yes")
            MPVLib.setOptionString("sub-scale-with-window", "no")
            MPVLib.setOptionString("sub-ass-scale-with-window", "no")
            MPVLib.setOptionString("osd-scale-by-window", "no")

            val demuxerMaxBytes = (options?.get("demuxerMaxBytes") as? Number)?.toLong()
            if (demuxerMaxBytes != null && demuxerMaxBytes > 0L) {
                MPVLib.setOptionString("demuxer-max-bytes", demuxerMaxBytes.toString())
                MPVLib.setOptionString("demuxer-max-back-bytes", (demuxerMaxBytes / 2).coerceAtLeast(16L * 1024L * 1024L).toString())
            }

            MPVLib.init()

            MPVLib.setOptionString("force-window", "no")
            MPVLib.setOptionString("idle", "once")

            MPVLib.addObserver(this)
            MPVLib.addLogObserver(this)
            observeDefaultProperties()
            isInitialized = true
        }
    }

    private fun observeDefaultProperties() {
        MPVLib.observeProperty("time-pos", MPVLib.MpvFormat.MPV_FORMAT_DOUBLE)
        MPVLib.observeProperty("duration", MPVLib.MpvFormat.MPV_FORMAT_DOUBLE)
        MPVLib.observeProperty("pause", MPVLib.MpvFormat.MPV_FORMAT_FLAG)
        MPVLib.observeProperty("paused-for-cache", MPVLib.MpvFormat.MPV_FORMAT_FLAG)
        MPVLib.observeProperty("core-idle", MPVLib.MpvFormat.MPV_FORMAT_FLAG)
        MPVLib.observeProperty("eof-reached", MPVLib.MpvFormat.MPV_FORMAT_FLAG)
        MPVLib.observeProperty("width", MPVLib.MpvFormat.MPV_FORMAT_INT64)
        MPVLib.observeProperty("height", MPVLib.MpvFormat.MPV_FORMAT_INT64)
        MPVLib.observeProperty("speed", MPVLib.MpvFormat.MPV_FORMAT_DOUBLE)
        MPVLib.observeProperty("track-list/count", MPVLib.MpvFormat.MPV_FORMAT_INT64)
        MPVLib.observeProperty("aid", MPVLib.MpvFormat.MPV_FORMAT_STRING)
        MPVLib.observeProperty("sid", MPVLib.MpvFormat.MPV_FORMAT_STRING)
        MPVLib.observeProperty("vid", MPVLib.MpvFormat.MPV_FORMAT_STRING)
    }

    fun registerSurfaceView(view: SurfaceView) {
        activeSurfaceViewRef = WeakReference(view)
    }

    fun unregisterSurfaceView(view: SurfaceView) {
        if (activeSurfaceViewRef?.get() === view) {
            activeSurfaceViewRef = null
        }
    }

    fun attachSurface(surface: Surface) {
        synchronized(lock) {
            if (!isInitialized) {
                initializeInternal(null)
            }
            if (!surface.isValid) return
            MPVLib.attachSurface(surface)
            MPVLib.setOptionString("force-window", "yes")
            surfaceAttached = true

            val pending = pendingLoadCommand
            if (pending != null) {
                pendingLoadCommand = null
                MPVLib.command(pending)
            } else {
                MPVLib.setPropertyString("vo", voInUse)
            }
        }
    }

    fun onSurfaceSizeChanged(width: Int, height: Int) {
        synchronized(lock) {
            if (!isInitialized || width <= 0 || height <= 0) return
            if (lastSurfaceWidth == width && lastSurfaceHeight == height) return
            lastSurfaceWidth = width
            lastSurfaceHeight = height
            MPVLib.setPropertyString("android-surface-size", "${width}x${height}")
        }
    }

    fun detachSurface() {
        synchronized(lock) {
            if (!isInitialized || !surfaceAttached) return
            try {
                MPVLib.setPropertyString("vo", "null")
                MPVLib.setPropertyString("force-window", "no")
                MPVLib.detachSurface()
            } catch (e: Throwable) {
                Log.w(TAG, "detachSurface error: ${e.message}")
            } finally {
                surfaceAttached = false
                lastSurfaceWidth = 0
                lastSurfaceHeight = 0
            }
        }
    }

    private fun scheduleTracksSnapshot() {
        if (tracksRefreshScheduled) return
        tracksRefreshScheduled = true
        mainHandler.postDelayed(tracksRefreshRunnable, 50L)
    }

    private fun readTracksSnapshot(): Map<String, Any?> {
        if (!isInitialized) {
            return mapOf(
                "audio" to emptyList<Map<String, Any?>>(),
                "subtitle" to emptyList<Map<String, Any?>>(),
                "video" to emptyList<Map<String, Any?>>(),
                "aid" to "auto",
                "sid" to "auto",
                "vid" to "auto",
            )
        }
        val count = MPVLib.getPropertyInt("track-list/count") ?: 0
        val audio = mutableListOf<Map<String, Any?>>()
        val subtitle = mutableListOf<Map<String, Any?>>()
        val video = mutableListOf<Map<String, Any?>>()

        for (i in 0 until count) {
            val type = MPVLib.getPropertyString("track-list/$i/type") ?: continue
            val id = MPVLib.getPropertyInt("track-list/$i/id")?.toString() ?: continue
            val title = MPVLib.getPropertyString("track-list/$i/title")
            val lang = MPVLib.getPropertyString("track-list/$i/lang")
            val codec = MPVLib.getPropertyString("track-list/$i/codec")
            val selected = MPVLib.getPropertyBoolean("track-list/$i/selected") ?: false
            val external = MPVLib.getPropertyBoolean("track-list/$i/external") ?: false
            val isDefault = MPVLib.getPropertyBoolean("track-list/$i/default") ?: false

            val entry = mapOf(
                "id" to id,
                "title" to title,
                "language" to lang,
                "codec" to codec,
                "selected" to selected,
                "external" to external,
                "default" to isDefault,
            )
            when (type) {
                "audio" -> audio.add(entry)
                "sub" -> subtitle.add(entry)
                "video" -> video.add(entry)
            }
        }

        val aid = MPVLib.getPropertyString("aid") ?: "auto"
        val sid = MPVLib.getPropertyString("sid") ?: "auto"
        val vid = MPVLib.getPropertyString("vid") ?: "auto"

        return mapOf(
            "audio" to audio,
            "subtitle" to subtitle,
            "video" to video,
            "aid" to aid,
            "sid" to sid,
            "vid" to vid,
        )
    }

    private fun destroyInternal() {
        synchronized(lock) {
            if (!isInitialized) return
            pendingLoadCommand = null
            try {
                MPVLib.removeObserver(this)
                MPVLib.removeLogObserver(this)
                if (surfaceAttached) {
                    MPVLib.setPropertyString("vo", "null")
                    MPVLib.setPropertyString("force-window", "no")
                    MPVLib.detachSurface()
                    surfaceAttached = false
                }
                MPVLib.destroy()
            } catch (e: Throwable) {
                Log.w(TAG, "destroyInternal error: ${e.message}")
            } finally {
                isInitialized = false
                lastWidth = 0
                lastHeight = 0
                lastPause = true
                lastPausedForCache = false
                lastCoreIdle = true
                lastEofReached = false
                fileLoading = false
                lastEmittedPosMs = -1L
                mainHandler.removeCallbacks(tracksRefreshRunnable)
                tracksRefreshScheduled = false
            }
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "initialize" -> {
                val args = call.arguments as? Map<*, *>
                workerExecutor.execute {
                    try {
                        initializeInternal(args)
                        mainHandler.post { result.success(true) }
                    } catch (e: Throwable) {
                        Log.e(TAG, "initialize failed", e)
                        mainHandler.post { result.error("MPV_INIT_ERROR", e.message, null) }
                    }
                }
            }
            "open" -> {
                val args = call.arguments as? Map<*, *>
                val uri = args?.get("uri") as? String
                if (uri.isNullOrEmpty()) {
                    result.error("INVALID_URI", "URI must not be empty", null)
                    return
                }
                val startSec = (args["startSec"] as? Number)?.toDouble() ?: 0.0
                val play = (args["play"] as? Boolean) ?: true
                workerExecutor.execute {
                    try {
                        synchronized(lock) {
                            if (!isInitialized) initializeInternal(null)
                            fileLoading = true
                            lastEofReached = false
                            lastEmittedPosMs = -1L
                            MPVLib.setPropertyBoolean("pause", !play)
                            val optionsStr = if (startSec > 0.0) {
                                "start=+${startSec}"
                            } else {
                                ""
                            }
                            val cmd = if (optionsStr.isNotEmpty()) {
                                arrayOf("loadfile", uri, "replace", "-1", optionsStr)
                            } else {
                                arrayOf("loadfile", uri, "replace")
                            }
                            if (surfaceAttached) {
                                MPVLib.command(cmd)
                            } else {
                                pendingLoadCommand = cmd
                            }
                        }
                        emitBufferingState()
                        mainHandler.post { result.success(null) }
                    } catch (e: Throwable) {
                        fileLoading = false
                        mainHandler.post { result.error("MPV_OPEN_ERROR", e.message, null) }
                    }
                }
            }
            "play" -> {
                workerExecutor.execute {
                    synchronized(lock) {
                        if (isInitialized) MPVLib.setPropertyBoolean("pause", false)
                    }
                    mainHandler.post { result.success(null) }
                }
            }
            "pause" -> {
                workerExecutor.execute {
                    synchronized(lock) {
                        if (isInitialized) MPVLib.setPropertyBoolean("pause", true)
                    }
                    mainHandler.post { result.success(null) }
                }
            }
            "playOrPause" -> {
                workerExecutor.execute {
                    synchronized(lock) {
                        if (isInitialized) {
                            val paused = MPVLib.getPropertyBoolean("pause") ?: false
                            MPVLib.setPropertyBoolean("pause", !paused)
                        }
                    }
                    mainHandler.post { result.success(null) }
                }
            }
            "hideSurface" -> {
                mainHandler.post {
                    activeSurfaceViewRef?.get()?.visibility = View.INVISIBLE
                    result.success(null)
                }
            }
            "stop" -> {
                workerExecutor.execute {
                    synchronized(lock) {
                        pendingLoadCommand = null
                        if (isInitialized) {
                            MPVLib.command(arrayOf("stop"))
                        }
                        fileLoading = false
                    }
                    mainHandler.post { result.success(null) }
                }
            }
            "seek" -> {
                val args = call.arguments as? Map<*, *>
                val sec = (args?.get("positionSec") as? Number)?.toDouble() ?: 0.0
                val exact = (args?.get("exact") as? Boolean) ?: false
                val mode = if (exact) "absolute+exact" else "absolute+keyframes"
                workerExecutor.execute {
                    synchronized(lock) {
                        if (isInitialized) {
                            lastEmittedPosMs = -1L
                            MPVLib.command(arrayOf("seek", sec.toString(), mode))
                        }
                    }
                    mainHandler.post { result.success(null) }
                }
            }
            "setRate" -> {
                val rate = (call.arguments as? Number)?.toDouble() ?: 1.0
                val gen = speedProbeGen.incrementAndGet()
                val enqMs = System.currentTimeMillis()
                workerExecutor.execute {
                    val startMs = System.currentTimeMillis()
                    var beforeSnap = "uninit"
                    var afterSnap = "uninit"
                    var fromSpeed = lastAppliedSpeed
                    var devBufSamples = lastDeviceBufferSamples
                    var useRamp = false
                    var steps = doubleArrayOf(rate)
                    synchronized(lock) {
                        if (isInitialized) {
                            beforeSnap = captureAvSnapshotLocked()
                            val currentRaw = runCatching { MPVLib.getPropertyString("speed")?.toDoubleOrNull() }.getOrNull()
                            if (currentRaw != null && currentRaw > 0.05) {
                                fromSpeed = currentRaw
                            }
                            devBufSamples = lastDeviceBufferSamples
                            val delta = rate - fromSpeed
                            useRamp = devBufSamples >= LARGE_BUFFER_THRESHOLD_SAMPLES &&
                                abs(delta) >= RAMP_MIN_DELTA &&
                                rate <= 2.5 && fromSpeed <= 2.5 &&
                                rate >= 0.5 && fromSpeed >= 0.5
                            steps = if (useRamp) {
                                val ratios = if (delta > 0.0) {
                                    doubleArrayOf(0.35, 0.70, 1.0)
                                } else {
                                    doubleArrayOf(0.25, 0.50, 0.72, 0.88, 1.0)
                                }
                                DoubleArray(ratios.size) { idx ->
                                    if (idx == ratios.lastIndex) rate
                                    else (Math.round((fromSpeed + delta * ratios[idx]) * 100.0) / 100.0)
                                }
                            } else {
                                doubleArrayOf(rate)
                            }
                            val firstStep = steps[0]
                            MPVLib.setPropertyDouble("speed", firstStep)
                            lastAppliedSpeed = firstStep
                            afterSnap = captureAvSnapshotLocked()
                        }
                    }
                    val endMs = System.currentTimeMillis()
                    mainHandler.post { result.success(null) }
                    val mode = if (useRamp) "ramp(${steps.joinToString("->")})" else "direct"
                    PlaybackForegroundService.enqueueLog(
                        "[MPV] setRate($rate) gen=$gen mode=$mode devBuf=$devBufSamples queue=${startMs - enqMs}ms native=${endMs - startMs}ms before=[$beforeSnap] after=[$afterSnap]"
                    )
                    if (useRamp && steps.size > 1) {
                        for (i in 1 until steps.size) {
                            val stepRate = steps[i]
                            val stepDelayMs = i * RAMP_STEP_INTERVAL_MS
                            val isFinal = (i == steps.lastIndex)
                            mainHandler.postDelayed({
                                if (speedProbeGen.get() != gen || workerExecutor.isShutdown || !isInitialized) {
                                    return@postDelayed
                                }
                                runCatching {
                                    workerExecutor.execute {
                                        if (speedProbeGen.get() != gen) return@execute
                                        var stepSnap = "uninit"
                                        synchronized(lock) {
                                            if (!isInitialized) return@execute
                                            MPVLib.setPropertyDouble("speed", stepRate)
                                            lastAppliedSpeed = stepRate
                                            stepSnap = captureAvSnapshotLocked()
                                        }
                                        PlaybackForegroundService.enqueueLog(
                                            "[MPV] setRateStep gen=$gen idx=${i + 1}/${steps.size} spd=$stepRate final=$isFinal [$stepSnap]"
                                        )
                                        if (isFinal) {
                                            scheduleRateProbes(gen, rate)
                                        }
                                    }
                                }
                            }, stepDelayMs)
                        }
                    } else {
                        scheduleRateProbes(gen, rate)
                    }
                }
            }
            "setProperty" -> {
                val args = call.arguments as? Map<*, *>
                val name = args?.get("name") as? String ?: ""
                val value = args?.get("value")?.toString() ?: ""
                workerExecutor.execute {
                    synchronized(lock) {
                        if (isInitialized && name.isNotEmpty()) {
                            MPVLib.setPropertyString(name, value)
                        }
                    }
                    mainHandler.post { result.success(null) }
                }
            }
            "setProperties" -> {
                val props = call.arguments as? Map<*, *>
                if (props != null && props.isNotEmpty()) {
                    workerExecutor.execute {
                        synchronized(lock) {
                            if (isInitialized) {
                                for ((k, v) in props) {
                                    val key = k as? String ?: continue
                                    if (key.isNotEmpty()) {
                                        MPVLib.setPropertyString(key, v?.toString() ?: "")
                                    }
                                }
                            }
                        }
                        mainHandler.post { result.success(null) }
                    }
                } else {
                    result.success(null)
                }
            }
            "getProperty" -> {
                val name = call.arguments as? String ?: ""
                workerExecutor.execute {
                    val value = synchronized(lock) {
                        if (isInitialized && name.isNotEmpty()) {
                            MPVLib.getPropertyString(name) ?: ""
                        } else {
                            ""
                        }
                    }
                    mainHandler.post { result.success(value) }
                }
            }
            "getProperties" -> {
                val keys = (call.arguments as? List<*>)?.mapNotNull { it as? String } ?: emptyList()
                workerExecutor.execute {
                    val out = HashMap<String, String>(keys.size)
                    synchronized(lock) {
                        if (isInitialized) {
                            for (k in keys) {
                                out[k] = MPVLib.getPropertyString(k) ?: ""
                            }
                        }
                    }
                    mainHandler.post { result.success(out) }
                }
            }
            "getTracks" -> {
                workerExecutor.execute {
                    val snapshot = synchronized(lock) { readTracksSnapshot() }
                    mainHandler.post { result.success(snapshot) }
                }
            }
            "setAudioTrack" -> {
                val id = call.arguments as? String ?: "auto"
                workerExecutor.execute {
                    synchronized(lock) {
                        if (isInitialized) MPVLib.setPropertyString("aid", id)
                    }
                    mainHandler.post { result.success(null) }
                }
            }
            "setSubtitleTrack" -> {
                val args = call.arguments as? Map<*, *>
                val id = args?.get("id") as? String
                val uri = args?.get("uri") as? String
                val title = args?.get("title") as? String
                val lang = args?.get("language") as? String
                workerExecutor.execute {
                    synchronized(lock) {
                        if (isInitialized) {
                            if (!uri.isNullOrEmpty()) {
                                val cmd = mutableListOf("sub-add", uri, "select")
                                cmd.add(title ?: "")
                                if (!lang.isNullOrEmpty()) cmd.add(lang)
                                MPVLib.command(cmd.toTypedArray())
                            } else if (!id.isNullOrEmpty()) {
                                MPVLib.setPropertyString("sid", id)
                            }
                        }
                    }
                    mainHandler.post { result.success(null) }
                }
            }
            "command" -> {
                val cmdList = (call.arguments as? List<*>)?.map { it?.toString() ?: "" } ?: emptyList()
                workerExecutor.execute {
                    synchronized(lock) {
                        if (isInitialized && cmdList.isNotEmpty()) {
                            MPVLib.command(cmdList.toTypedArray())
                        }
                    }
                    mainHandler.post { result.success(null) }
                }
            }
            "dispose" -> {
                workerExecutor.execute {
                    destroyInternal()
                    mainHandler.post { result.success(null) }
                }
            }
            else -> result.notImplemented()
        }
    }

    // MPVLib.EventObserver callbacks (invoked on libmpv event thread)

    override fun eventProperty(property: String) {}

    override fun eventProperty(property: String, value: Long) {
        when (property) {
            "width" -> {
                lastWidth = value.toInt()
                emitEvent("size", mapOf("width" to lastWidth, "height" to lastHeight))
            }
            "height" -> {
                lastHeight = value.toInt()
                emitEvent("size", mapOf("width" to lastWidth, "height" to lastHeight))
            }
            "track-list/count" -> {
                scheduleTracksSnapshot()
            }
        }
    }

    override fun eventProperty(property: String, value: Boolean) {
        when (property) {
            "pause" -> {
                lastPause = value
                emitEvent("playing", !value)
                emitBufferingState()
            }
            "paused-for-cache" -> {
                lastPausedForCache = value
                PlaybackForegroundService.enqueueLog("[MPV] paused-for-cache=$value")
                emitBufferingState()
            }
            "core-idle" -> {
                lastCoreIdle = value
                PlaybackForegroundService.enqueueLog("[MPV] core-idle=$value")
                emitBufferingState()
            }
            "eof-reached" -> {
                if (value && !lastEofReached) {
                    emitEvent("completed", true)
                }
                lastEofReached = value
            }
        }
    }

    override fun eventProperty(property: String, value: String) {
        when (property) {
            "aid", "sid", "vid" -> {
                emitEvent("activeTrack", mapOf("key" to property, "value" to value))
            }
        }
    }

    override fun eventProperty(property: String, value: Double) {
        when (property) {
            "time-pos" -> {
                val posMs = (value * 1000.0).toLong().coerceAtLeast(0L)
                val prev = lastEmittedPosMs
                if (prev < 0L || kotlin.math.abs(posMs - prev) >= 200L || (posMs / 1000L) != (prev / 1000L)) {
                    lastEmittedPosMs = posMs
                    emitEvent("positionMs", posMs)
                }
            }
            "duration" -> {
                emitEvent("durationMs", (value * 1000.0).toLong().coerceAtLeast(0L))
            }
            "speed" -> {
                emitEvent("rate", value)
            }
        }
    }

    override fun event(eventId: Int) {
        when (eventId) {
            MPVLib.MpvEvent.MPV_EVENT_START_FILE -> {
                fileLoading = true
                lastEofReached = false
                emitBufferingState()
            }
            MPVLib.MpvEvent.MPV_EVENT_FILE_LOADED -> {
                fileLoading = false
                emitBufferingState()
                emitEvent("playing", !lastPause)
                scheduleTracksSnapshot()
            }
            MPVLib.MpvEvent.MPV_EVENT_PLAYBACK_RESTART -> {
                fileLoading = false
                PlaybackForegroundService.enqueueLog("[MPV] event: PLAYBACK_RESTART")
                if (!workerExecutor.isShutdown) {
                    runCatching {
                        workerExecutor.execute {
                            logAudioOutputRoute("PLAYBACK_RESTART")
                        }
                    }
                }
                emitBufferingState()
            }
            MPVLib.MpvEvent.MPV_EVENT_END_FILE -> {
                fileLoading = false
                lastDeviceBufferSamples = 0
                emitBufferingState()
            }
        }
    }

    override fun logMessage(prefix: String, level: Int, text: String) {
        // Forward key mpv audio/filter/sync/decoder logs to the diagnostic log file
        // so speed-switch pauses can be diagnosed with millisecond precision.
        val msg = text.trim()
        if (msg.isEmpty()) return
        if (prefix == "ao/aaudio" || prefix == "ao/audiotrack") {
            DEVICE_BUFFER_REGEX.find(msg)?.groupValues?.getOrNull(1)?.toIntOrNull()?.let { samples ->
                lastDeviceBufferSamples = samples
                PlaybackForegroundService.enqueueLog(
                    "[MPV] detected audio device buffer=$samples samples (rampThreshold=$LARGE_BUFFER_THRESHOLD_SAMPLES)"
                )
            }
        }
        val interesting = prefix == "ao/audiotrack" ||
            prefix == "ao/aaudio" ||
            prefix == "af" ||
            prefix == "ad" ||
            prefix == "vd" ||
            prefix == "vo/gpu" ||
            prefix == "scaletempo2" ||
            (prefix == "cplayer" && (
                msg.contains("AO:", ignoreCase = true) ||
                msg.contains("VO:", ignoreCase = true) ||
                msg.contains("audio", ignoreCase = true) ||
                msg.contains("speed", ignoreCase = true) ||
                msg.contains("frame", ignoreCase = true) ||
                msg.contains("desync", ignoreCase = true) ||
                msg.contains("restart", ignoreCase = true) ||
                msg.contains("pause", ignoreCase = true) ||
                msg.contains("reset", ignoreCase = true)
            )) ||
            level <= 30 // error / warn / fatal
        if (interesting) {
            PlaybackForegroundService.enqueueLog("[MPV:$prefix:$level] $msg")
        }
    }

    private fun scheduleRateProbes(gen: Long, targetRate: Double) {
        for (delayMs in longArrayOf(50L, 150L, 300L, 600L)) {
            mainHandler.postDelayed({
                if (workerExecutor.isShutdown || !isInitialized) return@postDelayed
                runCatching {
                    workerExecutor.execute {
                        val snap = synchronized(lock) {
                            if (!isInitialized) return@execute
                            captureAvSnapshotLocked()
                        }
                        PlaybackForegroundService.enqueueLog(
                            "[MPV] setRateProbe gen=$gen target=$targetRate +${delayMs}ms [$snap]"
                        )
                    }
                }
            }, delayMs)
        }
    }

    private fun fmtDoubleProp(name: String): String {
        val raw = runCatching { MPVLib.getPropertyString(name) }.getOrNull() ?: return "na"
        val v = raw.toDoubleOrNull() ?: return raw
        return String.format(Locale.US, "%.4f", v)
    }

    private fun fmtIntProp(name: String): String {
        return runCatching { MPVLib.getPropertyInt(name)?.toString() }.getOrNull() ?: "na"
    }

    private fun fmtStrProp(name: String): String {
        return runCatching { MPVLib.getPropertyString(name) }.getOrNull() ?: "na"
    }

    private fun captureAvSnapshotLocked(): String {
        val pos = fmtDoubleProp("time-pos")
        val avsync = fmtDoubleProp("avsync")
        val speed = fmtDoubleProp("speed")
        val dropVo = fmtIntProp("frame-drop-count")
        val dropDec = fmtIntProp("decoder-frame-drop-count")
        val mistimed = fmtIntProp("mistimed-frame-count")
        val fps = fmtDoubleProp("estimated-vf-fps")
        val ao = fmtStrProp("current-ao")
        val vsync = fmtStrProp("video-sync")
        val abuf = fmtStrProp("audio-buffer")
        return "pos=$pos avsync=$avsync spd=$speed dropVo=$dropVo dropDec=$dropDec mistimed=$mistimed fps=$fps ao=$ao vsync=$vsync abuf=$abuf"
    }

    private fun audioDeviceTypeName(type: Int): String = when (type) {
        AudioDeviceInfo.TYPE_BUILTIN_EARPIECE -> "EARPIECE"
        AudioDeviceInfo.TYPE_BUILTIN_SPEAKER -> "SPEAKER"
        AudioDeviceInfo.TYPE_WIRED_HEADSET -> "WIRED_HEADSET"
        AudioDeviceInfo.TYPE_WIRED_HEADPHONES -> "WIRED_HEADPHONES"
        AudioDeviceInfo.TYPE_BLUETOOTH_SCO -> "BT_SCO"
        AudioDeviceInfo.TYPE_BLUETOOTH_A2DP -> "BT_A2DP"
        AudioDeviceInfo.TYPE_HDMI -> "HDMI"
        AudioDeviceInfo.TYPE_USB_DEVICE -> "USB_DEVICE"
        AudioDeviceInfo.TYPE_USB_ACCESSORY -> "USB_ACCESSORY"
        AudioDeviceInfo.TYPE_USB_HEADSET -> "USB_HEADSET"
        AudioDeviceInfo.TYPE_BLE_HEADSET -> "BLE_HEADSET"
        AudioDeviceInfo.TYPE_BLE_SPEAKER -> "BLE_SPEAKER"
        else -> "TYPE_$type"
    }

    private fun logAudioOutputRoute(reason: String) {
        try {
            val am = appContext.getSystemService(Context.AUDIO_SERVICE) as? AudioManager ?: return
            val sysRate = am.getProperty(AudioManager.PROPERTY_OUTPUT_SAMPLE_RATE) ?: "na"
            val sysFrames = am.getProperty(AudioManager.PROPERTY_OUTPUT_FRAMES_PER_BUFFER) ?: "na"
            val devs = am.getDevices(AudioManager.GET_DEVICES_OUTPUTS).joinToString(" | ") { d ->
                val ch = d.channelCounts.joinToString("/")
                val sr = d.sampleRates.joinToString("/")
                "${audioDeviceTypeName(d.type)}(name=${d.productName},ch=[$ch],sr=[$sr])"
            }
            val syncSnap = synchronized(lock) {
                if (isInitialized) captureAvSnapshotLocked() else "uninit"
            }
            PlaybackForegroundService.enqueueLog(
                "[MPV] audioRoute($reason) sysSr=$sysRate sysFramesPerBuf=$sysFrames devs=[$devs] snap=[$syncSnap]"
            )
        } catch (e: Throwable) {
            Log.w(TAG, "logAudioOutputRoute failed: ${e.message}")
        }
    }

    fun dispose() {
        methodChannel.setMethodCallHandler(null)
        eventChannel.setStreamHandler(null)
        destroyInternal()
        workerExecutor.shutdownNow()
    }
}
