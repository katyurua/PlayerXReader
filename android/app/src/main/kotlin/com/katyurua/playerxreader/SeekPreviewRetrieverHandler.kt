package com.katyurua.playerxreader

import android.graphics.Bitmap
import android.media.MediaMetadataRetriever
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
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
 * 基于 Android 原生 MediaMetadataRetriever 的抽帧通道：
 * 普通视频缩略图使用 OPTION_CLOSEST 尽量贴近指定时间；拖动预览仍使用 Sync 帧。
 * 内存直出 JPEG ByteArray，零临时文件 IO。
 */
class SeekPreviewRetrieverHandler(
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler {
    companion object {
        const val CHANNEL = "com.katyurua.playerxreader/seek_preview"
        private const val TAG = "PXR_SeekPreview"
    }

    private val channel = MethodChannel(messenger, CHANNEL)
    private val mainHandler = Handler(Looper.getMainLooper())
    private val executor = Executors.newCachedThreadPool()
    private val retrievers = ConcurrentHashMap<String, MediaMetadataRetriever>()

    private fun encodeFrameJpeg(bitmap: Bitmap, maxEdge: Int, quality: Int): ByteArray {
        var scaledBitmap: Bitmap? = null
        try {
            val outputBitmap = if (max(bitmap.width, bitmap.height) > maxEdge + 4) {
                val scale = maxEdge.toFloat() / max(bitmap.width, bitmap.height).toFloat()
                val width = max(2, (bitmap.width * scale).roundToInt())
                val height = max(2, (bitmap.height * scale).roundToInt())
                Bitmap.createScaledBitmap(bitmap, width, height, true).also {
                    scaledBitmap = it
                }
            } else {
                bitmap
            }
            val output = ByteArrayOutputStream()
            outputBitmap.compress(
                Bitmap.CompressFormat.JPEG,
                quality.coerceIn(30, 95),
                output,
            )
            return output.toByteArray()
        } finally {
            scaledBitmap?.takeIf { it !== bitmap }?.recycle()
        }
    }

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
                    try {
                        val frameBitmap = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                            r.getScaledFrameAtTime(
                                timeUs,
                                MediaMetadataRetriever.OPTION_CLOSEST_SYNC,
                                maxEdge,
                                maxEdge
                            )
                        } else {
                            r.getFrameAtTime(timeUs, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
                        }
                        bmp = frameBitmap
                        if (frameBitmap == null) {
                            mainHandler.post { result.success(null) }
                            return@execute
                        }
                        val bytes = encodeFrameJpeg(frameBitmap, maxEdge, quality)
                        mainHandler.post { result.success(bytes) }
                    } catch (_: Throwable) {
                        mainHandler.post { result.success(null) }
                    } finally {
                        bmp?.recycle()
                    }
                }
            }
            "extractSingleFrameUnified" -> {
                val source = call.argument<String>("source") ?: ""
                val isLocal = call.argument<Boolean>("isLocal") ?: false
                val atMs = (call.argument<Number>("atMs"))?.toLong() ?: 0L
                val knownDurationMs = (call.argument<Number>("knownDurationMs"))?.toLong() ?: 0L
                val fastHead = call.argument<Boolean>("fastHead") ?: false
                val maxEdge = (call.argument<Number>("maxEdge"))?.toInt() ?: 320
                val quality = (call.argument<Number>("quality"))?.toInt() ?: 80

                executor.execute {
                    val r = MediaMetadataRetriever()
                    var bmp: Bitmap? = null
                    try {
                        if (isLocal) {
                            r.setDataSource(source)
                        } else {
                            r.setDataSource(source, HashMap<String, String>())
                        }

                        // Prefer duration read from the current media source;
                        // the persisted playback-history duration may belong to
                        // an older/replaced file at the same path.
                        val metadataDurationMs = r
                            .extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)
                            ?.toLongOrNull() ?: 0L
                        val durMs = if (metadataDurationMs > 0L) {
                            metadataDurationMs
                        } else {
                            knownDurationMs
                        }

                        val targetUs: Long = when {
                            atMs > 0L -> atMs * 1000L
                            fastHead -> 2_000_000L
                            durMs > 0L -> (durMs * 0.5).roundToLong() * 1000L
                            else -> 3_000_000L
                        }

                        // A midpoint thumbnail should represent the requested
                        // time, not merely the nearest sync sample. OPTION_CLOSEST
                        // may decode a non-keyframe but avoids returning a very
                        // early keyframe for long-GOP or poorly indexed files.
                        val frameOption = MediaMetadataRetriever.OPTION_CLOSEST

                        val frameBitmap = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                            r.getScaledFrameAtTime(
                                targetUs,
                                frameOption,
                                maxEdge,
                                maxEdge
                            )
                        } else {
                            r.getFrameAtTime(targetUs, frameOption)
                        }
                        bmp = frameBitmap
                        if (frameBitmap == null) {
                            Log.w(TAG, "extractSingleFrame returned null source=$source targetUs=$targetUs durationMs=$durMs")
                            mainHandler.post { result.success(null) }
                            return@execute
                        }
                        val bytes = encodeFrameJpeg(frameBitmap, maxEdge, quality)
                        Log.d(
                            TAG,
                            "extractSingleFrame OK source=${if (isLocal) "local" else "http"} " +
                                "atMs=$atMs durationMs=$durMs targetMs=${targetUs / 1000L} " +
                                "fastHead=$fastHead size=${frameBitmap.width}x${frameBitmap.height} bytes=${bytes.size}"
                        )
                        mainHandler.post {
                            result.success(
                                mapOf(
                                    "bytes" to bytes,
                                    "durationMs" to durMs,
                                )
                            )
                        }
                    } catch (t: Throwable) {
                        Log.w(TAG, "extractSingleFrame failed source=$source atMs=$atMs knownDurationMs=$knownDurationMs: ${t.message}", t)
                        mainHandler.post { result.success(null) }
                    } finally {
                        bmp?.recycle()
                        try {
                            r.release()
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
                    try {
                        if (isLocal) {
                            r.setDataSource(source)
                        } else {
                            r.setDataSource(source, HashMap<String, String>())
                        }
                        val frameBitmap = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                            r.getScaledFrameAtTime(
                                timeUs,
                                MediaMetadataRetriever.OPTION_CLOSEST_SYNC,
                                maxEdge,
                                maxEdge
                            )
                        } else {
                            r.getFrameAtTime(timeUs, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
                        }
                        bmp = frameBitmap
                        if (frameBitmap == null) {
                            mainHandler.post { result.success(null) }
                            return@execute
                        }
                        val bytes = encodeFrameJpeg(frameBitmap, maxEdge, quality)
                        mainHandler.post { result.success(bytes) }
                    } catch (_: Throwable) {
                        mainHandler.post { result.success(null) }
                    } finally {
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
