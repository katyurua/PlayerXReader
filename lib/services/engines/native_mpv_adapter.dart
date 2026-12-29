import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../models/playback_settings.dart';
import '../../widgets/player_stats_overlay.dart';
import '../app_logger.dart';
import 'video_engine_adapter.dart';

/// 基于 Android 原生 `SurfaceView` + `libmpv` (`vo=gpu-next` / `libplacebo`) 的核心适配器。
///
/// 配合 `android/app/src/main/kotlin/.../NativeMpvPlatformView.kt` 与 `mpv-android` 原生 JNI 使用。
class NativeMpvEngineAdapter implements VideoEngineAdapter {
  @override
  VideoEngineCore get core => VideoEngineCore.nativeMpvGpuNext;

  MethodChannel? _channel;
  Timer? _pollTimer;

  final _posCtrl = StreamController<Duration>.broadcast();
  final _durCtrl = StreamController<Duration>.broadcast();
  final _bufCtrl = StreamController<Duration>.broadcast();
  final _playCtrl = StreamController<bool>.broadcast();
  final _bufferingCtrl = StreamController<bool>.broadcast();
  final _doneCtrl = StreamController<bool>.broadcast();
  final _tracksCtrl = StreamController<EngineTracksState>.broadcast();

  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  Duration _buffer = Duration.zero;
  bool _isPlaying = false;
  bool _available = false;
  EngineTracksState _tracks = const EngineTracksState();

  bool get isAvailable => _available;

  @override
  Stream<Duration> get positionStream => _posCtrl.stream;
  @override
  Stream<Duration> get durationStream => _durCtrl.stream;
  @override
  Stream<Duration> get bufferStream => _bufCtrl.stream;
  @override
  Stream<bool> get playingStream => _playCtrl.stream;
  @override
  Stream<bool> get bufferingStream => _bufferingCtrl.stream;
  @override
  Stream<bool> get completedStream => _doneCtrl.stream;
  @override
  Stream<EngineTracksState> get tracksStream => _tracksCtrl.stream;

  @override
  Duration get position => _position;
  @override
  Duration get duration => _duration;
  @override
  Duration get buffer => _buffer;
  @override
  bool get isPlaying => _isPlaying;
  @override
  EngineTracksState get tracks => _tracks;

