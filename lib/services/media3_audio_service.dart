import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import 'app_logger.dart';

/// Media3 (ExoPlayer) 当前音频轨解码与输出链路快照。
class Media3AudioFormat {
  final String mimeType;
  final String codecs;
  final int sampleRate;
  final int channelCount;
  final int bitDepth;
  final String pcmEncoding;
  final int bitrate;
  final int audioSessionId;
  final double appliedGainDb;
  final bool loudnessEnhancerActive;
  final bool gaplessEnabled;
  final int crossfadeMs;
  final int fadeOnPlayPauseMs;

  const Media3AudioFormat({
    this.mimeType = '',
    this.codecs = '',
    this.sampleRate = 0,
    this.channelCount = 0,
    this.bitDepth = 0,
    this.pcmEncoding = '',
    this.bitrate = 0,
    this.audioSessionId = 0,
    this.appliedGainDb = 0.0,
    this.loudnessEnhancerActive = false,
    this.gaplessEnabled = true,
    this.crossfadeMs = 0,
    this.fadeOnPlayPauseMs = 120,
  });

  factory Media3AudioFormat.fromMap(Map<dynamic, dynamic> map) {
    return Media3AudioFormat(
      mimeType: map['mimeType'] as String? ?? '',
      codecs: map['codecs'] as String? ?? '',
      sampleRate: (map['sampleRate'] as num?)?.toInt() ?? 0,
      channelCount: (map['channelCount'] as num?)?.toInt() ?? 0,
      bitDepth: (map['bitDepth'] as num?)?.toInt() ?? 0,
      pcmEncoding: map['pcmEncoding'] as String? ?? '',
      bitrate: (map['bitrate'] as num?)?.toInt() ?? 0,
      audioSessionId: (map['audioSessionId'] as num?)?.toInt() ?? 0,
      appliedGainDb: (map['appliedGainDb'] as num?)?.toDouble() ?? 0.0,
      loudnessEnhancerActive: map['loudnessEnhancerActive'] == true,
      gaplessEnabled: map['gaplessEnabled'] != false,
      crossfadeMs: (map['crossfadeMs'] as num?)?.toInt() ?? 0,
      fadeOnPlayPauseMs: (map['fadeOnPlayPauseMs'] as num?)?.toInt() ?? 120,
    );
  }

  String get codecLabel {
    final m = mimeType.toLowerCase();
    if (m.contains('flac')) return 'FLAC';
    if (m.contains('alac')) return 'ALAC';
    if (m.contains('opus')) return 'Opus';
    if (m.contains('vorbis')) return 'Vorbis';
    if (m.contains('mpeg')) return 'MP3';
    if (m.contains('mp4a')) return 'AAC';
    if (m.contains('ac3')) return 'AC-3';
    if (m.contains('eac3')) return 'E-AC-3';
    if (m.contains('wav') || m == 'audio/raw') return 'PCM / WAV';
    if (m.contains('dsf') || m.contains('dsd')) return 'DSD';
    if (codecs.trim().isNotEmpty) return codecs.toUpperCase();
    if (mimeType.trim().isNotEmpty) return mimeType.replaceFirst('audio/', '').toUpperCase();
    return '未知';
  }

  String get sampleRateLabel {
    if (sampleRate <= 0) return '未知';
    if (sampleRate % 1000 == 0) return '${sampleRate ~/ 1000} kHz';
    return '${(sampleRate / 1000).toStringAsFixed(1)} kHz';
  }

  String get bitDepthLabel {
    if (pcmEncoding.isNotEmpty) return pcmEncoding;
    if (bitDepth > 0) return '$bitDepth-bit';
    return '未上报（有损或容器未声明）';
  }

  String get channelLabel {
    switch (channelCount) {
      case 1:
        return '单声道 (1.0)';
      case 2:
        return '立体声 (2.0)';
      case 6:
        return '5.1 声道';
      case 8:
        return '7.1 声道';
      default:
        return channelCount > 0 ? '$channelCount 声道' : '未知';
    }
  }

  String get bitrateLabel {
    if (bitrate <= 0) return '未知';
    return '${(bitrate / 1000).round()} kbps';
  }

  String get gainLabel {
    if (appliedGainDb.abs() < 0.01) return '0.00 dB';
    final sign = appliedGainDb > 0 ? '+' : '';
    return '$sign${appliedGainDb.toStringAsFixed(2)} dB';
  }
}

class Media3TrackTransition {
  final String? mediaId;
  final String reason;

  const Media3TrackTransition({this.mediaId, required this.reason});
}

