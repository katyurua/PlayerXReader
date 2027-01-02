package com.katyurua.playerxreader

import android.app.Activity
import android.app.PictureInPictureParams
import android.content.Intent
import android.net.Uri
import android.provider.OpenableColumns
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.util.Rational
import android.view.KeyEvent
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    companion object {
        private const val CHANNEL = "com.katyurua.playerxreader/bg_playback"
        private const val PIP_CHANNEL = "com.katyurua.playerxreader/pip"
        private const val VOLUME_KEY_CHANNEL = "com.katyurua.playerxreader/volume_keys"
        private const val EQ_FILE_PICKER_CHANNEL = "com.katyurua.playerxreader/eq_file_picker"
        private const val REQ_PICK_EQ_FILE = 4102
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private var methodChannel: MethodChannel? = null
    private var pipChannel: MethodChannel? = null
    private var volumeKeyChannel: MethodChannel? = null
    private var eqFilePickerChannel: MethodChannel? = null
    private var pendingEqPickResult: MethodChannel.Result? = null
    private var interceptVolumeKeys: Boolean = false
    private var comicDownscaleHandler: ComicDownscaleHandler? = null
    private var nativeSmbAvioHandler: NativeSmbAvioHandler? = null
    private var nativeHttpProxyHandler: NativeHttpProxyHandler? = null
    private var media3AudioHandler: Media3AudioHandler? = null
    private var musicCacheNativeHandler: MusicCacheNativeHandler? = null
    private var mpvPlayerHandler: MpvPlayerHandler? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val smbHandler = NativeSmbAvioHandler(
            applicationContext,
            flutterEngine.dartExecutor.binaryMessenger,
        )
        nativeSmbAvioHandler = smbHandler
        comicDownscaleHandler = ComicDownscaleHandler(flutterEngine.dartExecutor.binaryMessenger)
        musicCacheNativeHandler = MusicCacheNativeHandler(flutterEngine.dartExecutor.binaryMessenger)
        nativeHttpProxyHandler = NativeHttpProxyHandler(
            flutterEngine.dartExecutor.binaryMessenger,
            smbHandler,
        )
        media3AudioHandler = Media3AudioHandler(
            applicationContext,
            flutterEngine.dartExecutor.binaryMessenger,
        )
        val mpvHandler = MpvPlayerHandler(
            applicationContext,
            flutterEngine.dartExecutor.binaryMessenger,
        )
        mpvPlayerHandler = mpvHandler
        flutterEngine.platformViewsController.registry.registerViewFactory(
            MpvPlayerHandler.VIEW_TYPE,
            MpvSurfaceViewFactory(mpvHandler),
        )

        val pChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, PIP_CHANNEL)
        pipChannel = pChannel
        pChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "isSupported" -> {
                    val supported = Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                        packageManager.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE)
                    result.success(supported)
                }
                "enterPip" -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                        packageManager.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE)
                    ) {
                        try {
                            val args = call.arguments as? Map<*, *>
                            val w = (args?.get("width") as? Number)?.toInt() ?: 16
                            val h = (args?.get("height") as? Number)?.toInt() ?: 9
                            val rawRatio = if (h > 0) w.toFloat() / h.toFloat() else (16f / 9f)
                            val clamped = rawRatio.coerceIn(0.42f, 2.38f)
                            val num = (clamped * 100).toInt().coerceAtLeast(1)
                            val params = PictureInPictureParams.Builder()
                                .setAspectRatio(Rational(num, 100))
                                .build()
                            result.success(enterPictureInPictureMode(params))
                        } catch (e: Throwable) {
                            result.success(false)
                        }
                    } else {
                        result.success(false)
                    }
                }
                else -> result.notImplemented()
            }
        }

        val vChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, VOLUME_KEY_CHANNEL)
        volumeKeyChannel = vChannel
        vChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "setIntercept" -> {
                    interceptVolumeKeys = (call.arguments as? Boolean) ?: false
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }

        val eqChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, EQ_FILE_PICKER_CHANNEL)
        eqFilePickerChannel = eqChannel
        eqChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "pickTextFile" -> {
                    if (pendingEqPickResult != null) {
                        result.error("BUSY", "File picker already open", null)
                        return@setMethodCallHandler
                    }
                    pendingEqPickResult = result
                    try {
                        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = "*/*"
                            putExtra(
                                Intent.EXTRA_MIME_TYPES,
                                arrayOf("text/*", "application/octet-stream"),
                            )
                        }
                        @Suppress("DEPRECATION")
                        startActivityForResult(intent, REQ_PICK_EQ_FILE)
                    } catch (e: Throwable) {
                        pendingEqPickResult = null
                        result.error("PICK_ERROR", e.message, null)
                    }
                }
                else -> result.notImplemented()
            }
        }

        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
        methodChannel = channel

        PlaybackForegroundService.onMediaCommand = { payload ->
            mainHandler.post {
                methodChannel?.invokeMethod("onMediaCommand", payload)
            }
        }

        PlaybackForegroundService.onDebugLog = { msg ->
            mainHandler.post {
                methodChannel?.invokeMethod("onBgLog", msg)
            }
        }

        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "startOrUpdate" -> {
                    val args = call.arguments as? Map<*, *>
                    val title = args?.get("title") as? String ?: "PlayerXReader"
                    val subtitle = args?.get("subtitle") as? String ?: "正在播放"
                    val isPlaying = args?.get("isPlaying") as? Boolean ?: false
                    val positionMs = (args?.get("positionMs") as? Number)?.toLong() ?: 0L
                    val durationMs = (args?.get("durationMs") as? Number)?.toLong() ?: 0L
                    val hasArtwork = args?.containsKey("artwork") == true
                    val artwork = args?.get("artwork") as? ByteArray
                    val manageAudioFocus = args?.get("manageAudioFocus") as? Boolean ?: true

                    val intent = Intent(this, PlaybackForegroundService::class.java).apply {
                        action = PlaybackForegroundService.ACTION_UPDATE
                        putExtra(PlaybackForegroundService.EXTRA_TITLE, title)
                        putExtra(PlaybackForegroundService.EXTRA_SUBTITLE, subtitle)
                        putExtra(PlaybackForegroundService.EXTRA_IS_PLAYING, isPlaying)
                        putExtra(PlaybackForegroundService.EXTRA_POSITION_MS, positionMs)
                        putExtra(PlaybackForegroundService.EXTRA_DURATION_MS, durationMs)
                        putExtra(PlaybackForegroundService.EXTRA_MANAGE_AUDIO_FOCUS, manageAudioFocus)
                        if (hasArtwork) {
                            putExtra(PlaybackForegroundService.EXTRA_ARTWORK, artwork)
                        }
                    }
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        startForegroundService(intent)
                    } else {
                        startService(intent)
                    }
                    result.success(null)
                }
                "updateProgress" -> {
                    val args = call.arguments as? Map<*, *>
                    val isPlaying = args?.get("isPlaying") as? Boolean ?: false
                    val positionMs = (args?.get("positionMs") as? Number)?.toLong() ?: 0L
                    val durationMs = (args?.get("durationMs") as? Number)?.toLong() ?: 0L
                    val intent = Intent(this, PlaybackForegroundService::class.java).apply {
                        action = PlaybackForegroundService.ACTION_UPDATE_PROGRESS
                        putExtra(PlaybackForegroundService.EXTRA_IS_PLAYING, isPlaying)
                        putExtra(PlaybackForegroundService.EXTRA_POSITION_MS, positionMs)
                        putExtra(PlaybackForegroundService.EXTRA_DURATION_MS, durationMs)
                    }
                    startService(intent)
                    result.success(null)
                }
                "pollPending" -> {
                    val cmds = mutableListOf<String>()
                    while (true) {
                        val c = PlaybackForegroundService.pendingCommands.poll() ?: break
                        cmds.add(c)
                    }
                    val logs = mutableListOf<String>()
                    while (true) {
                        val l = PlaybackForegroundService.pendingLogs.poll() ?: break
                        logs.add(l)
                    }
                    result.success(mapOf("commands" to cmds, "logs" to logs))
                }
                "getAppVersion" -> {
                    try {
                        val pInfo = packageManager.getPackageInfo(packageName, 0)
                        result.success(pInfo.versionName ?: "")
                    } catch (_: Throwable) {
                        result.success("")
                    }
                }
                "setKeepScreenOn" -> {
                    val enabled = call.argument<Boolean>("enabled") ?: false
                    runOnUiThread {
                        if (enabled) {
                            window.addFlags(android.view.WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        } else {
                            window.clearFlags(android.view.WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        }
                    }
                    result.success(null)
                }
                "stop" -> {
                    stopService(Intent(this, PlaybackForegroundService::class.java))
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }


    override fun onPictureInPictureModeChanged(
        isInPictureInPictureMode: Boolean,
        newConfig: Configuration,
    ) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        mainHandler.post {
            pipChannel?.invokeMethod("onPipModeChanged", isInPictureInPictureMode)
        }
    }

    override fun onKeyDown(keyCode: Int, event: KeyEvent?): Boolean {
        if (interceptVolumeKeys &&
            (keyCode == KeyEvent.KEYCODE_VOLUME_UP || keyCode == KeyEvent.KEYCODE_VOLUME_DOWN)
        ) {
            val dir = if (keyCode == KeyEvent.KEYCODE_VOLUME_UP) "up" else "down"
            mainHandler.post {
                volumeKeyChannel?.invokeMethod("onVolumeKey", dir)
            }
            return true
        }
        return super.onKeyDown(keyCode, event)
    }

    private fun resolveDisplayName(uri: Uri): String {
        try {
            contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val idx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    if (idx >= 0) {
                        val name = cursor.getString(idx)
                        if (!name.isNullOrBlank()) return name
                    }
                }
            }
        } catch (_: Throwable) {
        }
        return uri.lastPathSegment ?: "EQ.txt"
    }

    @Suppress("DEPRECATION")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQ_PICK_EQ_FILE) {
            val pending = pendingEqPickResult
            pendingEqPickResult = null
            if (pending == null) return
            val uri = data?.data
            if (resultCode != Activity.RESULT_OK || uri == null) {
                pending.success(null)
                return
            }
            try {
                val maxEqBytes = 2 * 1024 * 1024
                val content = contentResolver.openInputStream(uri)?.use { input ->
                    val out = java.io.ByteArrayOutputStream()
                    val buf = ByteArray(8192)
                    var total = 0
                    while (true) {
                        val n = input.read(buf)
                        if (n <= 0) break
                        total += n
                        if (total > maxEqBytes) {
                            pending.error("FILE_TOO_LARGE", "EQ file exceeds 2 MB limit", null)
                            return
                        }
                        out.write(buf, 0, n)
                    }
                    out.toString(Charsets.UTF_8.name())
                }
                if (content == null) {
                    pending.error("READ_ERROR", "Unable to read selected file", null)
                } else {
                    pending.success(
                        mapOf(
                            "name" to resolveDisplayName(uri),
                            "content" to content,
                        ),
                    )
                }
            } catch (e: Throwable) {
                pending.error("READ_ERROR", e.message, null)
            }
        }
    }

    override fun onDestroy() {
        window.clearFlags(android.view.WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        PlaybackForegroundService.onMediaCommand = null
        PlaybackForegroundService.onDebugLog = null
        // 用户按返回键彻底退出 Activity 时（非屏幕旋转等配置重建），同步停止前台媒体服务，避免通知栏残留与时间继续走动
        if (isFinishing) {
            try {
                stopService(Intent(this, PlaybackForegroundService::class.java))
            } catch (_: Throwable) {
            }
        }
        mpvPlayerHandler?.dispose()
        mpvPlayerHandler = null
        media3AudioHandler?.dispose()
        media3AudioHandler = null
        musicCacheNativeHandler?.dispose()
        musicCacheNativeHandler = null
        comicDownscaleHandler?.dispose()
        comicDownscaleHandler = null
        nativeHttpProxyHandler?.dispose()
        nativeHttpProxyHandler = null
        nativeSmbAvioHandler?.dispose()
        nativeSmbAvioHandler = null
        pipChannel?.setMethodCallHandler(null)
        pipChannel = null
        volumeKeyChannel?.setMethodCallHandler(null)
        volumeKeyChannel = null
        eqFilePickerChannel?.setMethodCallHandler(null)
        eqFilePickerChannel = null
        pendingEqPickResult = null
        interceptVolumeKeys = false
        methodChannel?.setMethodCallHandler(null)
        methodChannel = null
        super.onDestroy()
    }
}