  void _onPlatformViewCreated(int viewId) {
    _channel = MethodChannel('com.katyurua.playerxreader/native_mpv_$viewId');
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      _pollState();
    });
    _checkAvailability();
  }

  Future<void> _checkAvailability() async {
    try {
      final ok = await _channel?.invokeMethod<bool>('isAvailable');
      _available = ok ?? false;
      AppLogger.instance.log(
        'ENGINE',
        '[native-gpu-next] PlatformView ready, available=$_available',
      );
    } catch (e) {
      _available = false;
      AppLogger.instance.log('ENGINE', '[native-gpu-next] probe failed: $e');
    }
  }

  Future<void> _pollState() async {
    final ch = _channel;
    if (ch == null || !_available) return;
    try {
      final map = await ch.invokeMethod<Map<dynamic, dynamic>>(
        'getPropertiesBatch',
        {
          'keys': const [
            'time-pos',
            'duration',
            'demuxer-cache-time',
            'pause',
            'paused-for-cache',
            'eof-reached',
          ],
        },
      );
      if (map == null) return;
      final tPos = double.tryParse('${map['time-pos'] ?? ''}');
      final dur = double.tryParse('${map['duration'] ?? ''}');
      final buf = double.tryParse('${map['demuxer-cache-time'] ?? ''}');
      final paused = '${map['pause'] ?? ''}' == 'yes';
      final buffering = '${map['paused-for-cache'] ?? ''}' == 'yes';
      final eof = '${map['eof-reached'] ?? ''}' == 'yes';

      if (tPos != null && tPos >= 0) {
        _position = Duration(milliseconds: (tPos * 1000).round());
        _posCtrl.add(_position);
      }
      if (dur != null && dur > 0) {
        _duration = Duration(milliseconds: (dur * 1000).round());
        _durCtrl.add(_duration);
      }
      if (buf != null && buf >= 0) {
        _buffer = Duration(milliseconds: (buf * 1000).round());
        _bufCtrl.add(_buffer);
      }
      _isPlaying = !paused;
      _playCtrl.add(_isPlaying);
      _bufferingCtrl.add(buffering);
      if (eof) _doneCtrl.add(true);
    } catch (_) {}
  }

  @override
  Future<void> initialize({
    required bool useHardwareDecode,
    required PlaybackSettings settings,
  }) async {
    await setHardwareDecode(useHardwareDecode);
    await _channel?.invokeMethod('setProperty', {
      'key': 'cache-secs',
      'value': '${settings.cacheSeconds}',
    });
    if (settings.bufferSizeMb > 0) {
      await _channel?.invokeMethod('setProperty', {
        'key': 'demuxer-max-bytes',
        'value': '${settings.bufferSizeMb * 1024 * 1024}',
      });
    }
  }

  @override
  Future<void> open(String uri, {Duration start = Duration.zero}) async {
    await _channel?.invokeMethod('open', {
      'uri': uri,
      'startMs': start.inMilliseconds,
    });
  }

  @override
  Future<void> play() async {
    await _channel?.invokeMethod('play');
    _isPlaying = true;
    _playCtrl.add(true);
  }

  @override
  Future<void> pause() async {
    await _channel?.invokeMethod('pause');
    _isPlaying = false;
    _playCtrl.add(false);
  }

  @override
  Future<void> playOrPause() => _isPlaying ? pause() : play();

  @override
  Future<void> stop() async {
    await _channel?.invokeMethod('command', {
      'args': const ['stop'],
    });
  }

  @override
  Future<void> seek(Duration position) async {
    await _channel?.invokeMethod('seek', {
      'positionMs': position.inMilliseconds,
    });
  }

  @override
  Future<void> setRate(double rate, {bool flushOnReset = false}) async {
    final skip = rate >= 6.0
        ? 'nonkey'
        : (rate >= 4.0 ? 'bidir' : (rate >= 2.5 ? 'nonref' : 'default'));
    final drop = rate >= 2.5 ? 'decoder+vo' : 'vo';
    await _channel?.invokeMethod('setProperty', {'key': 'vd-lavc-skipframe', 'value': skip});
    await _channel?.invokeMethod('setProperty', {'key': 'framedrop', 'value': drop});
    await _channel?.invokeMethod('setProperty', {'key': 'speed', 'value': rate.toStringAsFixed(2)});
  }

  @override
  Future<String> setHardwareDecode(bool enabled, {String? reloadUri}) async {
    await _channel?.invokeMethod('setProperty', {
      'key': 'hwdec',
      'value': enabled ? kMediaKitHwdecFallback : 'no',
    });
    final res = await _channel?.invokeMethod<Map<dynamic, dynamic>>(
      'getPropertiesBatch',
      {'keys': const ['hwdec-current']},
    );
    return '${res?['hwdec-current'] ?? '-'}';
  }

  static const String kMediaKitHwdecFallback = 'mediacodec,mediacodec-copy,auto-safe';

  @override
  Future<void> setAudioTrack(String trackId) async {
    await _channel?.invokeMethod('setProperty', {'key': 'aid', 'value': trackId});
  }

  @override
  Future<void> setSubtitleTrack(String trackId) async {
    await _channel?.invokeMethod('setProperty', {'key': 'sid', 'value': trackId});
  }

  @override
  Future<void> addExternalSubtitle(
    String uri, {
    String? title,
    String? language,
  }) async {
    await _channel?.invokeMethod('command', {
      'args': ['sub-add', uri, 'select', title ?? '', language ?? ''],
    });
  }

  @override
  Future<void> setAudioFilter(String filterExpr) async {
    await _channel?.invokeMethod('setProperty', {'key': 'af', 'value': filterExpr});
  }

  @override
  Future<void> setVideoEnabled(bool enabled) async {
    await _channel?.invokeMethod('setProperty', {
      'key': 'vid',
      'value': enabled ? 'auto' : 'no',
    });
  }

  @override
  Future<PlayerStatsSnapshot> collectStats({
    required String fallbackFileName,
    required double uiSpeed,
    required bool useHardwareDecode,
    required String Function(Duration) formatDuration,
  }) async {
    return buildNativeMpvStatsSnapshot(
      channel: _channel,
      fallbackFileName: fallbackFileName,
      uiSpeed: uiSpeed,
      position: _position,
      duration: _duration,
      buffer: _buffer,
      useHardwareDecode: useHardwareDecode,
      formatDuration: formatDuration,
    );
  }

  @override
  Widget buildVideoView({
    required BoxFit fit,
    required Color backgroundColor,
  }) {
    return ColoredBox(
      color: backgroundColor,
      child: AndroidView(
        viewType: 'com.katyurua.playerxreader/native_mpv_view',
        onPlatformViewCreated: _onPlatformViewCreated,
      ),
    );
  }

  @override
  Future<void> dispose() async {
    _pollTimer?.cancel();
    _pollTimer = null;
    await Future.wait([
      _posCtrl.close(),
      _durCtrl.close(),
      _bufCtrl.close(),
      _playCtrl.close(),
      _bufferingCtrl.close(),
      _doneCtrl.close(),
      _tracksCtrl.close(),
    ]);
  }
}

