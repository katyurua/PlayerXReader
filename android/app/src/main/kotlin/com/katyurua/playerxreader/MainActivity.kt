package com.katyurua.playerxreader

import android.content.Intent
import android.os.Build
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    companion object {
        private const val CHANNEL = "com.katyurua.playerxreader/bg_playback"
    }

    private var methodChannel: MethodChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
        methodChannel = channel

        PlaybackForegroundService.onMediaCommand = { cmd ->
            runOnUiThread {
                methodChannel?.invokeMethod("onMediaCommand", cmd)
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

                    val intent = Intent(this, PlaybackForegroundService::class.java).apply {
                        action = PlaybackForegroundService.ACTION_UPDATE
                        putExtra(PlaybackForegroundService.EXTRA_TITLE, title)
                        putExtra(PlaybackForegroundService.EXTRA_SUBTITLE, subtitle)
                        putExtra(PlaybackForegroundService.EXTRA_IS_PLAYING, isPlaying)
                        putExtra(PlaybackForegroundService.EXTRA_POSITION_MS, positionMs)
                        putExtra(PlaybackForegroundService.EXTRA_DURATION_MS, durationMs)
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
        methodChannel?.setMethodCallHandler(null)
        methodChannel = null
        super.onDestroy()
    }
}
