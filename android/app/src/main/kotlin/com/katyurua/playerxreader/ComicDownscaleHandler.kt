package com.katyurua.playerxreader

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.ImageDecoder
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.util.concurrent.Executors
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * Android 原生漫画 Downscale 处理器：
 * 1) 先以 inJustDecodeBounds 极速读取宽高，未超过目标短边直接跳过（零像素解码）；
 * 2) 超限图片利用 ImageDecoder / inSampleSize + Skia 硬件指令加速解码缩放；
 * 3) 通过 libjpeg-turbo / libpng 原生压缩返回字节。
 */
class ComicDownscaleHandler(messenger: BinaryMessenger) : MethodChannel.MethodCallHandler {
    companion object {
        private const val CHANNEL = "com.katyurua.playerxreader/comic_downscale"
    }

    private val channel = MethodChannel(messenger, CHANNEL)
    private val mainHandler = Handler(Looper.getMainLooper())
    private val executor = Executors.newFixedThreadPool(4)

    init {
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method != "downscaleBytes") {
            result.notImplemented()
            return
        }
        val bytes = call.argument<ByteArray>("bytes")
        val targetShortEdge = call.argument<Int>("targetShortEdge") ?: 1080
        val nearest = call.argument<Boolean>("nearest") ?: false
        val format = call.argument<String>("format") ?: "jpeg"
        val quality = (call.argument<Int>("quality") ?: 70).coerceIn(30, 100)

        if (bytes == null || bytes.isEmpty()) {
            mainHandler.post {
                result.success(mapOf("downscaled" to false, "srcW" to 0, "srcH" to 0, "dstW" to 0, "dstH" to 0))
            }
            return
        }

        executor.execute {
            try {
                val resMap = processBytes(bytes, targetShortEdge, nearest, format, quality)
                mainHandler.post { result.success(resMap) }
            } catch (e: Throwable) {
                mainHandler.post {
                    result.error("NATIVE_DOWNSCALE_ERR", e.message ?: "unknown", null)
                }
            }
        }
    }

    private fun processBytes(
        bytes: ByteArray,
        targetShortEdge: Int,
        nearest: Boolean,
        format: String,
        quality: Int,
    ): Map<String, Any> {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
        val srcW = bounds.outWidth
        val srcH = bounds.outHeight
        if (srcW <= 0 || srcH <= 0) {
            throw IllegalStateException("BitmapFactory failed to read bounds")
        }

        val shortEdge = min(srcW, srcH)
        if (shortEdge <= targetShortEdge) {
            return mapOf(
                "downscaled" to false,
                "srcW" to srcW,
                "srcH" to srcH,
                "dstW" to srcW,
                "dstH" to srcH,
            )
        }

        val scale = targetShortEdge.toDouble() / shortEdge.toDouble()
        val dstW = max(1, (srcW * scale).roundToInt())
        val dstH = max(1, (srcH * scale).roundToInt())

        var scaled: Bitmap? = null
        if (!nearest && Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            try {
                val source = ImageDecoder.createSource(ByteBuffer.wrap(bytes))
                scaled = ImageDecoder.decodeBitmap(source) { decoder, _, _ ->
                    decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
                    decoder.setTargetSize(dstW, dstH)
                }
            } catch (_: Throwable) {
                scaled = null
            }
        }

        if (scaled == null) {
            var sample = 1
            while ((srcW / (sample * 2)) >= dstW && (srcH / (sample * 2)) >= dstH) {
                sample *= 2
            }
            val opts = BitmapFactory.Options().apply {
                inSampleSize = sample
                inPreferredConfig = Bitmap.Config.ARGB_8888
            }
            val decoded = BitmapFactory.decodeByteArray(bytes, 0, bytes.size, opts)
                ?: throw IllegalStateException("BitmapFactory decode failed")
            scaled = if (decoded.width == dstW && decoded.height == dstH) {
                decoded
            } else {
                val tmp = Bitmap.createScaledBitmap(decoded, dstW, dstH, !nearest)
                if (tmp != decoded) decoded.recycle()
                tmp
            }
        }

        val usePng = when (format) {
            "png" -> true
            "jpeg" -> false
            else -> scaled.hasAlpha() && bounds.outMimeType != "image/jpeg"
        }

        val out = ByteArrayOutputStream(max(4096, bytes.size / 4))
        val compressFmt = if (usePng) Bitmap.CompressFormat.PNG else Bitmap.CompressFormat.JPEG
        val ok = scaled.compress(compressFmt, quality, out)
        scaled.recycle()
        if (!ok) {
            throw IllegalStateException("Bitmap.compress failed")
        }

        return mapOf(
            "bytes" to out.toByteArray(),
            "downscaled" to true,
            "srcW" to srcW,
            "srcH" to srcH,
            "dstW" to dstW,
            "dstH" to dstH,
        )
    }
}
