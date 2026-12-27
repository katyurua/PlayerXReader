import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import 'app_logger.dart';

/// Android 原生 Media3 (ExoPlayer) 纯音频播放服务。
///
/// 仅用于音频播放，视频继续使用 mpv (`media_kit`)。
/// 底层使用 `DefaultLoadControl` 大缓冲 + `WAKE_MODE_NETWORK` + 原生 `AudioFocus`，
/// 解决 Android 10 等系统切后台后音频卡顿、断续问题。
class Media3AudioService {
  Media3AudioService._();
  static final Media3AudioService instance = Media3AudioService._();

  static const MethodChannel _channel =
      MethodChannel('com.katyurua.playerxreader/media3_audio');

  bool _initialized = false;

  bool _isPlaying = false;
  bool _isBuffering = false;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;

  final _playingCtrl = StreamController<bool>.broadcast();
  final _bufferingCtrl = StreamController<bool>.broadcast();
  final _positionCtrl = StreamController<Duration>.broadcast();
  final _durationCtrl = StreamController<Duration>.broadcast();
  final _completedCtrl = StreamController<bool>.broadcast();
  final _errorCtrl = StreamController<String>.broadcast();

  bool get isSupported => Platform.isAndroid;
  bool get isPlaying => _isPlaying;
  bool get isBuffering => _isBuffering;
  Duration get position => _position;
  Duration get duration => _duration;

  Stream<bool> get playingStream => _playingCtrl.stream;
  Stream<bool> get bufferingStream => _bufferingCtrl.stream;
  Stream<Duration> get positionStream => _positionCtrl.stream;
  Stream<Duration> get durationStream => _durationCtrl.stream;
  Stream<bool> get completedStream => _completedCtrl.stream;
  Stream<String> get errorStream => _errorCtrl.stream;

  void _ensureInit() {
    if (_initialized || !Platform.isAndroid) return;
    _initialized = true;
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'onStateChanged':
          final map = call.arguments as Map<dynamic, dynamic>?;
          if (map == null) return;
          final playing = map['playing'] == true;
          final buffering = map['buffering'] == true;
          final posMs = (map['positionMs'] as num?)?.toInt() ?? 0;
          final durMs = (map['durationMs'] as num?)?.toInt() ?? 0;
          final pos = Duration(milliseconds: posMs);
          final dur = Duration(milliseconds: durMs);

          if (playing != _isPlaying) {
            _isPlaying = playing;
            _playingCtrl.add(playing);
          }
          if (buffering != _isBuffering) {
            _isBuffering = buffering;
            _bufferingCtrl.add(buffering);
          }
          _position = pos;
          _positionCtrl.add(pos);
          if (dur != _duration) {
            _duration = dur;
            _durationCtrl.add(dur);
          }
          break;
        case 'onCompleted':
          AppLogger.instance.log('MEDIA3', '音频播放自然结束');
          _completedCtrl.add(true);
          break;
        case 'onError':
          final msg = call.arguments as String? ?? 'unknown error';
          AppLogger.instance.log('MEDIA3', '播放错误: $msg');
          _errorCtrl.add(msg);
          break;
      }
    });
  }

  Future<void> open(
    String uri, {
    Duration startPosition = Duration.zero,
    bool playWhenReady = true,
    double? volume,
    double? speed,
  }) async {
    if (!Platform.isAndroid) return;
    _ensureInit();
    _position = startPosition;
    _duration = Duration.zero;
    _isBuffering = true;
    _bufferingCtrl.add(true);
    AppLogger.instance.log(
      'MEDIA3',
      '打开音频: uri=$uri start=${startPosition.inMilliseconds}ms',
    );
    await _channel.invokeMethod('open', {
      'uri': uri,
      'startPosMs': startPosition.inMilliseconds,
      'playWhenReady': playWhenReady,
      if (volume != null) 'volume': volume,
      if (speed != null) 'speed': speed,
    });
  }

  Future<void> play() async {
    if (!Platform.isAndroid) return;
    _ensureInit();
    await _channel.invokeMethod('play');
  }

  Future<void> pause() async {
    if (!Platform.isAndroid) return;
    _ensureInit();
    await _channel.invokeMethod('pause');
  }

  Future<void> togglePlayPause() async {
    if (!Platform.isAndroid) return;
    _ensureInit();
    await _channel.invokeMethod('togglePlayPause');
  }

  Future<void> seek(Duration target) async {
    if (!Platform.isAndroid) return;
    _ensureInit();
    final clamped = target.isNegative ? Duration.zero : target;
    _position = clamped;
    _positionCtrl.add(clamped);
    await _channel.invokeMethod('seek', {
      'positionMs': clamped.inMilliseconds,
    });
  }

  Future<void> setVolume(double volume) async {
    if (!Platform.isAndroid) return;
    _ensureInit();
    await _channel.invokeMethod('setVolume', {'volume': volume.clamp(0.0, 1.0)});
  }

  Future<void> setSpeed(double speed) async {
    if (!Platform.isAndroid) return;
    _ensureInit();
    await _channel.invokeMethod('setSpeed', {'speed': speed.clamp(0.25, 4.0)});
  }

  Future<void> stop() async {
    if (!Platform.isAndroid) return;
    _ensureInit();
    _isPlaying = false;
    _isBuffering = false;
    _playingCtrl.add(false);
    _bufferingCtrl.add(false);
    await _channel.invokeMethod('stop');
  }

  Future<void> release() async {
    if (!Platform.isAndroid) return;
    _ensureInit();
    _isPlaying = false;
    _isBuffering = false;
    _playingCtrl.add(false);
    _bufferingCtrl.add(false);
    await _channel.invokeMethod('release');
  }
}
