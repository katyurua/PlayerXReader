package com.katyurua.playerxreader

import android.content.Intent
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    companion object {
        private const val CHANNEL = "com.katyurua.playerxreader/bg_playback"
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private var methodChannel: MethodChannel? = null
    private var comicDownscaleHandler: ComicDownscaleHandler? = null
    private var nativeSmbAvioHandler: NativeSmbAvioHandler? = null
    private var nativeHttpProxyHandler: NativeHttpProxyHandler? = null
    private var media3AudioHandler: Media3AudioHandler? = null
    private var musicCacheNativeHandler: MusicCacheNativeHandler? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        nativeSmbAvioHandler = NativeSmbAvioHandler(
            applicationContext,
            flutterEngine.dartExecutor.binaryMessenger,
        )
        comicDownscaleHandler = ComicDownscaleHandler(flutterEngine.dartExecutor.binaryMessenger)
        musicCacheNativeHandler = MusicCacheNativeHandler(flutterEngine.dartExecutor.binaryMessenger)
        nativeHttpProxyHandler = NativeHttpProxyHandler(
            flutterEngine.dartExecutor.binaryMessenger,
            nativeSmbAvioHandler!!,
        )
        media3AudioHandler = Media3AudioHandler(
            applicationContext,
            flutterEngine.dartExecutor.binaryMessenger,
        )
        flutterEngine.platformViewsController.registry.registerViewFactory(
            "com.katyurua.playerxreader/native_mpv_view",
            NativeMpvPlatformViewFactory(flutterEngine.dartExecutor.binaryMessenger),
        )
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
                "restartApp" -> {
                    try {
                        val launchIntent = packageManager.getLaunchIntentForPackage(packageName)
                        val component = launchIntent?.component
                        if (component != null) {
                            val restartIntent = Intent.makeRestartActivityTask(component)
                            restartIntent.addFlags(
                                Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK
                            )
                            startActivity(restartIntent)
                            result.success(true)
                            finishAffinity()
                            mainHandler.postDelayed({
                                Runtime.getRuntime().exit(0)
                            }, 120L)
                        } else {
                            result.success(false)
                        }
                    } catch (_: Throwable) {
                        result.success(false)
                    }
                }
                "stop" -> {
                    stopService(Intent(this, PlaybackForegroundService::class.java))
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    override fun onDestroy() {
        PlaybackForegroundService.onMediaCommand = null
        PlaybackForegroundService.onDebugLog = null
        media3AudioHandler?.dispose()
        media3AudioHandler = null
        musicCacheNativeHandler?.dispose()
        musicCacheNativeHandler = null
        nativeSmbAvioHandler?.dispose()
        nativeSmbAvioHandler = null
        methodChannel?.setMethodCallHandler(null)
        methodChannel = null
        super.onDestroy()
    }
}
