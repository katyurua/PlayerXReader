package com.katyurua.playerxreader

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.opengl.EGL14
import android.opengl.EGLConfig
import android.opengl.EGLContext
import android.opengl.EGLDisplay
import android.opengl.EGLSurface
import android.opengl.GLES20
import android.opengl.GLUtils
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.FloatBuffer
import kotlin.math.max

/**
 * 低耦合 OpenGL ES 2.0 离屏锐化引擎：
 * 每个工作线程通过 ThreadLocal 复用 EGLDisplay / EGLContext / Shader Program /
 * 顶点缓冲 / 纹理 ID 与 DirectByteBuffer，避免每帧重建 EGL 上下文与重新编译着色器。
 */
internal class GpuSharpenEngine {
    companion object {
        private const val VERTEX_SHADER = """
            attribute vec2 aPos;
            attribute vec2 aTex;
            varying vec2 vTex;
            void main() {
                gl_Position = vec4(aPos, 0.0, 1.0);
                vTex = aTex;
            }
        """

        private const val FRAGMENT_SHADER = """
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
        """
    }

    private class WorkerState {
        var display: EGLDisplay = EGL14.EGL_NO_DISPLAY
        var config: EGLConfig? = null
        var context: EGLContext = EGL14.EGL_NO_CONTEXT
        var surface: EGLSurface = EGL14.EGL_NO_SURFACE
        var surfaceW: Int = 0
        var surfaceH: Int = 0
        var program: Int = 0
        var texId: Int = 0
        var aPosLoc: Int = -1
        var aTexLoc: Int = -1
        var uTexLoc: Int = -1
        var uStepLoc: Int = -1
        var uKernelLoc: Int = -1
        var uAmountLoc: Int = -1
        var vertexBuf: FloatBuffer? = null
        var readbackBuf: ByteBuffer? = null
        var outBmp: Bitmap? = null
        var kFloat: FloatArray = FloatArray(9)

        fun ensureContext(): Boolean {
            if (display != EGL14.EGL_NO_DISPLAY && context != EGL14.EGL_NO_CONTEXT) {
                return true
            }
            val dpy = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY)
            if (dpy == EGL14.EGL_NO_DISPLAY) return false
            val vers = IntArray(2)
            if (!EGL14.eglInitialize(dpy, vers, 0, vers, 1)) return false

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
            EGL14.eglChooseConfig(dpy, cfgAttribs, 0, configs, 0, 1, numConfigs, 0)
            val cfg = configs[0] ?: run {
                EGL14.eglTerminate(dpy)
                return false
            }

            val ctxAttribs = intArrayOf(EGL14.EGL_CONTEXT_CLIENT_VERSION, 2, EGL14.EGL_NONE)
            val ctx = EGL14.eglCreateContext(dpy, cfg, EGL14.EGL_NO_CONTEXT, ctxAttribs, 0)
            if (ctx == EGL14.EGL_NO_CONTEXT) {
                EGL14.eglTerminate(dpy)
                return false
            }

            display = dpy
            config = cfg
            context = ctx
            return true
        }

        fun ensureSurface(w: Int, h: Int): Boolean {
            if (surface != EGL14.EGL_NO_SURFACE && surfaceW == w && surfaceH == h) {
                return EGL14.eglMakeCurrent(display, surface, surface, context)
            }
            if (surface != EGL14.EGL_NO_SURFACE) {
                EGL14.eglMakeCurrent(display, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_CONTEXT)
                EGL14.eglDestroySurface(display, surface)
                surface = EGL14.EGL_NO_SURFACE
            }
            val cfg = config ?: return false
            val surfAttribs = intArrayOf(EGL14.EGL_WIDTH, w, EGL14.EGL_HEIGHT, h, EGL14.EGL_NONE)
            val newSurf = EGL14.eglCreatePbufferSurface(display, cfg, surfAttribs, 0)
            if (newSurf == EGL14.EGL_NO_SURFACE) return false
            surface = newSurf
            surfaceW = w
            surfaceH = h
            return EGL14.eglMakeCurrent(display, surface, surface, context)
        }

