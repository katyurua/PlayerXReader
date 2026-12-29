import 'dart:async';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../../models/playback_settings.dart';
import '../../widgets/player_stats_overlay.dart';
import '../app_logger.dart';
import 'video_engine_adapter.dart';

const String kMediaKitHwdecOrder = 'mediacodec,mediacodec-copy,auto-safe';

/// 基于 `media_kit`（libmpv）的统一核心适配器。
///
/// 同时服务于：
/// - [VideoEngineCore.mediaKitDefault]（官方预编译 libmpv）
/// - [VideoEngineCore.mediaKitCustomMpv]（自编译新版 libmpv + FFmpeg 9.1 覆盖链接）
class MediaKitEngineAdapter implements VideoEngineAdapter {
  @override
  final VideoEngineCore core;

  final Player player;
  final VideoController controller;
  double _lastAppliedRate = 1.0;

  MediaKitEngineAdapter({
    required this.core,
    required this.player,
    required this.controller,
  });

  EngineTracksState _mapTracks(Tracks t, Track active) {
    EngineTrackInfo mapAudio(AudioTrack a) => EngineTrackInfo(
          id: a.id,
          title: a.title,
          language: a.language,
          isAuto: a.id == 'auto',
          isDisabled: a.id == 'no',
        );
    EngineTrackInfo mapSub(SubtitleTrack s) => EngineTrackInfo(
          id: s.id,
          title: s.title,
          language: s.language,
          isAuto: s.id == 'auto',
          isDisabled: s.id == 'no',
        );
    return EngineTracksState(
      audioTracks: t.audio.map(mapAudio).toList(),
      subtitleTracks: t.subtitle.map(mapSub).toList(),
      activeAudio: mapAudio(active.audio),
      activeSubtitle: mapSub(active.subtitle),
    );
  }

  @override
  Stream<Duration> get positionStream => player.stream.position;
  @override
  Stream<Duration> get durationStream => player.stream.duration;
  @override
  Stream<Duration> get bufferStream => player.stream.buffer;
  @override
  Stream<bool> get playingStream => player.stream.playing;
  @override
  Stream<bool> get bufferingStream => player.stream.buffering;
  @override
  Stream<bool> get completedStream => player.stream.completed;
  @override
  Stream<EngineTracksState> get tracksStream =>
      player.stream.tracks.map((t) => _mapTracks(t, player.state.track));

  @override
  Duration get position => player.state.position;
  @override
  Duration get duration => player.state.duration;
  @override
  Duration get buffer => player.state.buffer;
  @override
  bool get isPlaying => player.state.playing;
  @override
  EngineTracksState get tracks =>
      _mapTracks(player.state.tracks, player.state.track);

  @override
  Future<void> initialize({
    required bool useHardwareDecode,
    required PlaybackSettings settings,
  }) async {
    if (player.platform is NativePlayer) {
      final native = player.platform as NativePlayer;
      await native.setProperty('hr-seek', 'no');
      await native.setProperty('hwdec', useHardwareDecode ? kMediaKitHwdecOrder : 'no');
      await native.setProperty('audio-buffer', '1.0');
      if (settings.bufferSizeMb == 0) {
        await native.setProperty('cache', 'no');
        await native.setProperty('demuxer-max-bytes', '0');
      } else {
        await native.setProperty('cache-secs', '${settings.cacheSeconds}');
        await native.setProperty(
          'demuxer-max-bytes',
          '${settings.bufferSizeMb * 1024 * 1024}',
        );
      }
    }
  }

  @override
  Future<void> open(String uri, {Duration start = Duration.zero}) async {
    await player.open(Media(uri, start: start));
  }

  @override
  Future<void> play() => player.play();
  @override
  Future<void> pause() => player.pause();
  @override
  Future<void> playOrPause() => player.playOrPause();
  @override
  Future<void> stop() => player.stop();
  @override
  Future<void> seek(Duration position) => player.seek(position);

