package com.katyurua.playerxreader

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import java.util.concurrent.Executors

/**
 * 原生 SurfaceView + libmpv (gpu-next / libplacebo) 播放器视图桥接层。
 *
 * 参考 mpv-android (2026-09-17) 的 BaseMPVView + MPVLib 生命周期设计：
 * - 运行时动态探测 `is.xyz.mpv.MPVLib`（libplayer.so + 新版 libmpv.so）；
 * - 若 APK 已编译集成 mpv-android 原生库，则直接以 SurfaceView 承载 `vo=gpu-next` 零额外纹理合成渲染；
 * - 若当前 APK 尚未打包 libplayer.so，则通过 `isAvailable` 返回 false，由 Dart 层安全回退到 media_kit。
 */
object NativeMpvBridge {
    private const val TAG = "NativeMpvBridge"

    @Volatile
    private var probed = false

    @Volatile
    private var available = false

    private var mpvLibClass: Class<*>? = null

    fun isAvailable(): Boolean {
        if (probed) return available
        synchronized(this) {
            if (probed) return available
            try {
                System.loadLibrary("mpv")
                System.loadLibrary("player")
                mpvLibClass = Class.forName("is.xyz.mpv.MPVLib")
                available = mpvLibClass != null
                Log.i(TAG, "mpv-android native core detected: available=$available")
            } catch (t: Throwable) {
                available = false
                mpvLibClass = null
                Log.w(TAG, "mpv-android native core unavailable: ${t.message}")
            }
            probed = true
            return available
        }
    }

    fun invokeStatic(name: String, paramTypes: Array<Class<*>>, args: Array<Any?>): Any? {
        val cls = mpvLibClass ?: return null
        return try {
            val m = cls.getMethod(name, *paramTypes)
            m.invoke(null, *args)
        } catch (t: Throwable) {
            Log.e(TAG, "MPVLib.$name failed: ${t.message}")
            null
        }
    }
}

class NativeMpvPlatformViewFactory(
    private val messenger: BinaryMessenger,
) : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
    override fun create(context: Context, viewId: Int, args: Any?): PlatformView {
        return NativeMpvPlatformView(context, viewId, messenger)
    }
}