        fun ensureProgramAndResources() {
            if (program != 0 && texId != 0 && vertexBuf != null) return

            program = buildProgram(VERTEX_SHADER, FRAGMENT_SHADER)
            aPosLoc = GLES20.glGetAttribLocation(program, "aPos")
            aTexLoc = GLES20.glGetAttribLocation(program, "aTex")
            uTexLoc = GLES20.glGetUniformLocation(program, "uTex")
            uStepLoc = GLES20.glGetUniformLocation(program, "uStep")
            uKernelLoc = GLES20.glGetUniformLocation(program, "uKernel")
            uAmountLoc = GLES20.glGetUniformLocation(program, "uAmount")

            val ids = IntArray(1)
            GLES20.glGenTextures(1, ids, 0)
            texId = ids[0]
            GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, texId)
            GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_MIN_FILTER, GLES20.GL_LINEAR)
            GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_MAG_FILTER, GLES20.GL_LINEAR)
            GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_WRAP_S, GLES20.GL_CLAMP_TO_EDGE)
            GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_WRAP_T, GLES20.GL_CLAMP_TO_EDGE)

            val quad = floatArrayOf(
                -1f, -1f, 0f, 0f,
                1f, -1f, 1f, 0f,
                -1f, 1f, 0f, 1f,
                1f, 1f, 1f, 1f
            )
            vertexBuf = ByteBuffer.allocateDirect(quad.size * 4)
                .order(ByteOrder.nativeOrder())
                .asFloatBuffer()
                .apply {
                    put(quad)
                    position(0)
                }
        }

        fun ensureReadbackAndBitmap(w: Int, h: Int): Pair<ByteBuffer, Bitmap> {
            val needBytes = w * h * 4
            var buf = readbackBuf
            if (buf == null || buf.capacity() < needBytes) {
                buf = ByteBuffer.allocateDirect(needBytes).order(ByteOrder.nativeOrder())
                readbackBuf = buf
            }
            buf.clear()
            buf.limit(needBytes)

            var bmp = outBmp
            if (bmp == null || bmp.isRecycled || bmp.width != w || bmp.height != h) {
                bmp?.recycle()
                bmp = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
                outBmp = bmp
            }
            return Pair(buf, bmp)
        }

        fun release() {
            try {
                if (display != EGL14.EGL_NO_DISPLAY) {
                    if (context != EGL14.EGL_NO_CONTEXT && surface != EGL14.EGL_NO_SURFACE) {
                        EGL14.eglMakeCurrent(display, surface, surface, context)
                    }
                    if (texId != 0) {
                        GLES20.glDeleteTextures(1, intArrayOf(texId), 0)
                        texId = 0
                    }
                    if (program != 0) {
                        GLES20.glDeleteProgram(program)
                        program = 0
                    }
                    EGL14.eglMakeCurrent(display, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_CONTEXT)
                    if (surface != EGL14.EGL_NO_SURFACE) {
                        EGL14.eglDestroySurface(display, surface)
                        surface = EGL14.EGL_NO_SURFACE
                    }
                    if (context != EGL14.EGL_NO_CONTEXT) {
                        EGL14.eglDestroyContext(display, context)
                        context = EGL14.EGL_NO_CONTEXT
                    }
                    EGL14.eglTerminate(display)
                    display = EGL14.EGL_NO_DISPLAY
                }
            } catch (_: Throwable) {
            } finally {
                outBmp?.recycle()
                outBmp = null
                readbackBuf = null
                vertexBuf = null
            }
        }

        private fun buildProgram(vsh: String, fsh: String): Int {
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

    private val workerState = ThreadLocal<WorkerState>()

    fun sharpen(bytes: ByteArray, kernel: DoubleArray, amount: Double, quality: Int = 92): ByteArray {
        val opts = BitmapFactory.Options().apply { inPreferredConfig = Bitmap.Config.ARGB_8888 }
        val bmp = BitmapFactory.decodeByteArray(bytes, 0, bytes.size, opts)
            ?: throw IllegalStateException("GPU sharpen decode failed")
        val w = bmp.width
        val h = bmp.height

        var state = workerState.get()
        if (state == null) {
            state = WorkerState()
            workerState.set(state)
        }

        if (!state.ensureContext()) {
            bmp.recycle()
            throw IllegalStateException("EGL context initialization failed")
        }
        if (!state.ensureSurface(w, h)) {
            bmp.recycle()
            state.release()
            throw IllegalStateException("EGL Pbuffer surface creation failed")
        }

        try {
            state.ensureProgramAndResources()
            GLES20.glUseProgram(state.program)
            GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, state.texId)
            GLUtils.texImage2D(GLES20.GL_TEXTURE_2D, 0, bmp, 0)
            bmp.recycle()

            val vb = state.vertexBuf!!
            GLES20.glEnableVertexAttribArray(state.aPosLoc)
            GLES20.glEnableVertexAttribArray(state.aTexLoc)
            vb.position(0)
            GLES20.glVertexAttribPointer(state.aPosLoc, 2, GLES20.GL_FLOAT, false, 16, vb)
            vb.position(2)
            GLES20.glVertexAttribPointer(state.aTexLoc, 2, GLES20.GL_FLOAT, false, 16, vb)

            GLES20.glUniform1i(state.uTexLoc, 0)
            GLES20.glUniform2f(state.uStepLoc, 1f / w, 1f / h)
            for (i in 0 until 9) state.kFloat[i] = kernel[i].toFloat()
            GLES20.glUniform1fv(state.uKernelLoc, 9, state.kFloat, 0)
            GLES20.glUniform1f(state.uAmountLoc, amount.toFloat())

            GLES20.glViewport(0, 0, w, h)
            GLES20.glDrawArrays(GLES20.GL_TRIANGLE_STRIP, 0, 4)

            val (pixelBuf, outBmp) = state.ensureReadbackAndBitmap(w, h)
            GLES20.glReadPixels(0, 0, w, h, GLES20.GL_RGBA, GLES20.GL_UNSIGNED_BYTE, pixelBuf)
            pixelBuf.rewind()
            outBmp.copyPixelsFromBuffer(pixelBuf)

            val out = ByteArrayOutputStream(max(4096, bytes.size / 2))
            outBmp.compress(Bitmap.CompressFormat.JPEG, quality.coerceIn(30, 100), out)
            return out.toByteArray()
        } catch (t: Throwable) {
            if (!bmp.isRecycled) bmp.recycle()
            // 异常时重置当前线程 EGL 状态，避免脏上下文污染后续帧
            state.release()
            throw t
        }
    }
}
