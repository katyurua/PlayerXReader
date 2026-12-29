package com.katyurua.playerxreader

import androidx.media3.common.C
import androidx.media3.common.audio.AudioProcessor
import androidx.media3.common.audio.BaseAudioProcessor
import androidx.media3.common.util.UnstableApi
import java.nio.ByteBuffer
import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.pow
import kotlin.math.sin
import kotlin.math.sqrt

/**
 * 实时参数化 EQ 音频处理器（直接挂载在 ExoPlayer AudioSink 内）。
 *
 * 支持：
 * - EqualizerAPO ParametricEq（PK / LSC / HSC + Preamp）
 * - Wavelet GraphicEq（转换为多段对数分布 peaking 滤波器级联 + 自动 Preamp）
 *
 * 基于 RBJ Audio EQ Cookbook 双精度 Biquad（Direct Form I），
 * 通过 @Volatile 不可变配置快照实现 UI 线程热更新与音频线程无锁读取。
 */
@UnstableApi
class ParametricEqAudioProcessor : BaseAudioProcessor() {

    data class FilterSpec(
        val type: String, // "PK" | "LSC" | "HSC"
        val freqHz: Double,
        val gainDb: Double,
        val q: Double,
    )

    private class EqConfig(
        val enabled: Boolean,
        val preampLinear: Double,
        val filters: List<FilterSpec>,
    ) {
        companion object {
            val OFF = EqConfig(enabled = false, preampLinear = 1.0, filters = emptyList())
        }
    }

    private class BiquadCoeffs(
        val b0: Double,
        val b1: Double,
        val b2: Double,
        val a1: Double,
        val a2: Double,
    )

    @Volatile
    private var pendingConfig: EqConfig = EqConfig.OFF

    private var appliedConfigRef: EqConfig = EqConfig.OFF
    private var activeCoeffs: Array<BiquadCoeffs> = emptyArray()
    // [filterIndex][channelIndex]
    private var x1: Array<DoubleArray> = emptyArray()
    private var x2: Array<DoubleArray> = emptyArray()
    private var y1: Array<DoubleArray> = emptyArray()
    private var y2: Array<DoubleArray> = emptyArray()

    private var sampleRateHz: Int = 48000
    private var channelCount: Int = 2
    private var encoding: Int = C.ENCODING_INVALID

    fun updateProfile(enabled: Boolean, preampDb: Double, filters: List<FilterSpec>) {
        if (!enabled || (filters.isEmpty() && preampDb == 0.0)) {
            pendingConfig = EqConfig.OFF
            return
        }
        val clampedPreamp = preampDb.coerceIn(-24.0, 12.0)
        val linear = 10.0.pow(clampedPreamp / 20.0)
        pendingConfig = EqConfig(
            enabled = true,
            preampLinear = linear,
            filters = filters.toList(),
        )
    }

    fun clearProfile() {
        pendingConfig = EqConfig.OFF
    }

    override fun onConfigure(inputAudioFormat: AudioProcessor.AudioFormat): AudioProcessor.AudioFormat {
        val enc = inputAudioFormat.encoding
        if (enc != C.ENCODING_PCM_16BIT && enc != C.ENCODING_PCM_FLOAT) {
            encoding = C.ENCODING_INVALID
            return AudioProcessor.AudioFormat.NOT_SET
        }
        sampleRateHz = inputAudioFormat.sampleRate.coerceAtLeast(8000)
        channelCount = inputAudioFormat.channelCount.coerceAtLeast(1)
        encoding = enc
        rebuildFiltersIfNeeded(force = true)
        return inputAudioFormat
    }

    override fun onFlush() {
        clearState()
        rebuildFiltersIfNeeded(force = false)
    }

    override fun onReset() {
        appliedConfigRef = EqConfig.OFF
        activeCoeffs = emptyArray()
        x1 = emptyArray()
        x2 = emptyArray()
        y1 = emptyArray()
        y2 = emptyArray()
    }

    private fun clearState() {
        for (i in x1.indices) {
            x1[i].fill(0.0)
            x2[i].fill(0.0)
            y1[i].fill(0.0)
            y2[i].fill(0.0)
        }
    }

    private fun rebuildFiltersIfNeeded(force: Boolean) {
        val cfg = pendingConfig
        if (!force && cfg === appliedConfigRef) return
        appliedConfigRef = cfg

        if (!cfg.enabled || cfg.filters.isEmpty()) {
            activeCoeffs = emptyArray()
            x1 = emptyArray()
            x2 = emptyArray()
            y1 = emptyArray()
            y2 = emptyArray()
            return
        }

        val sr = sampleRateHz.toDouble()
        val nyquist = sr * 0.49
        val list = ArrayList<BiquadCoeffs>(cfg.filters.size)
        for (f in cfg.filters) {
            if (f.gainDb == 0.0) continue
            val fc = f.freqHz.coerceIn(10.0, nyquist)
            val q = f.q.coerceIn(0.1, 20.0)
            val gain = f.gainDb.coerceIn(-24.0, 24.0)
            list.add(computeBiquad(f.type, sr, fc, gain, q))
        }
        activeCoeffs = list.toTypedArray()
        val n = activeCoeffs.size
        val ch = channelCount
        if (x1.size != n || (n > 0 && x1[0].size != ch)) {
            x1 = Array(n) { DoubleArray(ch) }
            x2 = Array(n) { DoubleArray(ch) }
            y1 = Array(n) { DoubleArray(ch) }
            y2 = Array(n) { DoubleArray(ch) }
        }
    }

