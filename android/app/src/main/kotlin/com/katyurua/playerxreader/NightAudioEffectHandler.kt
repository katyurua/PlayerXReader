package com.katyurua.playerxreader

import android.media.audiofx.DynamicsProcessing
import android.os.Build
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * 基于 Android 原生 DynamicsProcessing (API 28+) 的视频夜间声音模式处理器。
 *
 * 由于 media_kit 的精简 libmpv-android-video-build 未编入任何 libavfilter 音频滤镜，
 * 这里直接在系统 AudioFlinger 输出混音会话 (sessionId=0) 上挂载单段全频段压缩器(MBC) + 限幅器(Limiter)，
 * 仅在视频播放器开启夜间模式时激活，退出或关闭时立即释放。
 */
class NightAudioEffectHandler(messenger: BinaryMessenger) : MethodChannel.MethodCallHandler {
    private val channel = MethodChannel(messenger, CHANNEL)
    private var effect: DynamicsProcessing? = null
    private var currentMode: String = "off"

    init {
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "setMode" -> {
                val mode = (call.argument<String>("mode") ?: "off").lowercase()
                result.success(applyMode(mode))
            }
            "getStatus" -> {
                result.success(buildStatus(null))
            }
            "release" -> {
                releaseEffect()
                result.success(buildStatus(null))
            }
            else -> result.notImplemented()
        }
    }

    private fun applyMode(mode: String): Map<String, Any?> {
        if (mode == "off") {
            releaseEffect()
            return buildStatus(null)
        }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) {
            currentMode = "off"
            return buildStatus("Android API ${Build.VERSION.SDK_INT} < 28, DynamicsProcessing unsupported")
        }

        val params = when (mode) {
            "mild" -> Preset(
                thresholdDb = -18f,
                ratio = 3f,
                attackMs = 15f,
                releaseMs = 250f,
                kneeDb = 6f,
                postGainDb = 2f,
                limiterThresholdDb = -1f,
                limiterRatio = 6f,
                limiterAttackMs = 2f,
                limiterReleaseMs = 80f,
            )
            "strong" -> Preset(
                thresholdDb = -24f,
                ratio = 6f,
                attackMs = 5f,
                releaseMs = 200f,
                kneeDb = 4f,
                postGainDb = 5f,
                limiterThresholdDb = -2f,
                limiterRatio = 10f,
                limiterAttackMs = 1f,
                limiterReleaseMs = 60f,
            )
            "test" -> Preset(
                thresholdDb = -40f,
                ratio = 20f,
                attackMs = 1f,
                releaseMs = 50f,
                kneeDb = 1f,
                postGainDb = 15f,
                limiterThresholdDb = -3f,
                limiterRatio = 20f,
                limiterAttackMs = 1f,
                limiterReleaseMs = 40f,
            )
            else -> {
                releaseEffect()
                return buildStatus("Unknown mode: $mode")
            }
        }

        return try {
            val dp = ensureEffect()
            val band = DynamicsProcessing.MbcBand(
                true,
                20000f,
                params.attackMs,
                params.releaseMs,
                params.ratio,
                params.thresholdDb,
                params.kneeDb,
                -90f,
                1f,
                0f,
                params.postGainDb,
            )
            dp.setMbcBandAllChannelsTo(0, band)

            val limiter = DynamicsProcessing.Limiter(
                true,
                true,
                0,
                params.limiterAttackMs,
                params.limiterReleaseMs,
                params.limiterRatio,
                params.limiterThresholdDb,
                0f,
            )
            dp.setLimiterAllChannelsTo(limiter)
            dp.enabled = true
            currentMode = mode
            Log.i(TAG, "Applied night audio mode=$mode enabled=${dp.enabled} hasControl=${dp.hasControl()}")
            buildStatus(null)
        } catch (e: Throwable) {
            Log.e(TAG, "Failed to apply night audio mode=$mode", e)
            releaseEffect()
            buildStatus(e.message ?: e.javaClass.simpleName)
        }
    }

    private fun ensureEffect(): DynamicsProcessing {
        val existing = effect
        if (existing != null) return existing
        val config = DynamicsProcessing.Config.Builder(
            DynamicsProcessing.VARIANT_FAVOR_TIME_RESOLUTION,
            2,
            false, 0,
            true, 1,
            false, 0,
            true,
        ).build()
        val dp = DynamicsProcessing(0, 0, config)
        effect = dp
        return dp
    }

    private fun releaseEffect() {
        val existing = effect
        if (existing != null) {
            try {
                existing.enabled = false
            } catch (_: Throwable) {
            }
            try {
                existing.release()
            } catch (_: Throwable) {
            }
            effect = null
            Log.i(TAG, "Released DynamicsProcessing")
        }
        currentMode = "off"
    }

    private fun buildStatus(error: String?): Map<String, Any?> {
        val supported = Build.VERSION.SDK_INT >= Build.VERSION_CODES.P
        val dp = effect
        val active = try {
            dp != null && dp.enabled
        } catch (_: Throwable) {
            false
        }
        val hasControl = try {
            dp?.hasControl() ?: false
        } catch (_: Throwable) {
            false
        }
        return mapOf(
            "supported" to supported,
            "sdkInt" to Build.VERSION.SDK_INT,
            "mode" to currentMode,
            "active" to active,
            "hasControl" to hasControl,
            "error" to error,
        )
    }

    fun dispose() {
        releaseEffect()
        channel.setMethodCallHandler(null)
    }

    private data class Preset(
        val thresholdDb: Float,
        val ratio: Float,
        val attackMs: Float,
        val releaseMs: Float,
        val kneeDb: Float,
        val postGainDb: Float,
        val limiterThresholdDb: Float,
        val limiterRatio: Float,
        val limiterAttackMs: Float,
        val limiterReleaseMs: Float,
    )

    companion object {
        const val CHANNEL = "com.katyurua.playerxreader/night_audio"
        private const val TAG = "NightAudioEffect"
    }
}
