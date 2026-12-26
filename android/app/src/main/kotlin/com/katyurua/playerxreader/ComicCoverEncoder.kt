package com.katyurua.playerxreader

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.ImageDecoder
import android.os.Build
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * 低耦合漫画封面缩略图编码器：
 * 解码阶段直接按目标短边缩放（API 28+ ImageDecoder.setTargetSize；
 * 低版本或异常回退 BitmapFactory inSampleSize 降采样），直接输出 JPEG 缩略图。
 */
internal object ComicCoverEncoder {
    fun encodeToThumbnailJpeg(
        rawBytes: ByteArray,
        targetShortEdge: Int = 320,
        quality: Int = 75,
    ): ByteArray? {
        if (rawBytes.isEmpty()) return null
        val target = targetShortEdge.coerceIn(64, 1024)
        val q = quality.coerceIn(30, 95)

        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(rawBytes, 0, rawBytes.size, bounds)
        val srcW = bounds.outWidth
        val srcH = bounds.outHeight
        if (srcW <= 0 || srcH <= 0) return null

        val shortEdge = min(srcW, srcH)
        val scale = if (shortEdge > target) target.toDouble() / shortEdge.toDouble() else 1.0
        val dstW = max(1, (srcW * scale).roundToInt())
        val dstH = max(1, (srcH * scale).roundToInt())

        var bmp: Bitmap? = null
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                try {
                    val src = ImageDecoder.createSource(ByteBuffer.wrap(rawBytes))
                    bmp = ImageDecoder.decodeBitmap(src) { decoder, _, _ ->
                        decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
                        decoder.setTargetSize(dstW, dstH)
                    }
                } catch (_: Throwable) {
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
                val decoded = BitmapFactory.decodeByteArray(rawBytes, 0, rawBytes.size, opts)
                    ?: return null
                bmp = if (decoded.width == dstW && decoded.height == dstH) {
                    decoded
                } else {
                    val scaled = Bitmap.createScaledBitmap(decoded, dstW, dstH, true)
                    if (scaled != decoded) decoded.recycle()
                    scaled
                }
            }

            val out = ByteArrayOutputStream(max(4096, rawBytes.size / 8))
            val ok = bmp.compress(Bitmap.CompressFormat.JPEG, q, out)
            return if (ok && out.size() > 0) out.toByteArray() else null
        } finally {
            bmp?.recycle()
        }
    }
}