    private fun computeBiquad(
        type: String,
        sampleRate: Double,
        freqHz: Double,
        gainDb: Double,
        q: Double,
    ): BiquadCoeffs {
        val a = 10.0.pow(gainDb / 40.0)
        val omega = 2.0 * PI * freqHz / sampleRate
        val sn = sin(omega)
        val cs = cos(omega)
        val alpha = sn / (2.0 * q)

        val b0: Double
        val b1: Double
        val b2: Double
        val a0: Double
        val a1: Double
        val a2: Double

        when (type.uppercase()) {
            "LSC", "LS" -> {
                val twoSqrtAAlpha = 2.0 * sqrt(a) * alpha
                b0 = a * ((a + 1.0) - (a - 1.0) * cs + twoSqrtAAlpha)
                b1 = 2.0 * a * ((a - 1.0) - (a + 1.0) * cs)
                b2 = a * ((a + 1.0) - (a - 1.0) * cs - twoSqrtAAlpha)
                a0 = (a + 1.0) + (a - 1.0) * cs + twoSqrtAAlpha
                a1 = -2.0 * ((a - 1.0) + (a + 1.0) * cs)
                a2 = (a + 1.0) + (a - 1.0) * cs - twoSqrtAAlpha
            }

            "HSC", "HS" -> {
                val twoSqrtAAlpha = 2.0 * sqrt(a) * alpha
                b0 = a * ((a + 1.0) + (a - 1.0) * cs + twoSqrtAAlpha)
                b1 = -2.0 * a * ((a - 1.0) + (a + 1.0) * cs)
                b2 = a * ((a + 1.0) + (a - 1.0) * cs - twoSqrtAAlpha)
                a0 = (a + 1.0) - (a - 1.0) * cs + twoSqrtAAlpha
                a1 = 2.0 * ((a - 1.0) - (a + 1.0) * cs)
                a2 = (a + 1.0) - (a - 1.0) * cs - twoSqrtAAlpha
            }

            else -> { // PK (Peaking)
                b0 = 1.0 + alpha * a
                b1 = -2.0 * cs
                b2 = 1.0 - alpha * a
                a0 = 1.0 + alpha / a
                a1 = -2.0 * cs
                a2 = 1.0 - alpha / a
            }
        }

        val invA0 = 1.0 / a0
        return BiquadCoeffs(
            b0 = b0 * invA0,
            b1 = b1 * invA0,
            b2 = b2 * invA0,
            a1 = a1 * invA0,
            a2 = a2 * invA0,
        )
    }

    override fun queueInput(inputBuffer: ByteBuffer) {
        val remaining = inputBuffer.remaining()
        if (remaining == 0) return

        rebuildFiltersIfNeeded(force = false)
        val cfg = appliedConfigRef

        if (!cfg.enabled || (activeCoeffs.isEmpty() && cfg.preampLinear == 1.0)) {
            val out = replaceOutputBuffer(remaining)
            out.put(inputBuffer)
            out.flip()
            return
        }

        val out = replaceOutputBuffer(remaining)
        val ch = channelCount
        val preamp = cfg.preampLinear
        val coeffs = activeCoeffs
        val filterCount = coeffs.size

        if (encoding == C.ENCODING_PCM_16BIT) {
            val frameCount = remaining / (2 * ch)
            for (f in 0 until frameCount) {
                for (c in 0 until ch) {
                    var s = inputBuffer.short.toDouble() / 32768.0 * preamp
                    for (i in 0 until filterCount) {
                        val k = coeffs[i]
                        val y = k.b0 * s + k.b1 * x1[i][c] + k.b2 * x2[i][c] -
                            k.a1 * y1[i][c] - k.a2 * y2[i][c]
                        x2[i][c] = x1[i][c]
                        x1[i][c] = s
                        y2[i][c] = y1[i][c]
                        y1[i][c] = y
                        s = y
                    }
                    val v = (s * 32767.0).coerceIn(-32768.0, 32767.0).toInt().toShort()
                    out.putShort(v)
                }
            }
        } else if (encoding == C.ENCODING_PCM_FLOAT) {
            val frameCount = remaining / (4 * ch)
            for (f in 0 until frameCount) {
                for (c in 0 until ch) {
                    var s = inputBuffer.float.toDouble() * preamp
                    for (i in 0 until filterCount) {
                        val k = coeffs[i]
                        val y = k.b0 * s + k.b1 * x1[i][c] + k.b2 * x2[i][c] -
                            k.a1 * y1[i][c] - k.a2 * y2[i][c]
                        x2[i][c] = x1[i][c]
                        x1[i][c] = s
                        y2[i][c] = y1[i][c]
                        y1[i][c] = y
                        s = y
                    }
                    out.putFloat(s.coerceIn(-1.0, 1.0).toFloat())
                }
            }
        } else {
            out.put(inputBuffer)
        }
        out.flip()
    }
}
