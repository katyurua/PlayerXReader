package com.katyurua.playerxreader

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.ImageDecoder
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream
import java.nio.ByteBuffer
import java.nio.charset.Charset
import java.nio.charset.CodingErrorAction
import java.util.concurrent.Executors
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * 音乐缓存原生辅助通道：
 * 1. compressCoverToWebp60: 原生解码并按短边等比缩放至 1080p，输出 WebP 有损质量 60。
 * 2. decodeCueBytes: 自动检测 BOM / UTF-8 / GB18030 / Shift_JIS / Windows-1252 解码 CUE 文本。
 */
internal class MusicCacheNativeHandler(messenger: BinaryMessenger) {
    companion object {
        private const val TAG = "MusicCacheNative"
        private const val CHANNEL = "com.katyurua.playerxreader/music_cache_native"
    }

    private val channel = MethodChannel(messenger, CHANNEL)
    private val mainHandler = Handler(Looper.getMainLooper())
    private val executor = Executors.newFixedThreadPool(max(2, min(4, Runtime.getRuntime().availableProcessors())))

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "compressCoverToWebp60" -> {
                    val args = call.arguments as? Map<*, *>
                    val inputPath = args?.get("inputPath") as? String
                    val outputPath = args?.get("outputPath") as? String
                    val maxShortEdge = (args?.get("maxShortEdge") as? Number)?.toInt() ?: 1080
                    val quality = (args?.get("quality") as? Number)?.toInt() ?: 60
                    if (inputPath.isNullOrEmpty() || outputPath.isNullOrEmpty()) {
                        result.success(mapOf("ok" to false, "error" to "invalid_args"))
                        return@setMethodCallHandler
                    }
                    executor.execute {
                        val res = compressCover(inputPath, outputPath, maxShortEdge, quality)
                        mainHandler.post { result.success(res) }
                    }
                }
                "decodeCueBytes" -> {
                    val args = call.arguments as? Map<*, *>
                    val bytes = args?.get("bytes") as? ByteArray
                    if (bytes == null) {
                        result.success(mapOf("ok" to false, "error" to "invalid_bytes"))
                        return@setMethodCallHandler
                    }
                    executor.execute {
                        val res = decodeCueBytes(bytes)
                        mainHandler.post { result.success(res) }
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun compressCover(
        inputPath: String,
        outputPath: String,
        maxShortEdge: Int,
        quality: Int,
    ): Map<String, Any?> {
        val inFile = File(inputPath)
        if (!inFile.exists() || inFile.length() <= 0L) {
            return mapOf("ok" to false, "error" to "input_missing")
        }
        val target = maxShortEdge.coerceIn(256, 2160)
        val q = quality.coerceIn(30, 95)

        var bmp: Bitmap? = null
        val tmpOut = File("$outputPath.tmp")
        try {
            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeFile(inputPath, bounds)
            val srcW = bounds.outWidth
            val srcH = bounds.outHeight
            if (srcW <= 0 || srcH <= 0) {
                return mapOf("ok" to false, "error" to "invalid_image_bounds")
            }

            val shortEdge = min(srcW, srcH)
            val scale = if (shortEdge > target) target.toDouble() / shortEdge.toDouble() else 1.0
            val dstW = max(1, (srcW * scale).roundToInt())
            val dstH = max(1, (srcH * scale).roundToInt())

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                try {
                    val src = ImageDecoder.createSource(inFile)
                    bmp = ImageDecoder.decodeBitmap(src) { decoder, _, _ ->
                        decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
                        if (dstW != srcW || dstH != srcH) {
                            decoder.setTargetSize(dstW, dstH)
                        }
                    }
                } catch (t: Throwable) {
                    Log.w(TAG, "ImageDecoder failed for $inputPath: ${t.message}")
                    bmp = null
                }
            }

            if (bmp == null) {
                var sample = 1
                while ((srcW / (sample * 2)) >= dstW && (srcH / (sample * 2)) >= dstH) {
                    sample *= 2
                }
                val opts = BitmapFactory.Options().apply {
                    inSampleSize = sample
                    inPreferredConfig = Bitmap.Config.ARGB_8888
                }
                val decoded = BitmapFactory.decodeFile(inputPath, opts)
                    ?: return mapOf("ok" to false, "error" to "decode_failed")
                bmp = if (decoded.width == dstW && decoded.height == dstH) {
                    decoded
                } else {
                    val scaled = Bitmap.createScaledBitmap(decoded, dstW, dstH, true)
                    if (scaled != decoded) decoded.recycle()
                    scaled
                }
            }

            val outFile = File(outputPath)
            outFile.parentFile?.mkdirs()
            val format = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                Bitmap.CompressFormat.WEBP_LOSSY
            } else {
                @Suppress("DEPRECATION")
                Bitmap.CompressFormat.WEBP
            }
            var ok = false
            FileOutputStream(tmpOut).use { fos ->
                ok = bmp.compress(format, q, fos)
                fos.flush()
            }
            if (!ok || !tmpOut.exists() || tmpOut.length() <= 0L) {
                tmpOut.delete()
                return mapOf("ok" to false, "error" to "webp_encode_failed")
            }
            if (outFile.exists()) outFile.delete()
            if (!tmpOut.renameTo(outFile)) {
                tmpOut.copyTo(outFile, overwrite = true)
                tmpOut.delete()
            }
            Log.i(TAG, "cover compressed: ${srcW}x${srcH} (${inFile.length()}B) -> ${dstW}x${dstH} (${outFile.length()}B) webp q=$q")
            return mapOf(
                "ok" to true,
                "srcWidth" to srcW,
                "srcHeight" to srcH,
                "dstWidth" to dstW,
                "dstHeight" to dstH,
                "sizeBytes" to outFile.length(),
            )
        } catch (t: Throwable) {
            tmpOut.delete()
            Log.e(TAG, "compressCover error: ${t.message}", t)
            return mapOf("ok" to false, "error" to (t.message ?: "unknown"))
        } finally {
            bmp?.recycle()
        }
    }

