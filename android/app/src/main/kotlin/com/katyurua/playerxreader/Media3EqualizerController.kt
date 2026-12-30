package com.katyurua.playerxreader

import android.media.audiofx.Equalizer
import androidx.media3.common.C
import androidx.media3.common.util.UnstableApi

/**
 * 负责管理 Media3 播放器的系统图形均衡器 (`android.media.audiofx.Equalizer`)
 * 与参数化均衡器 (`ParametricEqAudioProcessor`) 状态与生命周期。
 */
internal class Media3EqualizerController(
    private val log: (String) -> Unit,
) {
    private var equalizer: Equalizer? = null
    private var eqEnabled: Boolean = false
    private val eqBandLevelsMb = mutableMapOf<Int, Int>()

    private var peqEnabled: Boolean = false
    private var peqPreampDb: Double = 0.0
    private var peqFilters: List<ParametricEqAudioProcessor.FilterSpec> = emptyList()
    private val peqProcessors = mutableListOf<ParametricEqAudioProcessor>()

    @androidx.annotation.OptIn(UnstableApi::class)
    fun createParametricProcessor(): ParametricEqAudioProcessor {
        val processor = ParametricEqAudioProcessor().apply {
            updateProfile(peqEnabled, peqPreampDb, peqFilters)
        }
        peqProcessors.add(processor)
        if (peqProcessors.size > 4) {
            peqProcessors.removeAt(0)
        }
        return processor
    }

    fun rebindSession(sessionId: Int) {
        releaseSystemEqualizer()
        equalizer = createEqualizerForSession(sessionId)
    }

    fun ensureBound(sessionId: Int) {
        if (equalizer == null) {
            equalizer = createEqualizerForSession(sessionId)
        }
    }

    fun releaseAll() {
        releaseSystemEqualizer()
        peqProcessors.clear()
    }

    private fun releaseSystemEqualizer() {
        val eq = equalizer ?: return
        equalizer = null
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
            log("Equalizer init failed (sessionId=$sessionId): ${e.message}")
            null
        }
    }

    fun buildEqualizerInfo(): Map<String, Any?> {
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
            log("buildEqualizerInfo failed: ${e.message}")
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

    fun setEnabled(enabled: Boolean) {
        eqEnabled = enabled
        try {
            equalizer?.enabled = eqEnabled
        } catch (e: Throwable) {
            log("setEqualizerEnabled failed: ${e.message}")
        }
    }

    fun setBandLevel(band: Int, levelMb: Int) {
        eqBandLevelsMb[band] = levelMb
        try {
            equalizer?.let { eq ->
                val range = eq.bandLevelRange
                val clamped = levelMb.coerceIn(range[0].toInt(), range[1].toInt())
                eq.setBandLevel(band.toShort(), clamped.toShort())
            }
        } catch (e: Throwable) {
            log("setEqualizerBandLevel failed: ${e.message}")
        }
    }

    fun setPreset(presetIdx: Int): Map<String, Any?> {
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
            log("setEqualizerPreset failed: ${e.message}")
        }
        return buildEqualizerInfo()
    }

    fun reset(): Map<String, Any?> {
        eqBandLevelsMb.clear()
        try {
            equalizer?.let { eq ->
                for (i in 0 until eq.numberOfBands.toInt()) {
                    eq.setBandLevel(i.toShort(), 0.toShort())
                    eqBandLevelsMb[i] = 0
                }
            }
        } catch (e: Throwable) {
            log("resetEqualizer failed: ${e.message}")
        }
        return buildEqualizerInfo()
    }

    @androidx.annotation.OptIn(UnstableApi::class)
    fun setParametricEq(
        enabled: Boolean,
        preampDb: Double,
        rawFilters: List<*>?,
    ) {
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
        log("setParametricEq: enabled=$peqEnabled preamp=${peqPreampDb}dB filters=${peqFilters.size} procs=${peqProcessors.size}")
    }

    @androidx.annotation.OptIn(UnstableApi::class)
    fun clearParametricEq() {
        peqEnabled = false
        peqPreampDb = 0.0
        peqFilters = emptyList()
        for (proc in peqProcessors) {
            proc.clearProfile()
        }
        log("clearParametricEq")
    }
}
