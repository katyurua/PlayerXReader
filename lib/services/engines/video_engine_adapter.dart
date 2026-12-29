import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../models/playback_settings.dart';
import '../../widgets/player_stats_overlay.dart';

/// 统一的音轨/字幕轨描述模型（屏蔽 media_kit、mpv-android、fvp/mdk 的底层差异）。
class EngineTrackInfo {
  final String id;
  final String? title;
  final String? language;
  final bool isAuto;
  final bool isDisabled;

  const EngineTrackInfo({
    required this.id,
    this.title,
    this.language,
    this.isAuto = false,
    this.isDisabled = false,
  });
}

class EngineTracksState {
  final List<EngineTrackInfo> audioTracks;
  final List<EngineTrackInfo> subtitleTracks;
  final EngineTrackInfo? activeAudio;
  final EngineTrackInfo? activeSubtitle;

  const EngineTracksState({
    this.audioTracks = const [],
    this.subtitleTracks = const [],
    this.activeAudio,
    this.activeSubtitle,
  });
}

/// 统一视频播放核心适配器接口。
///
/// 所有视频核心（默认 media_kit、自编译 libmpv + FFmpeg 9.1、fvp/libmdk、原生 SurfaceView + gpu-next）
/// 均遵循本接口，以便上层 UI、倍速、轨道、外挂字幕、响度均衡、后台播放与统计浮层保持完全一致。
abstract class VideoEngineAdapter {
  VideoEngineCore get core;

  Stream<Duration> get positionStream;
  Stream<Duration> get durationStream;
  Stream<Duration> get bufferStream;
  Stream<bool> get playingStream;
  Stream<bool> get bufferingStream;
  Stream<bool> get completedStream;
  Stream<EngineTracksState> get tracksStream;

  Duration get position;
  Duration get duration;
  Duration get buffer;
  bool get isPlaying;
  EngineTracksState get tracks;

  Future<void> initialize({
    required bool useHardwareDecode,
    required PlaybackSettings settings,
  });

  Future<void> open(String uri, {Duration start = Duration.zero});
  Future<void> play();
  Future<void> pause();
  Future<void> playOrPause();
  Future<void> stop();
  Future<void> seek(Duration position);

  /// 设置播放速率（含高倍速分级跳帧及切回 1x 管线冲洗策略）。
  Future<void> setRate(double rate, {bool flushOnReset = false});

  /// 切换硬解/软解模式，返回实际生效的硬解状态文本。
  Future<String> setHardwareDecode(bool enabled, {String? reloadUri});

  /// 轨道与外挂字幕控制。
  Future<void> setAudioTrack(String trackId);
  Future<void> setSubtitleTrack(String trackId);
  Future<void> addExternalSubtitle(
    String uri, {
    String? title,
    String? language,
  });

  /// 响度均衡 / 音频滤镜字符串（兼容 mpv `af` 语法；不支持的核心应安全忽略并记录日志）。
  Future<void> setAudioFilter(String filterExpr);

  /// 控制视频轨开关（用于退到后台仅播音频时释放解码开销）。
  Future<void> setVideoEnabled(bool enabled);

  /// 采集统一格式的播放器统计快照（用于横/竖屏 PlayerStatsOverlay）。
  Future<PlayerStatsSnapshot> collectStats({
    required String fallbackFileName,
    required double uiSpeed,
    required bool useHardwareDecode,
    required String Function(Duration) formatDuration,
  });

  /// 构建该核心对应的画面渲染组件。
  Widget buildVideoView({
    required BoxFit fit,
    required Color backgroundColor,
  });

  Future<void> dispose();
}
