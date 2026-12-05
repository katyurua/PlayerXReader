package com.katyurua.playerxreader

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.ImageDecoder
import android.graphics.Paint
import android.graphics.Rect
import android.opengl.EGL14
import android.opengl.EGLConfig
import android.opengl.GLES20
import android.opengl.GLUtils
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.Executors
import java.util.zip.Inflater
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * Android 原生漫画图像处理与解压处理器：
 * 1) downscaleBytes: inJustDecodeBounds 预检 + ImageDecoder/多级缩略硬件缩放 + libjpeg-turbo 编码；
 * 2) sharpenBytes: 支持原生 CPU 3x3 卷积与 OpenGL ES 2.0 离屏 GPU 着色器锐化；
 * 3) inflateRaw: 使用 Android 原生 C zlib (Inflater) 解压 ZIP Deflate 数据块。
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
        when (call.method) {
            "downscaleBytes" -> handleDownscale(call, result)
            "sharpenBytes" -> handleSharpen(call, result)
            "inflateRaw" -> handleInflateRaw(call, result)
            else -> result.notImplemented()
        }
    }

    private fun handleDownscale(call: MethodCall, result: MethodChannel.Result) {
        val bytes = call.argument<ByteArray>("bytes")
        val targetShortEdge = call.argument<Int>("targetShortEdge") ?: 1080
        val nearest = call.argument<Boolean>("nearest") ?: false
        val multiStage = call.argument<Boolean>("multiStage") ?: false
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
                val resMap = processDownscale(bytes, targetShortEdge, nearest, multiStage, format, quality)
                mainHandler.post { result.success(resMap) }
            } catch (e: Throwable) {
                mainHandler.post {
                    result.error("NATIVE_DOWNSCALE_ERR", e.message ?: "unknown", null)
                }
            }
        }
    }

    private fun handleSharpen(call: MethodCall, result: MethodChannel.Result) {
        val bytes = call.argument<ByteArray>("bytes")
        val kernelList = call.argument<List<Number>>("kernel")
        val amount = (call.argument<Number>("amount")?.toDouble() ?: 0.6).coerceIn(0.0, 3.0)
        val useGpu = call.argument<Boolean>("gpu") ?: false

        if (bytes == null || bytes.isEmpty() || kernelList == null || kernelList.size != 9) {
            mainHandler.post { result.error("INVALID_ARGS", "Invalid sharpen args", null) }
            return
        }

        val kernel = DoubleArray(9) { i -> kernelList[i].toDouble() }
        executor.execute {
            try {
                val outBytes = if (useGpu) {
                    try {
                        sharpenGpu(bytes, kernel, amount)
                    } catch (_: Throwable) {
                        sharpenCpu(bytes, kernel, amount)
                    }
                } else {
                    sharpenCpu(bytes, kernel, amount)
                }
                mainHandler.post { result.success(outBytes) }
            } catch (e: Throwable) {
                mainHandler.post {
                    result.error("NATIVE_SHARPEN_ERR", e.message ?: "unknown", null)
                }
            }
        }
    }

    private fun handleInflateRaw(call: MethodCall, result: MethodChannel.Result) {
        val compData = call.argument<ByteArray>("bytes")
        val expectedSize = call.argument<Int>("expectedSize") ?: 0
        if (compData == null || compData.isEmpty()) {
            mainHandler.post { result.success(ByteArray(0)) }
            return
        }
        executor.execute {
            val inflater = Inflater(true)
            try {
                inflater.setInput(compData)
                val initCap = if (expectedSize > 0) expectedSize else max(4096, compData.size * 2)
                val out = ByteArrayOutputStream(initCap)
                val buf = ByteArray(16384)
                while (!inflater.finished()) {
                    val count = inflater.inflate(buf)
                    if (count == 0) {
                        if (inflater.needsInput() || inflater.needsDictionary()) break
                    } else {
                        out.write(buf, 0, count)
                    }
                }
                val bytes = out.toByteArray()
                mainHandler.post { result.success(bytes) }
            } catch (e: Throwable) {
                mainHandler.post {
                    result.error("NATIVE_INFLATE_ERR", e.message ?: "unknown", null)
                }
            } finally {
                inflater.end()
            }
        }
    }

    private fun processDownscale(
        bytes: ByteArray,
        targetShortEdge: Int,
        nearest: Boolean,
        multiStage: Boolean,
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
        if (!nearest && !multiStage && Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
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
            var current = BitmapFactory.decodeByteArray(bytes, 0, bytes.size, opts)
                ?: throw IllegalStateException("BitmapFactory decode failed")

            if (multiStage && !nearest) {
                val paint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
                while (current.width / 2 >= dstW && current.height / 2 >= dstH) {
                    val halfW = max(dstW, current.width / 2)
                    val halfH = max(dstH, current.height / 2)
                    val stepBmp = Bitmap.createBitmap(halfW, halfH, Bitmap.Config.ARGB_8888)
                    val canvas = Canvas(stepBmp)
                    canvas.drawBitmap(current, null, Rect(0, 0, halfW, halfH), paint)
                    current.recycle()
                    current = stepBmp
                }
            }

            scaled = if (current.width == dstW && current.height == dstH) {
                current
            } else {
                val tmp = Bitmap.createScaledBitmap(current, dstW, dstH, !nearest)
                if (tmp != current) current.recycle()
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

    private fun sharpenCpu(bytes: ByteArray, kernel: DoubleArray, amount: Double): ByteArray {
        val opts = BitmapFactory.Options().apply { inPreferredConfig = Bitmap.Config.ARGB_8888 }
        val bmp = BitmapFactory.decodeByteArray(bytes, 0, bytes.size, opts)
            ?: throw IllegalStateException("Sharpen decode failed")
        val w = bmp.width
        val h = bmp.height
        val src = IntArray(w * h)
        val dst = IntArray(w * h)
        bmp.getPixels(src, 0, w, 0, 0, w, h)
        bmp.recycle()

        val inv = 1.0 - amount
        val k0 = kernel[0]; val k1 = kernel[1]; val k2 = kernel[2]
        val k3 = kernel[3]; val k4 = kernel[4]; val k5 = kernel[5]
        val k6 = kernel[6]; val k7 = kernel[7]; val k8 = kernel[8]

        for (y in 0 until h) {
            val y0 = if (y > 0) y - 1 else 0
            val y2 = if (y + 1 < h) y + 1 else h - 1
            val row0 = y0 * w
            val row1 = y * w
            val row2 = y2 * w
            for (x in 0 until w) {
                val x0 = if (x > 0) x - 1 else 0
                val x2 = if (x + 1 < w) x + 1 else w - 1

                val p00 = src[row0 + x0]; val p01 = src[row0 + x]; val p02 = src[row0 + x2]
                val p10 = src[row1 + x0]; val p11 = src[row1 + x]; val p12 = src[row1 + x2]
                val p20 = src[row2 + x0]; val p21 = src[row2 + x]; val p22 = src[row2 + x2]

                val r = ((p00 shr 16) and 0xFF) * k0 + ((p01 shr 16) and 0xFF) * k1 + ((p02 shr 16) and 0xFF) * k2 +
                    ((p10 shr 16) and 0xFF) * k3 + ((p11 shr 16) and 0xFF) * k4 + ((p12 shr 16) and 0xFF) * k5 +
                    ((p20 shr 16) and 0xFF) * k6 + ((p21 shr 16) and 0xFF) * k7 + ((p22 shr 16) and 0xFF) * k8

                val g = ((p00 shr 8) and 0xFF) * k0 + ((p01 shr 8) and 0xFF) * k1 + ((p02 shr 8) and 0xFF) * k2 +
                    ((p10 shr 8) and 0xFF) * k3 + ((p11 shr 8) and 0xFF) * k4 + ((p12 shr 8) and 0xFF) * k5 +
                    ((p20 shr 8) and 0xFF) * k6 + ((p21 shr 8) and 0xFF) * k7 + ((p22 shr 8) and 0xFF) * k8

                val b = (p00 and 0xFF) * k0 + (p01 and 0xFF) * k1 + (p02 and 0xFF) * k2 +
                    (p10 and 0xFF) * k3 + (p11 and 0xFF) * k4 + (p12 and 0xFF) * k5 +
                    (p20 and 0xFF) * k6 + (p21 and 0xFF) * k7 + (p22 and 0xFF) * k8

                val or = (p11 shr 16) and 0xFF
                val og = (p11 shr 8) and 0xFF
                val ob = p11 and 0xFF

                val nr = (or * inv + r * amount).roundToInt().coerceIn(0, 255)
                val ng = (og * inv + g * amount).roundToInt().coerceIn(0, 255)
                val nb = (ob * inv + b * amount).roundToInt().coerceIn(0, 255)
                val a = p11 and 0xFF000000.toInt()
                dst[row1 + x] = a or (nr shl 16) or (ng shl 8) or nb
            }
        }

        val outBmp = Bitmap.createBitmap(dst, w, h, Bitmap.Config.ARGB_8888)
        val out = ByteArrayOutputStream(max(4096, bytes.size / 2))
        outBmp.compress(Bitmap.CompressFormat.JPEG, 92, out)
        outBmp.recycle()
        return out.toByteArray()
    }

    private fun sharpenGpu(bytes: ByteArray, kernel: DoubleArray, amount: Double): ByteArray {
        val opts = BitmapFactory.Options().apply { inPreferredConfig = Bitmap.Config.ARGB_8888 }
        val bmp = BitmapFactory.decodeByteArray(bytes, 0, bytes.size, opts)
            ?: throw IllegalStateException("GPU sharpen decode failed")
        val w = bmp.width
        val h = bmp.height

        val display = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY)
        if (display == EGL14.EGL_NO_DISPLAY) {
            bmp.recycle()
            throw IllegalStateException("No EGL display")
        }
        val vers = IntArray(2)
        if (!EGL14.eglInitialize(display, vers, 0, vers, 1)) {
            bmp.recycle()
            throw IllegalStateException("eglInitialize failed")
        }

        val cfgAttribs = intArrayOf(
            EGL14.EGL_SURFACE_TYPE, EGL14.EGL_PBUFFER_BIT,
            EGL14.EGL_RENDERABLE_TYPE, EGL14.EGL_OPENGL_ES2_BIT,
            EGL14.EGL_RED_SIZE, 8,
            EGL14.EGL_GREEN_SIZE, 8,
            EGL14.EGL_BLUE_SIZE, 8,
            EGL14.EGL_ALPHA_SIZE, 8,
            EGL14.EGL_NONE
        )
        val configs = arrayOfNulls<EGLConfig>(1)
        val numConfigs = IntArray(1)
        EGL14.eglChooseConfig(display, cfgAttribs, 0, configs, 0, 1, numConfigs, 0)
        val cfg = configs[0] ?: run {
            bmp.recycle()
            EGL14.eglTerminate(display)
            throw IllegalStateException("No EGLConfig")
        }

        val ctxAttribs = intArrayOf(EGL14.EGL_CONTEXT_CLIENT_VERSION, 2, EGL14.EGL_NONE)
        val context = EGL14.eglCreateContext(display, cfg, EGL14.EGL_NO_CONTEXT, ctxAttribs, 0)
        val surfAttribs = intArrayOf(EGL14.EGL_WIDTH, w, EGL14.EGL_HEIGHT, h, EGL14.EGL_NONE)
        val surface = EGL14.eglCreatePbufferSurface(display, cfg, surfAttribs, 0)
        if (surface == EGL14.EGL_NO_SURFACE || context == EGL14.EGL_NO_CONTEXT) {
            bmp.recycle()
            EGL14.eglTerminate(display)
            throw IllegalStateException("EGL surface/context failed")
        }
        EGL14.eglMakeCurrent(display, surface, surface, context)

        try {
            val vsh = """
                attribute vec2 aPos;
                attribute vec2 aTex;
                varying vec2 vTex;
                void main() {
                    gl_Position = vec4(aPos, 0.0, 1.0);
                    vTex = aTex;
                }
            """.trimIndent()
            val fsh = """
                precision mediump float;
                varying vec2 vTex;
                uniform sampler2D uTex;
                uniform vec2 uStep;
                uniform float uKernel[9];
                uniform float uAmount;
                void main() {
                    vec4 c11 = texture2D(uTex, vTex);
                    vec3 sum =
                        texture2D(uTex, vTex + vec2(-uStep.x, -uStep.y)).rgb * uKernel[0] +
                        texture2D(uTex, vTex + vec2(0.0, -uStep.y)).rgb * uKernel[1] +
                        texture2D(uTex, vTex + vec2(uStep.x, -uStep.y)).rgb * uKernel[2] +
                        texture2D(uTex, vTex + vec2(-uStep.x, 0.0)).rgb * uKernel[3] +
                        c11.rgb * uKernel[4] +
                        texture2D(uTex, vTex + vec2(uStep.x, 0.0)).rgb * uKernel[5] +
                        texture2D(uTex, vTex + vec2(-uStep.x, uStep.y)).rgb * uKernel[6] +
                        texture2D(uTex, vTex + vec2(0.0, uStep.y)).rgb * uKernel[7] +
                        texture2D(uTex, vTex + vec2(uStep.x, uStep.y)).rgb * uKernel[8];
                    vec3 finalRgb = clamp(mix(c11.rgb, sum, uAmount), 0.0, 1.0);
                    gl_FragColor = vec4(finalRgb, c11.a);
                }
            """.trimIndent()

            val prog = buildGlProgram(vsh, fsh)
            GLES20.glUseProgram(prog)

            val texIds = IntArray(1)
            GLES20.glGenTextures(1, texIds, 0)
            GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, texIds[0])
            GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_MIN_FILTER, GLES20.GL_LINEAR)
            GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_MAG_FILTER, GLES20.GL_LINEAR)
            GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_WRAP_S, GLES20.GL_CLAMP_TO_EDGE)
            GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_WRAP_T, GLES20.GL_CLAMP_TO_EDGE)
            GLUtils.texImage2D(GLES20.GL_TEXTURE_2D, 0, bmp, 0)
            bmp.recycle()

            val quad = floatArrayOf(
                -1f, -1f, 0f, 0f,
                1f, -1f, 1f, 0f,
                -1f, 1f, 0f, 1f,
                1f, 1f, 1f, 1f
            )
            val vb = ByteBuffer.allocateDirect(quad.size * 4).order(ByteOrder.nativeOrder()).asFloatBuffer()
            vb.put(quad).position(0)

            val aPos = GLES20.glGetAttribLocation(prog, "aPos")
            val aTex = GLES20.glGetAttribLocation(prog, "aTex")
            GLES20.glEnableVertexAttribArray(aPos)
            GLES20.glEnableVertexAttribArray(aTex)
            vb.position(0)
            GLES20.glVertexAttribPointer(aPos, 2, GLES20.GL_FLOAT, false, 16, vb)
            vb.position(2)
            GLES20.glVertexAttribPointer(aTex, 2, GLES20.GL_FLOAT, false, 16, vb)

            GLES20.glUniform1i(GLES20.glGetUniformLocation(prog, "uTex"), 0)
            GLES20.glUniform2f(GLES20.glGetUniformLocation(prog, "uStep"), 1f / w, 1f / h)
            val kFloat = FloatArray(9) { i -> kernel[i].toFloat() }
            GLES20.glUniform1fv(GLES20.glGetUniformLocation(prog, "uKernel"), 9, kFloat, 0)
            GLES20.glUniform1f(GLES20.glGetUniformLocation(prog, "uAmount"), amount.toFloat())

            GLES20.glViewport(0, 0, w, h)
            GLES20.glDrawArrays(GLES20.GL_TRIANGLE_STRIP, 0, 4)
            GLES20.glFinish()

            val pixelBuf = ByteBuffer.allocateDirect(w * h * 4).order(ByteOrder.nativeOrder())
            GLES20.glReadPixels(0, 0, w, h, GLES20.GL_RGBA, GLES20.GL_UNSIGNED_BYTE, pixelBuf)
            pixelBuf.rewind()

            val outBmp = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
            outBmp.copyPixelsFromBuffer(pixelBuf)
            val out = ByteArrayOutputStream(max(4096, bytes.size / 2))
            outBmp.compress(Bitmap.CompressFormat.JPEG, 92, out)
            outBmp.recycle()

            GLES20.glDeleteTextures(1, texIds, 0)
            GLES20.glDeleteProgram(prog)
            return out.toByteArray()
        } finally {
            EGL14.eglMakeCurrent(display, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_CONTEXT)
            EGL14.eglDestroySurface(display, surface)
            EGL14.eglDestroyContext(display, context)
            EGL14.eglTerminate(display)
        }
    }

    private fun buildGlProgram(vsh: String, fsh: String): Int {
        val vs = GLES20.glCreateShader(GLES20.GL_VERTEX_SHADER)
        GLES20.glShaderSource(vs, vsh)
        GLES20.glCompileShader(vs)
        val fs = GLES20.glCreateShader(GLES20.GL_FRAGMENT_SHADER)
        GLES20.glShaderSource(fs, fsh)
        GLES20.glCompileShader(fs)
        val prog = GLES20.glCreateProgram()
        GLES20.glAttachShader(prog, vs)
        GLES20.glAttachShader(prog, fs)
        GLES20.glLinkProgram(prog)
        GLES20.glDeleteShader(vs)
        GLES20.glDeleteShader(fs)
        val status = IntArray(1)
        GLES20.glGetProgramiv(prog, GLES20.GL_LINK_STATUS, status, 0)
        if (status[0] == 0) {
            throw IllegalStateException("GL program link failed: ${GLES20.glGetProgramInfoLog(prog)}")
        }
        return prog
    }
}