  @override
  Future<void> setRate(double rate, {bool flushOnReset = false}) async {
    final prevRate = _lastAppliedRate;
    _lastAppliedRate = rate;

    final String skipFrame;
    final String frameDrop;
    if (rate >= 6.0) {
      skipFrame = 'nonkey';
      frameDrop = 'decoder+vo';
    } else if (rate >= 4.0) {
      skipFrame = 'bidir';
      frameDrop = 'decoder+vo';
    } else if (rate >= 2.5) {
      skipFrame = 'nonref';
      frameDrop = 'decoder+vo';
    } else {
      skipFrame = 'default';
      frameDrop = 'vo';
    }

    final returningTo1x =
        (prevRate - 1.0).abs() >= 0.01 && (rate - 1.0).abs() < 0.01;
    final needFlush = returningTo1x &&
        (flushOnReset || prevRate >= 2.5 || prevRate < 1.0);

    if (player.platform is NativePlayer) {
      final native = player.platform as NativePlayer;
      final speedStr = rate.toStringAsFixed(2);
      if (rate < 2.5) {
        await native.setProperty('vd-lavc-skipframe', skipFrame);
        await native.setProperty('framedrop', frameDrop);
      }
      await native.setProperty('speed', speedStr);
      await player.setRate(rate);
      if (rate >= 2.5) {
        await native.setProperty('vd-lavc-skipframe', skipFrame);
        await native.setProperty('framedrop', frameDrop);
      }
      if (needFlush) {
        final wasPlaying = player.state.playing;
        final curPos = player.state.position;
        if (wasPlaying) await player.pause();
        await native.setProperty('vd-lavc-skipframe', 'default');
        await native.setProperty('framedrop', 'vo');
        await native.setProperty('speed', '1.00');
        await player.setRate(1.0);
        if (curPos > Duration.zero) await player.seek(curPos);
        if (wasPlaying) await player.play();
      }
      AppLogger.instance.log(
        'ENGINE',
        '[${core.shortLabel}] setRate=$speedStr skip=$skipFrame drop=$frameDrop flush=$needFlush',
      );
    } else {
      await player.setRate(rate);
    }
  }

  @override
  Future<String> setHardwareDecode(bool enabled, {String? reloadUri}) async {
    final targetHwdec = enabled ? kMediaKitHwdecOrder : 'no';
    String actual = '-';
    if (player.platform is NativePlayer) {
      final native = player.platform as NativePlayer;
      await native.setProperty('hwdec', targetHwdec);
      await Future.delayed(const Duration(milliseconds: 200));
      actual = await native.getProperty('hwdec-current');
      final needReopen = reloadUri != null &&
          (enabled
              ? (actual == 'no' || actual.isEmpty)
              : (actual != 'no' && actual.isNotEmpty));
      if (needReopen) {
        final resumePos = player.state.position;
        await player.open(Media(reloadUri, start: resumePos));
        await setRate(_lastAppliedRate);
        await Future.delayed(const Duration(milliseconds: 350));
        actual = await native.getProperty('hwdec-current');
      }
    }
    return actual;
  }

  @override
  Future<void> setAudioTrack(String trackId) async {
    final match = player.state.tracks.audio.cast<AudioTrack?>().firstWhere(
          (a) => a?.id == trackId,
          orElse: () => null,
        );
    if (match != null) await player.setAudioTrack(match);
  }

  @override
  Future<void> setSubtitleTrack(String trackId) async {
    final match = player.state.tracks.subtitle.cast<SubtitleTrack?>().firstWhere(
          (s) => s?.id == trackId,
          orElse: () => null,
        );
    if (match != null) await player.setSubtitleTrack(match);
  }

  @override
  Future<void> addExternalSubtitle(
    String uri, {
    String? title,
    String? language,
  }) async {
    await player.setSubtitleTrack(
      SubtitleTrack.uri(uri, title: title, language: language),
    );
  }

  @override
  Future<void> setAudioFilter(String filterExpr) async {
    if (player.platform is NativePlayer) {
      await (player.platform as NativePlayer).setProperty('af', filterExpr);
    }
  }

  @override
  Future<void> setVideoEnabled(bool enabled) async {
    if (player.platform is NativePlayer) {
      await (player.platform as NativePlayer)
          .setProperty('vid', enabled ? 'auto' : 'no');
    }
  }

  @override
  Future<PlayerStatsSnapshot> collectStats({
    required String fallbackFileName,
    required double uiSpeed,
    required bool useHardwareDecode,
    required String Function(Duration) formatDuration,
  }) {
    return collectPlayerStats(
      player: player,
      fallbackFileName: fallbackFileName,
      uiSpeed: uiSpeed,
      position: position,
      duration: duration,
      useHardwareDecode: useHardwareDecode,
      formatDuration: formatDuration,
      engineBadge: core.shortLabel,
    );
  }

  @override
  Widget buildVideoView({
    required BoxFit fit,
    required Color backgroundColor,
  }) {
    return Video(
      controller: controller,
      fit: fit,
      fill: backgroundColor,
      controls: NoVideoControls,
    );
  }

  @override
  Future<void> dispose() => player.dispose();
}