/// Android 原生 Media3 (ExoPlayer) 纯音频播放服务。
///
/// 仅用于音频播放，视频继续使用 mpv (`media_kit`)。
/// 支持响度增益（负增益线性衰减 + 正增益 LoudnessEnhancer）、
/// Gapless 无缝队列、等功率交叉淡入淡出及实时音频链路格式回传。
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
  Media3AudioFormat _audioFormat = const Media3AudioFormat();

  final _playingCtrl = StreamController<bool>.broadcast();
  final _bufferingCtrl = StreamController<bool>.broadcast();
  final _positionCtrl = StreamController<Duration>.broadcast();
  final _durationCtrl = StreamController<Duration>.broadcast();
  final _completedCtrl = StreamController<bool>.broadcast();
  final _errorCtrl = StreamController<String>.broadcast();
  final _audioFormatCtrl = StreamController<Media3AudioFormat>.broadcast();
  final _transitionCtrl = StreamController<Media3TrackTransition>.broadcast();

  bool get isSupported => Platform.isAndroid;
  bool get isPlaying => _isPlaying;
  bool get isBuffering => _isBuffering;
  Duration get position => _position;
  Duration get duration => _duration;
  Media3AudioFormat get audioFormat => _audioFormat;

  Stream<bool> get playingStream => _playingCtrl.stream;
  Stream<bool> get bufferingStream => _bufferingCtrl.stream;
  Stream<Duration> get positionStream => _positionCtrl.stream;
  Stream<Duration> get durationStream => _durationCtrl.stream;
  Stream<bool> get completedStream => _completedCtrl.stream;
  Stream<String> get errorStream => _errorCtrl.stream;
  Stream<Media3AudioFormat> get audioFormatStream => _audioFormatCtrl.stream;
  Stream<Media3TrackTransition> get mediaItemTransitionStream => _transitionCtrl.stream;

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
        case 'onAudioFormatChanged':
          final map = call.arguments as Map<dynamic, dynamic>?;
          if (map == null) return;
          final fmt = Media3AudioFormat.fromMap(map);
          _audioFormat = fmt;
          _audioFormatCtrl.add(fmt);
          AppLogger.instance.log(
            'MEDIA3',
            '音频链路更新: ${fmt.codecLabel} · ${fmt.sampleRateLabel} · ${fmt.bitDepthLabel} · 增益=${fmt.gainLabel} (enhancer=${fmt.loudnessEnhancerActive})',
          );
          break;
        case 'onMediaItemTransition':
          final map = call.arguments as Map<dynamic, dynamic>?;
          final mediaId = map?['mediaId'] as String?;
          final reason = map?['reason'] as String? ?? 'auto';
          AppLogger.instance.log(
            'MEDIA3',
            '曲目无缝切换: reason=$reason mediaId=$mediaId',
          );
          _transitionCtrl.add(
            Media3TrackTransition(mediaId: mediaId, reason: reason),
          );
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
    String? mediaId,
    Duration startPosition = Duration.zero,
    bool playWhenReady = true,
    double gainDb = 0.0,
    double? speed,
    bool? gaplessEnabled,
    int? crossfadeMs,
    int? fadeOnPlayPauseMs,
  }) async {
    if (!Platform.isAndroid) return;
    _ensureInit();
    _position = startPosition;
    _duration = Duration.zero;
    _isBuffering = true;
    _bufferingCtrl.add(true);
    AppLogger.instance.log(
      'MEDIA3',
      '打开音频: mediaId=$mediaId uri=$uri start=${startPosition.inMilliseconds}ms gain=${gainDb.toStringAsFixed(2)}dB gapless=$gaplessEnabled crossfade=${crossfadeMs}ms',
    );
    await _channel.invokeMethod('open', {
      'uri': uri,
      if (mediaId != null) 'mediaId': mediaId,
      'startPosMs': startPosition.inMilliseconds,
      'playWhenReady': playWhenReady,
      'gainDb': gainDb,
      if (speed != null) 'speed': speed,
      if (gaplessEnabled != null) 'gaplessEnabled': gaplessEnabled,
      if (crossfadeMs != null) 'crossfadeMs': crossfadeMs,
      if (fadeOnPlayPauseMs != null) 'fadeOnPlayPauseMs': fadeOnPlayPauseMs,
    });
  }

  Future<void> setNextMediaItem({
    String? uri,
    String? mediaId,
    double gainDb = 0.0,
  }) async {
    if (!Platform.isAndroid) return;
    _ensureInit();
    await _channel.invokeMethod('setNextMediaItem', {
      'uri': uri,
      'mediaId': mediaId,
      'gainDb': gainDb,
    });
  }

  Future<void> configurePlaybackOptions({
    bool? gaplessEnabled,
    int? crossfadeMs,
    int? fadeOnPlayPauseMs,
  }) async {
    if (!Platform.isAndroid) return;
    _ensureInit();
    await _channel.invokeMethod('configurePlaybackOptions', {
      if (gaplessEnabled != null) 'gaplessEnabled': gaplessEnabled,
      if (crossfadeMs != null) 'crossfadeMs': crossfadeMs,
      if (fadeOnPlayPauseMs != null) 'fadeOnPlayPauseMs': fadeOnPlayPauseMs,
    });
  }

  Future<void> setLoudnessGain(double gainDb) async {
    if (!Platform.isAndroid) return;
    _ensureInit();
    AppLogger.instance.log(
      'MEDIA3',
      '更新响度增益: ${gainDb.toStringAsFixed(2)} dB',
    );
    await _channel.invokeMethod('setLoudnessGain', {'gainDb': gainDb});
  }

  Future<Media3AudioFormat> getAudioFormat() async {
    if (!Platform.isAndroid) return _audioFormat;
    _ensureInit();
    final map = await _channel.invokeMethod<Map<dynamic, dynamic>>('getAudioFormat');
    if (map != null) {
      _audioFormat = Media3AudioFormat.fromMap(map);
    }
    return _audioFormat;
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

  Future<void> stop({String? expectedMediaId}) async {
    if (!Platform.isAndroid) return;
    _ensureInit();
    _isPlaying = false;
    _isBuffering = false;
    _playingCtrl.add(false);
    _bufferingCtrl.add(false);
    AppLogger.instance.log(
      'MEDIA3',
      '停止音频播放${expectedMediaId != null ? " (expectedMediaId=$expectedMediaId)" : ""}',
    );
    await _channel.invokeMethod(
      'stop',
      expectedMediaId != null ? {'expectedMediaId': expectedMediaId} : null,
    );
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

  Future<({
    bool supported,
    bool enabled,
    int minBandLevelMb,
    int maxBandLevelMb,
    List<({int index, int centerFreqHz, int levelMb})> bands,
    List<String> presets,
  })> _parseEqInfo(dynamic raw) async {
    if (raw is! Map) {
      return (
        supported: false,
        enabled: false,
        minBandLevelMb: -1500,
        maxBandLevelMb: 1500,
        bands: <({int index, int centerFreqHz, int levelMb})>[],
        presets: <String>[],
      );
    }
    final bandsRaw = raw['bands'];
    final bands = <({int index, int centerFreqHz, int levelMb})>[];
    if (bandsRaw is List) {
      for (final b in bandsRaw) {
        if (b is Map) {
          bands.add((
            index: (b['index'] as num?)?.toInt() ?? 0,
            centerFreqHz: (b['centerFreqHz'] as num?)?.toInt() ?? 0,
            levelMb: (b['levelMb'] as num?)?.toInt() ?? 0,
          ));
        }
      }
    }
    final presetsRaw = raw['presets'];
    final presets = <String>[
      if (presetsRaw is List)
        for (final p in presetsRaw) p.toString(),
    ];
    return (
      supported: raw['supported'] == true,
      enabled: raw['enabled'] == true,
      minBandLevelMb: (raw['minBandLevelMb'] as num?)?.toInt() ?? -1500,
      maxBandLevelMb: (raw['maxBandLevelMb'] as num?)?.toInt() ?? 1500,
      bands: bands,
      presets: presets,
    );
  }

  Future<({
    bool supported,
    bool enabled,
    int minBandLevelMb,
    int maxBandLevelMb,
    List<({int index, int centerFreqHz, int levelMb})> bands,
    List<String> presets,
  })> getEqualizerInfo() async {
    if (!Platform.isAndroid) return _parseEqInfo(null);
    _ensureInit();
    final res = await _channel.invokeMethod('getEqualizerInfo');
    return _parseEqInfo(res);
  }

  Future<void> setEqualizerEnabled(bool enabled) async {
    if (!Platform.isAndroid) return;
    _ensureInit();
    await _channel.invokeMethod('setEqualizerEnabled', enabled);
  }

  Future<void> setEqualizerBandLevel(int band, int levelMb) async {
    if (!Platform.isAndroid) return;
    _ensureInit();
    await _channel.invokeMethod(
      'setEqualizerBandLevel',
      {'band': band, 'levelMb': levelMb},
    );
  }

  Future<({
    bool supported,
    bool enabled,
    int minBandLevelMb,
    int maxBandLevelMb,
    List<({int index, int centerFreqHz, int levelMb})> bands,
    List<String> presets,
  })> setEqualizerPreset(int presetIndex) async {
    if (!Platform.isAndroid) return _parseEqInfo(null);
    _ensureInit();
    final res = await _channel.invokeMethod('setEqualizerPreset', presetIndex);
    return _parseEqInfo(res);
  }

  Future<({
    bool supported,
    bool enabled,
    int minBandLevelMb,
    int maxBandLevelMb,
    List<({int index, int centerFreqHz, int levelMb})> bands,
    List<String> presets,
  })> resetEqualizer() async {
    if (!Platform.isAndroid) return _parseEqInfo(null);
    _ensureInit();
    final res = await _channel.invokeMethod('resetEqualizer');
    return _parseEqInfo(res);
  }

  Future<void> setParametricEq({
    required bool enabled,
    required double preampDb,
    required List<Map<String, dynamic>> filters,
  }) async {
    if (!Platform.isAndroid) return;
    _ensureInit();
    AppLogger.instance.log(
      'MEDIA3',
      '应用参数化 EQ: enabled=$enabled preamp=${preampDb.toStringAsFixed(2)}dB filters=${filters.length}',
    );
    await _channel.invokeMethod('setParametricEq', {
      'enabled': enabled,
      'preampDb': preampDb,
      'filters': filters,
    });
  }

  Future<void> clearParametricEq() async {
    if (!Platform.isAndroid) return;
    _ensureInit();
    AppLogger.instance.log('MEDIA3', '清除参数化 EQ');
    await _channel.invokeMethod('clearParametricEq');
  }
}
