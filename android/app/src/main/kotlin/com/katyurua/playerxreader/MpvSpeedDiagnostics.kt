package com.katyurua.playerxreader

import android.content.Context
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.os.Handler
import android.util.Log
import `is`.xyz.mpv.MPVLib
import java.util.Locale
import java.util.concurrent.ExecutorService
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.abs

/**
 * Adaptive bidirectional speed ramping and A/V sync diagnostics for [MpvPlayerHandler].
 *
 * When a large audio device buffer (>= [LARGE_BUFFER_THRESHOLD_SAMPLES], e.g. Bluetooth A2DP)
 * is detected, speed transitions ramp smoothly inside the native layer without extra Dart IPC
 * round-trips: short ramp-up (~90ms) when accelerating, and ~400ms ramp-down when decelerating
 * to avoid A/V desync frame-drop cliffs against the buffered high-speed audio.
 */
internal class MpvSpeedDiagnostics(
    private val appContext: Context,
    private val mainHandler: Handler,
    private val workerExecutor: ExecutorService,
    private val lock: Any,
    private val isInitializedProvider: () -> Boolean,
) {
    companion object {
        private const val TAG = "MpvSpeedDiagnostics"
        const val LARGE_BUFFER_THRESHOLD_SAMPLES = 4800 // ~100ms @ 48kHz
        private const val RAMP_MIN_DELTA = 0.45
        private const val ACCEL_STEP_INTERVAL_MS = 45L
        private const val DECEL_STEP_INTERVAL_MS = 50L
        private val ACCEL_RATIOS = doubleArrayOf(0.35, 0.70, 1.0)
        // 9 steps x 50ms -> 400ms total span (matched closely to ~481ms BT_A2DP buffer)
        private val DECEL_RATIOS = doubleArrayOf(0.16, 0.32, 0.48, 0.62, 0.74, 0.84, 0.92, 0.97, 1.0)
        private val PROBE_DELAYS_MS = longArrayOf(50L, 150L, 300L, 600L)
        private val DEVICE_BUFFER_REGEX = Regex("""device buffer:\s*(\d+)\s*samples""", RegexOption.IGNORE_CASE)
    }

    private val speedProbeGen = AtomicLong(0L)

    @Volatile
    private var lastDeviceBufferSamples: Int = 0

    @Volatile
    private var lastAppliedSpeed: Double = 1.0

    fun resetDeviceBuffer() {
        lastDeviceBufferSamples = 0
    }

    fun onAoLogMessage(prefix: String, msg: String) {
        if (prefix != "ao/aaudio" && prefix != "ao/audiotrack") return
        DEVICE_BUFFER_REGEX.find(msg)?.groupValues?.getOrNull(1)?.toIntOrNull()?.let { samples ->
            lastDeviceBufferSamples = samples
            PlaybackForegroundService.enqueueLog(
                "[MPV] detected audio device buffer=$samples samples (rampThreshold=$LARGE_BUFFER_THRESHOLD_SAMPLES)"
            )
        }
    }

    fun applyRate(rate: Double, enqMs: Long, onComplete: () -> Unit) {
        val gen = speedProbeGen.incrementAndGet()
        workerExecutor.execute {
            val startMs = System.currentTimeMillis()
            var beforeSnap = "uninit"
            var afterSnap = "uninit"
            var devBufSamples = lastDeviceBufferSamples
            var useRamp = false
            var stepIntervalMs = ACCEL_STEP_INTERVAL_MS
            var steps = doubleArrayOf(rate)

            synchronized(lock) {
                if (isInitializedProvider()) {
                    beforeSnap = captureAvSnapshotLocked()
                    var fromSpeed = lastAppliedSpeed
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
                            stepIntervalMs = ACCEL_STEP_INTERVAL_MS
                            ACCEL_RATIOS
                        } else {
                            stepIntervalMs = DECEL_STEP_INTERVAL_MS
                            DECEL_RATIOS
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
            mainHandler.post(onComplete)

            val mode = if (useRamp) {
                "ramp(step=${stepIntervalMs}ms:${steps.joinToString("->")})"
            } else {
                "direct"
            }
            PlaybackForegroundService.enqueueLog(
                "[MPV] setRate($rate) gen=$gen mode=$mode devBuf=$devBufSamples queue=${startMs - enqMs}ms native=${endMs - startMs}ms before=[$beforeSnap] after=[$afterSnap]"
            )

            if (useRamp && steps.size > 1) {
                for (i in 1 until steps.size) {
                    val stepRate = steps[i]
                    val stepDelayMs = i * stepIntervalMs
                    val isFinal = (i == steps.lastIndex)
                    mainHandler.postDelayed({
                        if (speedProbeGen.get() != gen || workerExecutor.isShutdown || !isInitializedProvider()) {
                            return@postDelayed
                        }
                        runCatching {
                            workerExecutor.execute {
                                if (speedProbeGen.get() != gen) return@execute
                                var stepSnap = "uninit"
                                synchronized(lock) {
                                    if (!isInitializedProvider()) return@execute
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

    fun scheduleAudioRouteLog(reason: String) {
        if (workerExecutor.isShutdown) return
        runCatching {
            workerExecutor.execute {
                logAudioOutputRoute(reason)
            }
        }
    }

    private fun scheduleRateProbes(gen: Long, targetRate: Double) {
        for (delayMs in PROBE_DELAYS_MS) {
            mainHandler.postDelayed({
                if (workerExecutor.isShutdown || !isInitializedProvider()) return@postDelayed
                runCatching {
                    workerExecutor.execute {
                        val snap = synchronized(lock) {
                            if (!isInitializedProvider()) return@execute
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
                if (isInitializedProvider()) captureAvSnapshotLocked() else "uninit"
            }
            PlaybackForegroundService.enqueueLog(
                "[MPV] audioRoute($reason) sysSr=$sysRate sysFramesPerBuf=$sysFrames devs=[$devs] snap=[$syncSnap]"
            )
        } catch (e: Throwable) {
            Log.w(TAG, "logAudioOutputRoute failed: ${e.message}")
        }
    }
}