class NativeMpvPlatformView(
    private val context: Context,
    private val viewId: Int,
    messenger: BinaryMessenger,
) : PlatformView, SurfaceHolder.Callback, MethodChannel.MethodCallHandler {
    private val surfaceView = SurfaceView(context)
    private val channel = MethodChannel(messenger, "com.katyurua.playerxreader/native_mpv_$viewId")
    private val ioExecutor = Executors.newFixedThreadPool(2)
    private val mainHandler = Handler(Looper.getMainLooper())
    private var initialized = false
    private var pendingFile: String? = null
    private var voInUse = "gpu-next"

    init {
        channel.setMethodCallHandler(this)
        surfaceView.holder.addCallback(this)
        if (NativeMpvBridge.isAvailable()) {
            initializeMpv()
        }
    }

    private fun initializeMpv() {
        try {
            val appCtx = context.applicationContext
            NativeMpvBridge.invokeStatic("create", arrayOf(Context::class.java), arrayOf(appCtx))

            val cacheDir = context.cacheDir.absolutePath
            setOption("config", "no")
            setOption("gpu-shader-cache-dir", cacheDir)
            setOption("icc-cache-dir", cacheDir)
            // 默认启用 gpu-next + vulkan/opengl 与硬解零拷贝链路
            setOption("vo", voInUse)
            setOption("gpu-api", "vulkan,opengl")
            setOption("gpu-context", "androidvk,android")
            setOption("hwdec", "mediacodec,mediacodec-copy,auto-safe")
            setOption("hwdec-codecs", "all")
            setOption("hr-seek", "no")
            setOption("audio-buffer", "1.0")
            setOption("idle", "once")
            setOption("force-window", "no")

            NativeMpvBridge.invokeStatic("init", emptyArray(), emptyArray())
            initialized = true
        } catch (t: Throwable) {
            initialized = false
            Log.e("NativeMpvPlatformView", "init failed: ${t.message}")
        }
    }

    private fun setOption(name: String, value: String) {
        NativeMpvBridge.invokeStatic(
            "setOptionString",
            arrayOf(String::class.java, String::class.java),
            arrayOf(name, value),
        )
    }

    private fun setProp(name: String, value: String) {
        NativeMpvBridge.invokeStatic(
            "setPropertyString",
            arrayOf(String::class.java, String::class.java),
            arrayOf(name, value),
        )
    }

    private fun getProp(name: String): String {
        val v = NativeMpvBridge.invokeStatic(
            "getPropertyString",
            arrayOf(String::class.java),
            arrayOf(name),
        )
        return (v as? String) ?: ""
    }

    private fun command(vararg args: String) {
        NativeMpvBridge.invokeStatic(
            "command",
            arrayOf(Array<String>::class.java),
            arrayOf(args),
        )
    }

    override fun surfaceCreated(holder: SurfaceHolder) {
        if (!initialized) return
        NativeMpvBridge.invokeStatic(
            "attachSurface",
            arrayOf(android.view.Surface::class.java),
            arrayOf(holder.surface),
        )
        setOption("force-window", "yes")
        val f = pendingFile
        if (f != null) {
            command("loadfile", f)
            pendingFile = null
        } else {
            setProp("vo", voInUse)
        }
    }

    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
        if (!initialized) return
        setProp("android-surface-size", "${width}x$height")
    }

    override fun surfaceDestroyed(holder: SurfaceHolder) {
        if (!initialized) return
        setProp("vo", "null")
        setOption("force-window", "no")
        NativeMpvBridge.invokeStatic("detachSurface", emptyArray(), emptyArray())
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "isAvailable" -> result.success(initialized && NativeMpvBridge.isAvailable())
            "open" -> {
                val uri = call.argument<String>("uri") ?: ""
                val startMs = (call.argument<Number>("startMs"))?.toLong() ?: 0L
                if (!initialized) {
                    result.success(false)
                    return
                }
                if (startMs > 0) {
                    setOption("start", "+${startMs / 1000.0}")
                }
                if (surfaceView.holder.surface?.isValid == true) {
                    command("loadfile", uri)
                } else {
                    pendingFile = uri
                }
                result.success(true)
            }
            "play" -> {
                setProp("pause", "no")
                result.success(null)
            }
            "pause" -> {
                setProp("pause", "yes")
                result.success(null)
            }
            "seek" -> {
                val ms = (call.argument<Number>("positionMs"))?.toLong() ?: 0L
                command("seek", "${ms / 1000.0}", "absolute")
                result.success(null)
            }
            "setProperty" -> {
                val k = call.argument<String>("key") ?: ""
                val v = call.argument<String>("value") ?: ""
                if (k.isNotEmpty()) setProp(k, v)
                result.success(null)
            }
            "getPropertiesBatch" -> {
                val keys = call.argument<List<String>>("keys") ?: emptyList()
                ioExecutor.execute {
                    val out = HashMap<String, String>(keys.size)
                    for (k in keys) {
                        out[k] = getProp(k)
                    }
                    mainHandler.post { result.success(out) }
                }
            }
            "setVo" -> {
                val vo = call.argument<String>("vo") ?: "gpu-next"
                voInUse = vo
                setProp("vo", vo)
                result.success(null)
            }
            "command" -> {
                val args = call.argument<List<String>>("args") ?: emptyList()
                if (args.isNotEmpty()) command(*args.toTypedArray())
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    override fun getView(): View = surfaceView

    override fun dispose() {
        channel.setMethodCallHandler(null)
        surfaceView.holder.removeCallback(this)
        if (initialized) {
            try {
                NativeMpvBridge.invokeStatic("destroy", emptyArray(), emptyArray())
            } catch (_: Throwable) {}
            initialized = false
        }
        ioExecutor.shutdownNow()
    }
}