/// 并发从原生 mpv-android JNI 批量采集统计快照。
Future<PlayerStatsSnapshot> buildNativeMpvStatsSnapshot({
  required MethodChannel? channel,
  required String fallbackFileName,
  required double uiSpeed,
  required Duration position,
  required Duration duration,
  required Duration buffer,
  required bool useHardwareDecode,
  required String Function(Duration) formatDuration,
}) async {
  Map<String, String> p = {};
  if (channel != null) {
    try {
      final res = await channel.invokeMethod<Map<dynamic, dynamic>>(
        'getPropertiesBatch',
        {
          'keys': const [
            'filename',
            'file-format',
            'video-codec',
            'hwdec-current',
            'video-params/w',
            'video-params/h',
            'estimated-vf-fps',
            'container-fps',
            'video-bitrate',
            'audio-codec',
            'audio-bitrate',
            'demuxer-cache-duration',
            'cache-speed',
            'avsync',
            'frame-drop-count',
            'decoder-frame-drop-count',
            'vd-lavc-skipframe',
            'framedrop',
            'current-vo',
            'current-ao',
          ],
        },
      );
      if (res != null) {
        p = res.map((k, v) => MapEntry('$k', '${v ?? ''}'));
      }
    } catch (_) {}
  }

  final hwCur = p['hwdec-current'] ?? '';
  final hwActive = hwCur.isNotEmpty && hwCur != 'no';
  return PlayerStatsSnapshot.simple(
    titleLine: (p['filename']?.isNotEmpty == true) ? p['filename']! : fallbackFileName,
    engineBadge: 'native-gpu-next',
    hwBadge: hwActive ? 'HW: $hwCur' : (useHardwareDecode ? 'SW (回退)' : 'SW'),
    isHwActive: hwActive,
    speedBadge: uiSpeed >= 2.5 ? '${uiSpeed}x (跳帧)' : '${uiSpeed}x',
    isFrameSkipActive: uiSpeed >= 2.5,
    fileSummary: '${p['file-format'] ?? '-'} · ${formatDuration(position)} / ${formatDuration(duration)}',
    videoSummary: '${p['video-codec'] ?? '-'} · ${p['video-params/w'] ?? '-'}x${p['video-params/h'] ?? '-'} · 输出 ${p['estimated-vf-fps'] ?? '-'} fps (源 ${p['container-fps'] ?? '-'})',
    syncSummary: 'A/V ${p['avsync'] ?? '-'} · skip ${p['vd-lavc-skipframe'] ?? '-'} · drop ${p['framedrop'] ?? '-'}',
    dropSummary: 'VO ${p['frame-drop-count'] ?? '-'} / Dec ${p['decoder-frame-drop-count'] ?? '-'}',
    cacheSummary: '缓冲 ${p['demuxer-cache-duration'] ?? '-'}s · 速度 ${p['cache-speed'] ?? '-'} B/s · 进度 ${formatDuration(buffer)}',
    audioSummary: '${p['audio-codec'] ?? '-'} · ${p['audio-bitrate'] ?? '-'} bps · AO ${p['current-ao'] ?? '-'}',
    voSummary: 'VO: ${p['current-vo'] ?? 'gpu-next'} (SurfaceView)',
  );
}
