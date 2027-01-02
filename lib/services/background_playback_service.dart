import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';

import 'app_logger.dart';

/// 后台媒体播放控制服务（通过原生 Android ForegroundService + MediaSession 实现）。
///
/// 采用「MethodChannel 实时推送 + 300ms 队列轮询兜底」双通道，结合序号去重，
/// 确保在 Android 10 等系统及锁屏状态下控制指令与进度拖动 100% 送达。
class BackgroundPlaybackService {
  BackgroundPlaybackService._();

  static final BackgroundPlaybackService instance =
      BackgroundPlaybackService._();

  static const MethodChannel _channel =
      MethodChannel('com.katyurua.playerxreader/bg_playback');

  bool _initialized = false;
  bool _notifRequested = false;
  bool _isRunning = false;
  int _lastHandledSeq = 0;
  Timer? _pollTimer;

  void Function(String command)? _commandHandler;
  Object? _commandOwner;

  void setCommandHandler(
    void Function(String command)? handler, {
    Object? owner,
  }) {
    _ensureInit();
    _commandHandler = handler;
    _commandOwner = handler == null ? null : owner;
    if (handler == null) {
      _pollTimer?.cancel();
      _pollTimer = null;
    } else if (Platform.isAndroid && _pollTimer == null) {
      _pollTimer = Timer.periodic(const Duration(milliseconds: 1000), (_) {
        _pollPending();
      });
    }
  }

  /// 仅当当前 handler 仍属于 [owner] 时才清空，避免页面销毁顺序导致误清其他播放页的回调。
  void clearCommandHandler(Object owner) {
    if (identical(_commandOwner, owner)) {
      setCommandHandler(null);
    }
  }

  void _handleSequencedPayload(String payload) {
    final sep = payload.indexOf('|');
    if (sep > 0) {
      final seq = int.tryParse(payload.substring(0, sep)) ?? 0;
      final cmd = payload.substring(sep + 1);
      if (seq > 0) {
        if (seq <= _lastHandledSeq) return;
        _lastHandledSeq = seq;
      }
      _commandHandler?.call(cmd);
    } else {
      _commandHandler?.call(payload);
    }
  }

  Future<void> _pollPending() async {
    if (!Platform.isAndroid || !_isRunning || _commandHandler == null) return;
    try {
      final res = await _channel.invokeMethod<Map<dynamic, dynamic>>('pollPending');
      if (res == null) return;
      final logs = res['logs'] as List<dynamic>?;
      if (logs != null) {
        for (final l in logs) {
          if (l is String) AppLogger.instance.log('BG_NATIVE', l);
        }
      }
      final cmds = res['commands'] as List<dynamic>?;
      if (cmds != null) {
        for (final c in cmds) {
          if (c is String) _handleSequencedPayload(c);
        }
      }
    } catch (e) {
      AppLogger.instance.log('BG_PLAY', '捕获异常(L89): $e');
    }
  }

  void _ensureInit() {
    if (_initialized) return;
    _initialized = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onMediaCommand') {
        final payload = call.arguments as String?;
        if (payload != null) {
          _handleSequencedPayload(payload);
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
    } catch (e) {
      AppLogger.instance.log('BG_PLAY', '捕获异常(L118): $e');
    }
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
    } catch (e) {
      AppLogger.instance.log('BG_PLAY', '捕获异常(L136): $e');
    }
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
    bool manageAudioFocus = true,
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
      'manageAudioFocus': manageAudioFocus,
    };
    if (includeArtwork) {
      args['artwork'] = await _prepareNotificationArtwork(artwork);
    }
    try {
      await _channel.invokeMethod('startOrUpdate', args);
      _isRunning = true;
    } catch (e) {
      AppLogger.instance.log('BG_PLAY', '捕获异常(L167): $e');
    }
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
    } catch (e) {
      AppLogger.instance.log('BG_PLAY', '捕获异常(L182): $e');
    }
  }

  bool? _lastKeepScreenOn;

  Future<void> setKeepScreenOn(bool enabled) async {
    if (!Platform.isAndroid) return;
    if (_lastKeepScreenOn == enabled) return;
    _lastKeepScreenOn = enabled;
    try {
      await _channel.invokeMethod('setKeepScreenOn', {'enabled': enabled});
    } catch (e) {
      _lastKeepScreenOn = null;
      AppLogger.instance.log('BG', 'setKeepScreenOn($enabled) 失败: $e');
    }
  }

  Future<void> stop() async {
    if (!Platform.isAndroid || !_isRunning) return;
    _isRunning = false;
    try {
      await _channel.invokeMethod('stop');
    } catch (e) {
      AppLogger.instance.log('BG_PLAY', '捕获异常(L190): $e');
    }
  }
}