    private fun decodeCueBytes(bytes: ByteArray): Map<String, Any?> {
        if (bytes.isEmpty()) return mapOf("ok" to true, "text" to "", "charset" to "UTF-8")

        // 1. BOM detection
        if (bytes.size >= 3 &&
            bytes[0] == 0xEF.toByte() &&
            bytes[1] == 0xBB.toByte() &&
            bytes[2] == 0xBF.toByte()
        ) {
            return mapOf(
                "ok" to true,
                "text" to String(bytes, 3, bytes.size - 3, Charsets.UTF_8),
                "charset" to "UTF-8-BOM",
            )
        }
        if (bytes.size >= 2 &&
            bytes[0] == 0xFF.toByte() &&
            bytes[1] == 0xFE.toByte()
        ) {
            return mapOf(
                "ok" to true,
                "text" to String(bytes, 2, bytes.size - 2, Charsets.UTF_16LE),
                "charset" to "UTF-16LE",
            )
        }
        if (bytes.size >= 2 &&
            bytes[0] == 0xFE.toByte() &&
            bytes[1] == 0xFF.toByte()
        ) {
            return mapOf(
                "ok" to true,
                "text" to String(bytes, 2, bytes.size - 2, Charsets.UTF_16BE),
                "charset" to "UTF-16BE",
            )
        }

        // 2. Strict UTF-8 check
        try {
            val dec = Charsets.UTF_8.newDecoder()
                .onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT)
            val text = dec.decode(ByteBuffer.wrap(bytes)).toString()
            return mapOf("ok" to true, "text" to text, "charset" to "UTF-8")
        } catch (_: Throwable) {
            // Fall through to legacy CJK encodings
        }

        // 3. Score GB18030 vs Shift_JIS vs EUC-KR vs Big5
        val candidates = listOf("GB18030", "Shift_JIS", "Big5", "EUC-KR", "windows-1252")
        var bestCharset = "UTF-8"
        var bestText = String(bytes, Charsets.UTF_8)
        var bestScore = Int.MIN_VALUE

        for (name in candidates) {
            try {
                val cs = Charset.forName(name)
                val dec = cs.newDecoder()
                    .onMalformedInput(CodingErrorAction.REPORT)
                    .onUnmappableCharacter(CodingErrorAction.REPORT)
                val decoded = dec.decode(ByteBuffer.wrap(bytes)).toString()
                val score = scoreDecodedCue(decoded, name)
                if (score > bestScore) {
                    bestScore = score
                    bestCharset = name
                    bestText = decoded
                }
            } catch (_: Throwable) {
                // Skip invalid charset decoding
            }
        }
        Log.i(TAG, "decodeCueBytes chose charset=$bestCharset score=$bestScore")
        return mapOf("ok" to true, "text" to bestText, "charset" to bestCharset)
    }

    private fun scoreDecodedCue(text: String, charsetName: String): Int {
        var score = 0
        var cjk = 0
        var kana = 0
        var hangul = 0
        var control = 0
        for (ch in text) {
            val code = ch.code
            when {
                ch == '\uFFFD' -> score -= 50
                code < 0x20 && ch != '\n' && ch != '\r' && ch != '\t' -> control++
                code in 0x3040..0x30FF -> kana++
                code in 0xAC00..0xD7AF -> hangul++
                code in 0x4E00..0x9FFF -> cjk++
                code in 0x20..0x7E -> score += 1
            }
        }
        score -= control * 20
        score += (cjk * 3) + (kana * 5) + (hangul * 5)
        if (text.contains("TRACK ") && text.contains("INDEX ")) score += 40
        if (charsetName == "GB18030" && cjk > 0 && kana == 0) score += 10
        if (charsetName == "Shift_JIS" && kana > 0) score += 15
        if (charsetName == "EUC-KR" && hangul > 0) score += 15
        return score
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        executor.shutdownNow()
    }
}
