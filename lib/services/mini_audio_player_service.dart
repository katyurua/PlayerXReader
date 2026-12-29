import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';

import '../models/browser_item.dart';
import '../models/playback_settings.dart';
import 'app_logger.dart';
import 'audio_loudness_service.dart';
import 'background_playback_service.dart';
import 'lyrics_service.dart';
import 'media3_audio_service.dart';
import 'media_history_service.dart';
import 'playlist_controller.dart';
import 'smb_stream_proxy.dart';
import 'thumbnail_service.dart';

class MiniAudioState {
  final BrowserItem item;
  final String title;
  final String? artist;
  final Uint8List? coverBytes;
  final LyricsDocument? lyrics;
  final List<BrowserItem> playlist;
  final List<BrowserItem> directoryItems;
  final int currentIndex;
  final PlayLoopMode loopMode;
  final bool isPlaying;
  final Duration position;
  final Duration duration;

  const MiniAudioState({
    required this.item,
    required this.title,
    this.artist,
    this.coverBytes,
    this.lyrics,
    required this.playlist,
    required this.directoryItems,
    required this.currentIndex,
    required this.loopMode,
    required this.isPlaying,
    required this.position,
    required this.duration,
  });

  bool get canGoPrev => playlist.length > 1;
  bool get canGoNext => playlist.length > 1;

  MiniAudioState copyWith({
    BrowserItem? item,
    String? title,
    String? artist,
    Uint8List? coverBytes,
    LyricsDocument? lyrics,
    int? currentIndex,
    PlayLoopMode? loopMode,
    bool? isPlaying,
    Duration? position,
    Duration? duration,
  }) {
    return MiniAudioState(
      item: item ?? this.item,
      title: title ?? this.title,
      artist: artist ?? this.artist,
      coverBytes: coverBytes ?? this.coverBytes,
      lyrics: lyrics ?? this.lyrics,
      playlist: playlist,
      directoryItems: directoryItems,
      currentIndex: currentIndex ?? this.currentIndex,
      loopMode: loopMode ?? this.loopMode,
      isPlaying: isPlaying ?? this.isPlaying,
      position: position ?? this.position,
      duration: duration ?? this.duration,
    );
  }
}

class MiniAudioResumePayload {
  final bool useMedia3;
  final Player? player;
  final BrowserItem item;
  final List<BrowserItem> playlist;
  final List<BrowserItem> directoryItems;
  final int currentIndex;
  final PlayLoopMode loopMode;
  final Uint8List? coverBytes;
  final LyricsDocument? lyrics;
  final Duration position;
  final Duration duration;

  const MiniAudioResumePayload({
    this.useMedia3 = false,
    this.player,
    required this.item,
    required this.playlist,
    required this.directoryItems,
    required this.currentIndex,
    required this.loopMode,
    this.coverBytes,
    this.lyrics,
    required this.position,
    required this.duration,
  });
}

/// 持有退出播放页后继续运行的音频会话，供全局底部悬浮控制栏使用。
/// Android 优先使用原生 Media3 (ExoPlayer)；非 Android 平台兼容回退至 media_kit Player。
class MiniAudioPlayerService {
  MiniAudioPlayerService._();
  static final MiniAudioPlayerService instance = MiniAudioPlayerService._();

  final ValueNotifier<MiniAudioState?> state = ValueNotifier<MiniAudioState?>(null);

  bool _useMedia3 = false;
  Player? _player;
  PlaylistController? _playlistCtrl;
  final List<StreamSubscription<dynamic>> _subs = [];
  bool _advancing = false;
  Timer? _saveTimer;

  bool get hasActiveSession =>
      (_useMedia3 || _player != null) && state.value != null;

