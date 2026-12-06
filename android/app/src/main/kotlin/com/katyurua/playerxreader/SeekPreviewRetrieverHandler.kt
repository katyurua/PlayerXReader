package com.katyurua.playerxreader

import android.graphics.Bitmap
import android.media.MediaMetadataRetriever
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import kotlin.math.max
import kotlin.math.roundToInt
import kotlin.math.roundToLong

/**
 * 基于 Android 原生 MediaMetadataRetriever (OPTION_CLOSEST_SYNC) 的硬解抽帧通道：
 * 每个 Worker 复用单个 MediaMetadataRetriever 实例，内存直出 JPEG ByteArray，零临时文件 IO。
 */
class SeekPreviewRetrieverHandler(
    messenger: BinaryMessenger,
    private val nativeSmbHandler: NativeSmbHandler? = null,
) : MethodChannel.MethodCallHandler {
    companion object {
        const val CHANNEL = "com.katyurua.playerxreader/seek_preview"
    }

    private val channel = MethodChannel(messenger, CHANNEL)
    private val mainHandler = Handler(Looper.getMainLooper())
    private val executor = Executors.newCachedThreadPool()
    private val retrievers = ConcurrentHashMap<String, MediaMetadataRetriever>()

    init {
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "initWorker" -> {
                val key = call.argument<String>("key") ?: ""
                val source = call.argument<String>("source") ?: ""
                val isLocal = call.argument<Boolean>("isLocal") ?: false
                executor.execute {
                    try {
                        retrievers.remove(key)?.release()
                        val r = MediaMetadataRetriever()
                        if (isLocal) {
                            r.setDataSource(source)
                        } else {
                            r.setDataSource(source, HashMap<String, String>())
                        }
                        retrievers[key] = r
                        mainHandler.post { result.success(true) }
                    } catch (e: Throwable) {
                        mainHandler.post { result.success(false) }
                    }
                }
            }
            "extractFrame" -> {
                val key = call.argument<String>("key") ?: ""
                val timeUs = (call.argument<Number>("timeUs"))?.toLong() ?: 0L
                val maxEdge = (call.argument<Number>("maxEdge"))?.toInt() ?: 240
                val quality = (call.argument<Number>("quality"))?.toInt() ?: 75
                executor.execute {
                    val r = retrievers[key]
                    if (r == null) {
                        mainHandler.post { result.success(null) }
                        return@execute
                    }
                    var bmp: Bitmap? = null
                    var scaled: Bitmap? = null
                    try {
                        bmp = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                            r.getScaledFrameAtTime(
                                timeUs,
                                MediaMetadataRetriever.OPTION_CLOSEST_SYNC,
                                maxEdge,
                                maxEdge
                            )
                        } else {
                            r.getFrameAtTime(timeUs, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
                        }
                        if (bmp == null) {
                            mainHandler.post { result.success(null) }
                            return@execute
                        }
                        val outBmp: Bitmap = if (max(bmp.width, bmp.height) > maxEdge + 4) {
                            val scale = maxEdge.toFloat() / max(bmp.width, bmp.height).toFloat()
                            val w = max(2, (bmp.width * scale).roundToInt())
                            val h = max(2, (bmp.height * scale).roundToInt())
                            scaled = Bitmap.createScaledBitmap(bmp, w, h, true)
                            scaled
                        } else {
                            bmp
                        }
                        val baos = ByteArrayOutputStream()
                        outBmp.compress(Bitmap.CompressFormat.JPEG, quality.coerceIn(30, 95), baos)
                        val bytes = baos.toByteArray()
                        mainHandler.post { result.success(bytes) }
                    } catch (_: Throwable) {
                        mainHandler.post { result.success(null) }
                    } finally {
                        if (scaled != null && scaled != bmp) {
                            scaled.recycle()
                        }
                        bmp?.recycle()
                    }
                }
            }
            "extractSingleFrameUnified" -> {
                val source = call.argument<String>("source") ?: ""
                val isLocal = call.argument<Boolean>("isLocal") ?: false
                val useSmbDataSource = call.argument<Boolean>("useSmbDataSource") ?: false
                val serverId = call.argument<String>("serverId") ?: ""
                val smbPath = call.argument<String>("smbPath") ?: ""
                val fileSize = (call.argument<Number>("fileSize"))?.toLong() ?: 0L
                val atMs = (call.argument<Number>("atMs"))?.toLong() ?: 0L
                val knownDurationMs = (call.argument<Number>("knownDurationMs"))?.toLong() ?: 0L
                val fastHead = call.argument<Boolean>("fastHead") ?: false
                val maxEdge = (call.argument<Number>("maxEdge"))?.toInt() ?: 320
                val quality = (call.argument<Number>("quality"))?.toInt() ?: 80

                executor.execute {
                    val r = MediaMetadataRetriever()
                    var smbDs: SmbMediaDataSource? = null
                    var bmp: Bitmap? = null
                    var scaled: Bitmap? = null
                    try {
                        var usedSmbDs = false
                        if (!isLocal &&
                            useSmbDataSource &&
                            serverId.isNotEmpty() &&
                            smbPath.isNotEmpty() &&
                            fileSize > 0L &&
                            nativeSmbHandler != null &&
                            nativeSmbHandler.isReadyFor(serverId)
                        ) {
                            smbDs = SmbMediaDataSource(nativeSmbHandler, serverId, smbPath, fileSize)
                            r.setDataSource(smbDs)
                            usedSmbDs = true
                        } else if (isLocal) {
                            r.setDataSource(source)
                        } else {
                            r.setDataSource(source, HashMap<String, String>())
                        }

                        var durMs = knownDurationMs
                        if (durMs <= 0L) {
                            val durStr = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)
                            durMs = durStr?.toLongOrNull() ?: 0L
                        }

                        val targetUs: Long = when {
                            atMs > 0L -> atMs * 1000L
                            fastHead -> 2_000_000L
                            durMs > 6000L -> (durMs * 0.5).roundToLong() * 1000L
                            else -> 3_000_000L
                        }

                        bmp = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                            r.getScaledFrameAtTime(
                                targetUs,
                                MediaMetadataRetriever.OPTION_CLOSEST_SYNC,
                                maxEdge,
                                maxEdge
                            )
                        } else {
                            r.getFrameAtTime(targetUs, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
                        }
                        if (bmp == null) {
                            mainHandler.post { result.success(null) }
                            return@execute
                        }
                        val outBmp: Bitmap = if (max(bmp.width, bmp.height) > maxEdge + 4) {
                            val scale = maxEdge.toFloat() / max(bmp.width, bmp.height).toFloat()
                            val w = max(2, (bmp.width * scale).roundToInt())
                            val h = max(2, (bmp.height * scale).roundToInt())
                            scaled = Bitmap.createScaledBitmap(bmp, w, h, true)
                            scaled
                        } else {
                            bmp
                        }
                        val baos = ByteArrayOutputStream()
                        outBmp.compress(Bitmap.CompressFormat.JPEG, quality.coerceIn(30, 95), baos)
                        val bytes = baos.toByteArray()
                        mainHandler.post {
                            result.success(
                                mapOf(
                                    "bytes" to bytes,
                                    "durationMs" to durMs,
                                    "usedSmbDs" to usedSmbDs,
                                )
                            )
                        }
                    } catch (_: Throwable) {
                        mainHandler.post { result.success(null) }
                    } finally {
                        if (scaled != null && scaled != bmp) {
                            scaled.recycle()
                        }
                        bmp?.recycle()
                        try {
                            r.release()
                        } catch (_: Throwable) {}
                        try {
                            smbDs?.close()
                        } catch (_: Throwable) {}
                    }
                }
            }
            "extractSingleFrame" -> {
                val source = call.argument<String>("source") ?: ""
                val isLocal = call.argument<Boolean>("isLocal") ?: false
                val timeUs = (call.argument<Number>("timeUs"))?.toLong() ?: 0L
                val maxEdge = (call.argument<Number>("maxEdge"))?.toInt() ?: 320
                val quality = (call.argument<Number>("quality"))?.toInt() ?: 80
                executor.execute {
                    val r = MediaMetadataRetriever()
                    var bmp: Bitmap? = null
                    var scaled: Bitmap? = null
                    try {
                        if (isLocal) {
                            r.setDataSource(source)
                        } else {
                            r.setDataSource(source, HashMap<String, String>())
                        }
                        bmp = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                            r.getScaledFrameAtTime(
                                timeUs,
                                MediaMetadataRetriever.OPTION_CLOSEST_SYNC,
                                maxEdge,
                                maxEdge
                            )
                        } else {
                            r.getFrameAtTime(timeUs, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
                        }
                        if (bmp == null) {
                            mainHandler.post { result.success(null) }
                            return@execute
                        }
                        val outBmp: Bitmap = if (max(bmp.width, bmp.height) > maxEdge + 4) {
                            val scale = maxEdge.toFloat() / max(bmp.width, bmp.height).toFloat()
                            val w = max(2, (bmp.width * scale).roundToInt())
                            val h = max(2, (bmp.height * scale).roundToInt())
                            scaled = Bitmap.createScaledBitmap(bmp, w, h, true)
                            scaled
                        } else {
                            bmp
                        }
                        val baos = ByteArrayOutputStream()
                        outBmp.compress(Bitmap.CompressFormat.JPEG, quality.coerceIn(30, 95), baos)
                        val bytes = baos.toByteArray()
                        mainHandler.post { result.success(bytes) }
                    } catch (_: Throwable) {
                        mainHandler.post { result.success(null) }
                    } finally {
                        if (scaled != null && scaled != bmp) {
                            scaled.recycle()
                        }
                        bmp?.recycle()
                        try {
                            r.release()
                        } catch (_: Throwable) {}
                    }
                }
            }
            "releasePrefix" -> {
                val prefix = call.argument<String>("prefix") ?: ""
                executor.execute {
                    val keys = retrievers.keys.filter { it.startsWith(prefix) }
                    for (k in keys) {
                        try {
                            retrievers.remove(k)?.release()
                        } catch (_: Throwable) {}
                    }
                    mainHandler.post { result.success(null) }
                }
            }
            else -> result.notImplemented()
        }
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        executor.execute {
            for (r in retrievers.values) {
                try {
                    r.release()
                } catch (_: Throwable) {}
            }
            retrievers.clear()
        }
        executor.shutdown()
    }
}
