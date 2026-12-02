import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';

import 'app_logger.dart';

/// 后台媒体播放控制服务（通过原生 Android ForegroundService + MediaSession 实现）。
///
/// 支持锁屏/切出应用继续播放、WakeLock 保活、进度条拖动以及通知栏/锁屏控制按钮联动。
class BackgroundPlaybackService {
  BackgroundPlaybackService._();

  static final BackgroundPlaybackService instance =
      BackgroundPlaybackService._();

  static const MethodChannel _channel =
      MethodChannel('com.katyurua.playerxreader/bg_playback');

  bool _initialized = false;
  bool _notifRequested = false;
  bool _isRunning = false;

  void Function(String command)? _commandHandler;

  void setCommandHandler(void Function(String command)? handler) {
    _ensureInit();
    _commandHandler = handler;
  }

  void _ensureInit() {
    if (_initialized) return;
    _initialized = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onMediaCommand') {
        final cmd = call.arguments as String?;
        if (cmd != null) {
          _commandHandler?.call(cmd);
        }
      } else if (call.method == 'onBgLog') {
        final msg = call.arguments as String?;
        if (msg != null) {
          AppLogger.instance.log('BG_NATIVE', msg);
        }
      }
    });
  }

  Future<void> _ensureNotificationPermission() async {
    if (!Platform.isAndroid || _notifRequested) return;
    _notifRequested = true;
    try {
      final status = await Permission.notification.status;
      if (status.isDenied) {
        await Permission.notification.request();
      }
    } catch (_) {}
  }

  /// 将封面图缩小到适合通知栏 / Binder 传输的尺寸，防止大图触发 TransactionTooLargeException。
  Future<Uint8List?> _prepareNotificationArtwork(Uint8List? raw) async {
    if (raw == null || raw.isEmpty) return null;
    if (raw.length <= 180 * 1024) return raw;
    try {
      final codec = await ui.instantiateImageCodec(raw, targetWidth: 256);
      final frame = await codec.getNextFrame();
      final byteData =
          await frame.image.toByteData(format: ui.ImageByteFormat.png);
      frame.image.dispose();
      codec.dispose();
      final out = byteData?.buffer.asUint8List();
      if (out != null && out.length <= 350 * 1024) {
        return out;
      }
    } catch (_) {}
    return null;
  }

  Future<void> startOrUpdate({
    required String title,
    required String subtitle,
    required bool isPlaying,
    required int positionMs,
    required int durationMs,
    Uint8List? artwork,
    bool includeArtwork = true,
  }) async {
    if (!Platform.isAndroid) return;
    _ensureInit();
    await _ensureNotificationPermission();
    final Map<String, dynamic> args = {
      'title': title,
      'subtitle': subtitle,
      'isPlaying': isPlaying,
      'positionMs': positionMs,
      'durationMs': durationMs,
    };
    if (includeArtwork) {
      args['artwork'] = await _prepareNotificationArtwork(artwork);
    }
    try {
      await _channel.invokeMethod('startOrUpdate', args);
      _isRunning = true;
    } catch (_) {}
  }


  Future<void> updateProgress({
    required bool isPlaying,
    required int positionMs,
    required int durationMs,
  }) async {
    if (!Platform.isAndroid || !_isRunning) return;
    try {
      await _channel.invokeMethod('updateProgress', {
        'isPlaying': isPlaying,
        'positionMs': positionMs,
        'durationMs': durationMs,
      });
    } catch (_) {}
  }

  Future<void> stop() async {
    if (!Platform.isAndroid || !_isRunning) return;
    _isRunning = false;
    try {
      await _channel.invokeMethod('stop');
    } catch (_) {}
  }
}