  void attach({
    bool useMedia3 = false,
    Player? player,
    required BrowserItem item,
    required List<BrowserItem> playlist,
    required List<BrowserItem> directoryItems,
    required int currentIndex,
    required PlayLoopMode loopMode,
    Uint8List? coverBytes,
    LyricsDocument? lyrics,
    required Duration position,
    required Duration duration,
    required bool isPlaying,
  }) {
    _cancelSubs();
    final old = _player;
    if (old != null && !identical(old, player)) {
      unawaited(old.dispose());
    }

    _useMedia3 = useMedia3;
    _player = useMedia3 ? null : player;
    _playlistCtrl = PlaylistController(
      playlist: playlist,
      currentIndex: currentIndex,
      loopMode: loopMode,
    );

    state.value = MiniAudioState(
      item: item,
      title: item.name.trim().isNotEmpty
          ? item.name
          : (lyrics?.title?.trim() ?? item.name),
      artist: lyrics?.artist?.trim().isNotEmpty == true
          ? lyrics!.artist!.trim()
          : null,
      coverBytes: coverBytes,
      lyrics: lyrics,
      playlist: playlist,
      directoryItems: directoryItems,
      currentIndex: currentIndex,
      loopMode: loopMode,
      isPlaying: isPlaying,
      position: position,
      duration: duration,
    );

    if (useMedia3) {
      final m3 = Media3AudioService.instance;
      _subs.add(m3.playingStream.listen((playing) {
        final cur = state.value;
        if (cur == null || cur.isPlaying == playing) return;
        state.value = cur.copyWith(isPlaying: playing);
        _syncNotification(includeArtwork: false);
      }));
      _subs.add(m3.positionStream.listen((pos) {
        final cur = state.value;
        if (cur == null) return;
        state.value = cur.copyWith(position: pos);
      }));
      _subs.add(m3.durationStream.listen((dur) {
        final cur = state.value;
        if (cur == null) return;
        state.value = cur.copyWith(duration: dur);
      }));
      _subs.add(m3.mediaItemTransitionStream.listen((evt) {
        if (_advancing) return;
        final ctrl = _playlistCtrl;
        final cur = state.value;
        final mediaId = evt.mediaId;
        if (ctrl == null || cur == null || mediaId == null || mediaId.isEmpty) return;
        final idx = ctrl.playlist.indexWhere((e) => e.cacheKey == mediaId);
        if (idx < 0 || idx == ctrl.currentIndex) return;
        unawaited(_onMedia3AutoTransition(idx, evt.reason));
      }));
      _subs.add(m3.completedStream.listen((done) {
        if (done && !_advancing) {
          unawaited(playNext(fromCompletion: true));
        }
      }));
      unawaited(_prepareNextMedia3Track());
    } else if (player != null) {
      _subs.add(player.stream.playing.listen((playing) {
        final cur = state.value;
        if (cur == null || cur.isPlaying == playing) return;
        state.value = cur.copyWith(isPlaying: playing);
        _syncNotification(includeArtwork: false);
      }));
      _subs.add(player.stream.position.listen((pos) {
        final cur = state.value;
        if (cur == null) return;
        state.value = cur.copyWith(position: pos);
      }));
      _subs.add(player.stream.duration.listen((dur) {
        final cur = state.value;
        if (cur == null) return;
        state.value = cur.copyWith(duration: dur);
      }));
      _subs.add(player.stream.completed.listen((done) {
        if (done && !_advancing) {
          unawaited(playNext(fromCompletion: true));
        }
      }));
    }

    BackgroundPlaybackService.instance.setCommandHandler((action) {
      AppLogger.instance.log('MINI_AUDIO', '收到通知栏控制指令: $action');
      if (action.startsWith('seek:')) {
        final posMs = int.tryParse(action.substring(5));
        if (posMs != null) {
          final target = Duration(milliseconds: posMs);
          if (_useMedia3) {
            unawaited(Media3AudioService.instance.seek(target));
          } else {
            unawaited(_player?.seek(target) ?? Future.value());
          }
        }
        return;
      }
      switch (action) {
        case 'playPause':
        case 'play_pause':
          unawaited(togglePlayPause());
          break;
        case 'play':
          if (_useMedia3) {
            unawaited(Media3AudioService.instance.play());
          } else {
            unawaited(_player?.play() ?? Future.value());
          }
          break;
        case 'pause':
          if (_useMedia3) {
            unawaited(Media3AudioService.instance.pause());
          } else {
            unawaited(_player?.pause() ?? Future.value());
          }
          break;
        case 'next':
          unawaited(playNext());
          break;
        case 'previous':
        case 'prev':
          unawaited(playPrevious());
          break;
        case 'stop':
          unawaited(stopAndDispose());
          break;
        default:
          break;
      }
    }, owner: this);
    _saveTimer?.cancel();
    _saveTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      unawaited(_saveProgress());
    });
    _syncNotification(includeArtwork: true);
    AppLogger.instance.log(
      'MINI_AUDIO',
      '已接管后台音频播放 (${useMedia3 ? "Media3" : "mpv"}): ${item.name}',
    );
  }

  Future<void> _syncNotification({bool includeArtwork = false}) async {
    final cur = state.value;
    if (cur == null) return;
    final ps = await PlaybackSettings.load();
    if (!ps.audioBackgroundPlayback) {
      unawaited(BackgroundPlaybackService.instance.stop());
      return;
    }
    await BackgroundPlaybackService.instance.startOrUpdate(
      title: cur.title,
      subtitle: cur.artist ?? cur.item.name,
      isPlaying: cur.isPlaying,
      positionMs: cur.position.inMilliseconds,
      durationMs: cur.duration.inMilliseconds,
      artwork: cur.coverBytes,
      includeArtwork: includeArtwork,
      manageAudioFocus: !_useMedia3,
    );
  }

  /// 将存活的音频会话无缝归还给全屏播放页（不中断音频）。
  MiniAudioResumePayload? detachForResume() {
    final cur = state.value;
    if (cur == null || (!_useMedia3 && _player == null)) return null;
    final wasMedia3 = _useMedia3;
    final player = _player;
    _saveTimer?.cancel();
    _saveTimer = null;
    _cancelSubs();
    BackgroundPlaybackService.instance.clearCommandHandler(this);
    _useMedia3 = false;
    _player = null;
    _playlistCtrl = null;
    state.value = null;
    AppLogger.instance.log(
      'MINI_AUDIO',
      '已归还音频会话至全屏播放页 (${wasMedia3 ? "Media3" : "mpv"}): ${cur.item.name}',
    );
    return MiniAudioResumePayload(
      useMedia3: wasMedia3,
      player: player,
      item: cur.item,
      playlist: cur.playlist,
      directoryItems: cur.directoryItems,
      currentIndex: cur.currentIndex,
      loopMode: cur.loopMode,
      coverBytes: cur.coverBytes,
      lyrics: cur.lyrics,
      position: cur.position,
      duration: cur.duration,
    );
  }

  Future<void> togglePlayPause() async {
    if (_useMedia3) {
      await Media3AudioService.instance.togglePlayPause();
      return;
    }
    final player = _player;
    if (player == null) return;
    await player.playOrPause();
  }

  Future<void> playNext({bool fromCompletion = false}) async {
    final ctrl = _playlistCtrl;
    final cur = state.value;
    if (ctrl == null || cur == null || (!_useMedia3 && _player == null)) return;
    final target = ctrl.resolveNextIndex(fromCompletion: fromCompletion);
    if (target == null) return;
    if (target == -1) {
      if (_useMedia3) {
        await Media3AudioService.instance.seek(Duration.zero);
        await Media3AudioService.instance.play();
      } else {
        await _player!.seek(Duration.zero);
        await _player!.play();
      }
      return;
    }
    await _switchToIndex(target);
  }

  Future<void> playPrevious() async {
    final ctrl = _playlistCtrl;
    final cur = state.value;
    if (ctrl == null || cur == null || (!_useMedia3 && _player == null)) return;
    final target = ctrl.resolvePrevIndex();
    if (target == null) return;
    if (target == -1) {
      if (_useMedia3) {
        await Media3AudioService.instance.seek(Duration.zero);
        await Media3AudioService.instance.play();
      } else {
        await _player!.seek(Duration.zero);
        await _player!.play();
      }
      return;
    }
    await _switchToIndex(target);
  }

  Future<void> _switchToIndex(int index) async {
    final ctrl = _playlistCtrl;
    final cur = state.value;
    if (ctrl == null || cur == null || (!_useMedia3 && _player == null)) return;
    if (index < 0 || index >= ctrl.playlist.length) return;
    _advancing = true;
    try {
      await _saveProgress();
      ctrl.currentIndex = index;
      final item = ctrl.currentItem;
      final uri = item.sourceType == MediaSourceType.local
          ? item.path
          : SmbStreamProxy.instance.buildUrl(
              serverId: item.smbServerId!,
              smbPath: item.path,
              size: item.size,
              isWebDav: item.sourceType == MediaSourceType.webdav,
            );
      final lyrics = await LyricsService.instance.loadFor(
        item,
        siblingItems: cur.directoryItems,
      );
      state.value = MiniAudioState(
        item: item,
        title: item.name.trim().isNotEmpty
            ? item.name
            : (lyrics?.title?.trim() ?? item.name),
        artist: lyrics?.artist?.trim().isNotEmpty == true
            ? lyrics!.artist!.trim()
            : null,
        coverBytes: null,
        lyrics: lyrics,
        playlist: cur.playlist,
        directoryItems: cur.directoryItems,
        currentIndex: index,
        loopMode: ctrl.loopMode,
        isPlaying: true,
        position: Duration.zero,
        duration: Duration.zero,
      );
      if (_useMedia3) {
        final ps = await PlaybackSettings.load();
        final info = await AudioLoudnessService.instance.resolveForMedia3(item, ps);
        await Media3AudioService.instance.open(
          uri,
          mediaId: item.cacheKey,
          playWhenReady: true,
          gainDb: info.appliedGainDb,
          gaplessEnabled: ps.audioGaplessEnabled,
          crossfadeMs: ps.audioCrossfadeMs,
          fadeOnPlayPauseMs: ps.audioFadeOnPlayPauseMs,
        );
        unawaited(_prepareNextMedia3Track());
      } else {
        await _player!.open(Media(uri));
      }
      unawaited(_loadCoverFor(item));
      _syncNotification(includeArtwork: true);
    } finally {
      _advancing = false;
    }
  }

  /// 完全停止并释放音频播放会话（关闭控制栏按钮或切换新会话前调用）。
  /// [cancelProxyStreams] 与 [stopForegroundService] 在“立即切换新曲目”场景可置为 false，
  /// 避免异步销毁误杀新曲目的流或前台服务。

  Future<void> _onMedia3AutoTransition(int index, String reason) async {
    final ctrl = _playlistCtrl;
    final cur = state.value;
    if (ctrl == null || cur == null || !_useMedia3) return;
    _advancing = true;
    try {
      await _saveProgress();
      ctrl.currentIndex = index;
      final item = ctrl.currentItem;
      final ps = await PlaybackSettings.load();
      final info = await AudioLoudnessService.instance.resolveForMedia3(item, ps);
      unawaited(Media3AudioService.instance.setLoudnessGain(info.appliedGainDb));
      final lyrics = await LyricsService.instance.loadFor(
        item,
        siblingItems: cur.directoryItems,
      );
      state.value = MiniAudioState(
        item: item,
        title: item.name.trim().isNotEmpty
            ? item.name
            : (lyrics?.title?.trim() ?? item.name),
        artist: lyrics?.artist?.trim().isNotEmpty == true
            ? lyrics!.artist!.trim()
            : null,
        coverBytes: null,
        lyrics: lyrics,
        playlist: cur.playlist,
        directoryItems: cur.directoryItems,
        currentIndex: index,
        loopMode: ctrl.loopMode,
        isPlaying: true,
        position: Duration.zero,
        duration: Duration.zero,
      );
      AppLogger.instance.log(
        'MINI_AUDIO',
        '同步后台无缝切换($reason): ${item.name} (gain=${info.gainLabel})',
      );
      unawaited(_loadCoverFor(item));
      unawaited(_prepareNextMedia3Track());
      _syncNotification(includeArtwork: true);
    } finally {
      _advancing = false;
    }
  }

  Future<void> _prepareNextMedia3Track() async {
    final ctrl = _playlistCtrl;
    if (!_useMedia3 || ctrl == null) return;
    final ps = await PlaybackSettings.load();
    final needPreQueue = ps.audioGaplessEnabled || ps.audioCrossfadeMs > 0;
    if (!needPreQueue) {
      await Media3AudioService.instance.setNextMediaItem();
      return;
    }
    final target = ctrl.resolveNextIndex(fromCompletion: true);
    if (target == null || target == -1 || target == ctrl.currentIndex) {
      await Media3AudioService.instance.setNextMediaItem();
      return;
    }
    final nextItem = ctrl.playlist[target];
    final nextGain = await AudioLoudnessService.instance.resolveForMedia3(
      nextItem,
      ps,
      triggerAutoScan: false,
      updateCurrent: false,
    );
    final nextUri = nextItem.sourceType == MediaSourceType.local
        ? nextItem.path
        : SmbStreamProxy.instance.buildUrl(
            serverId: nextItem.smbServerId!,
            smbPath: nextItem.path,
            size: nextItem.size,
            isWebDav: nextItem.sourceType == MediaSourceType.webdav,
          );
    await Media3AudioService.instance.setNextMediaItem(
      uri: nextUri,
      mediaId: nextItem.cacheKey,
      gainDb: nextGain.appliedGainDb,
    );
  }

  Future<void> stopAndDispose({
    bool cancelProxyStreams = true,
    bool stopForegroundService = true,
  }) async {
    if (!_useMedia3 && _player == null && state.value == null) return;
    _saveTimer?.cancel();
    _saveTimer = null;
    await _saveProgress();
    _cancelSubs();
    final wasMedia3 = _useMedia3;
    final player = _player;
    final prevName = state.value?.item.name ?? '';
    _useMedia3 = false;
    _player = null;
    _playlistCtrl = null;
    state.value = null;
    BackgroundPlaybackService.instance.clearCommandHandler(this);
    if (stopForegroundService) {
      await BackgroundPlaybackService.instance.stop();
    }
    if (cancelProxyStreams) {
      SmbStreamProxy.instance.cancelPlaybackStreams();
    }
    if (wasMedia3) {
      try {
        await Media3AudioService.instance.stop();
      } catch (_) {}
    }
    if (player != null) {
      try {
        await player.stop().timeout(const Duration(seconds: 2), onTimeout: () {});
      } catch (_) {}
      try {
        await player.dispose();
      } catch (_) {}
    }
    if (prevName.isNotEmpty) {
      AppLogger.instance.log(
        'MINI_AUDIO',
        '已完全停止并关闭后台音频 (${wasMedia3 ? "Media3" : "mpv"}): $prevName',
      );
    }
  }

  Future<void> _loadCoverFor(BrowserItem item) async {
    try {
      final bytes = await ThumbnailService.instance.getAudioCoverForPlayer(item);
      if (bytes == null || bytes.isEmpty) return;
      final cur = state.value;
      if (cur == null || cur.item.cacheKey != item.cacheKey) return;
      state.value = cur.copyWith(coverBytes: bytes);
      unawaited(_syncNotification(includeArtwork: true));
      AppLogger.instance.log(
        'MINI_AUDIO',
        '后台切歌封面加载完成并刷新通知栏: ${item.name} (${bytes.length} B)',
      );
    } catch (e) {
      AppLogger.instance.log('MINI_AUDIO', '后台切歌封面加载失败(${item.name}): $e');
    }
  }

  Future<void> _saveProgress() async {
    final cur = state.value;
    if (cur == null) return;
    final posMs = cur.position.inMilliseconds;
    final durMs = cur.duration.inMilliseconds;
    if (posMs <= 0 && durMs <= 0) return;
    await MediaHistoryService.instance.savePosition(
      cur.item.cacheKey,
      posMs,
      itemName: cur.item.name,
      sourceType: cur.item.sourceType.name,
      smbServerId: cur.item.smbServerId,
      itemPath: cur.item.path,
      fileSize: cur.item.size,
    );
    if (durMs > 0) {
      await MediaHistoryService.instance.saveDuration(cur.item.cacheKey, durMs);
    }
  }

  void _cancelSubs() {
    for (final s in _subs) {
      s.cancel();
    }
    _subs.clear();
  }
}
