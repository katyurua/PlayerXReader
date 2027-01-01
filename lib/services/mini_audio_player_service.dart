import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import '../models/browser_item.dart';
import '../models/playback_settings.dart';
import 'app_logger.dart';
import 'audio_loudness_service.dart';
import 'audio_tag_service.dart';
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
  final String? album;
  final AudioTagInfo? audioTag;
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
    this.album,
    this.audioTag,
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
    String? album,
    AudioTagInfo? audioTag,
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
      album: album ?? this.album,
      audioTag: audioTag ?? this.audioTag,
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
  final BrowserItem item;
  final List<BrowserItem> playlist;
  final List<BrowserItem> directoryItems;
  final int currentIndex;
  final PlayLoopMode loopMode;
  final AudioTagInfo? audioTag;
  final Uint8List? coverBytes;
  final LyricsDocument? lyrics;
  final Duration position;
  final Duration duration;

  const MiniAudioResumePayload({
    required this.item,
    required this.playlist,
    required this.directoryItems,
    required this.currentIndex,
    required this.loopMode,
    this.audioTag,
    this.coverBytes,
    this.lyrics,
    required this.position,
    required this.duration,
  });
}

/// 持有退出播放页后继续运行的 Media3 (ExoPlayer) 音频会话，供全局底部悬浮控制栏使用。
class MiniAudioPlayerService {
  MiniAudioPlayerService._();
  static final MiniAudioPlayerService instance = MiniAudioPlayerService._();

  final ValueNotifier<MiniAudioState?> state = ValueNotifier<MiniAudioState?>(null);

  bool _active = false;
  PlaylistController? _playlistCtrl;
  final List<StreamSubscription<dynamic>> _subs = [];
  bool _advancing = false;
  String? _activePhysicalSourceKey;
  Timer? _saveTimer;

  bool get hasActiveSession => _active && state.value != null;

  /// 严格只读音频文件内嵌 tag（不随外部/在线歌词变化）：
  /// - CUE 轨道优先使用 CUE 曲目信息
  /// - 普通音频优先使用文件内 tag，标题回退为去扩展名后的文件名
  static String _resolveDisplayTitle(BrowserItem item, AudioTagInfo? tag) {
    if (item.isCueTrack) {
      final cueTitle = item.cueTitle?.trim();
      if (cueTitle != null && cueTitle.isNotEmpty) return cueTitle;
    }
    final tagTitle = tag?.title?.trim();
    if (tagTitle != null && tagTitle.isNotEmpty) return tagTitle;
    return AudioTagService.stripExtension(item.name);
  }

  static String? _resolveDisplayArtist(BrowserItem item, AudioTagInfo? tag) {
    if (item.isCueTrack) {
      final cueArtist = item.cuePerformer?.trim();
      if (cueArtist != null && cueArtist.isNotEmpty) return cueArtist;
    }
    final tagArtist = tag?.artist?.trim();
    if (tagArtist != null && tagArtist.isNotEmpty) return tagArtist;
    return null;
  }

  static String? _resolveDisplayAlbum(BrowserItem item, AudioTagInfo? tag) {
    if (item.isCueTrack) {
      final cueAlbum = item.cueAlbum?.trim();
      if (cueAlbum != null && cueAlbum.isNotEmpty) return cueAlbum;
    }
    final tagAlbum = tag?.album?.trim();
    if (tagAlbum != null && tagAlbum.isNotEmpty) return tagAlbum;
    return null;
  }

  static Duration _trackRelativePosition(BrowserItem item, Duration absPos) {
    if (!item.isCueTrack) return absPos;
    final startMs = item.cueStartMs ?? 0;
    final relMs = (absPos.inMilliseconds - startMs).clamp(0, 1 << 30);
    final endMs = item.cueEndMs;
    if (endMs != null && endMs > startMs) {
      return Duration(milliseconds: relMs.clamp(0, endMs - startMs));
    }
    return Duration(milliseconds: relMs);
  }

  static Duration _trackRelativeDuration(BrowserItem item, Duration absDur) {
    if (!item.isCueTrack) return absDur;
    final startMs = item.cueStartMs ?? 0;
    final endMs = item.cueEndMs;
    if (endMs != null && endMs > startMs) {
      return Duration(milliseconds: endMs - startMs);
    }
    final rem = absDur.inMilliseconds - startMs;
    return rem > 0 ? Duration(milliseconds: rem) : Duration.zero;
  }

  Future<void> _hydrateAudioTag(BrowserItem item) async {
    final tag = await AudioTagService.instance.readFor(item);
    final cur = state.value;
    if (!_active || cur == null || cur.item.cacheKey != item.cacheKey) return;
    if (tag == null || tag.isEmpty) return;
    state.value = cur.copyWith(
      audioTag: tag,
      title: _resolveDisplayTitle(item, tag),
      artist: _resolveDisplayArtist(item, tag),
      album: _resolveDisplayAlbum(item, tag),
    );
    _syncNotification(includeArtwork: false);
  }

  void attach({
    required BrowserItem item,
    required List<BrowserItem> playlist,
    required List<BrowserItem> directoryItems,
    required int currentIndex,
    required PlayLoopMode loopMode,
    AudioTagInfo? audioTag,
    Uint8List? coverBytes,
    LyricsDocument? lyrics,
    required Duration position,
    required Duration duration,
    required bool isPlaying,
  }) {
    _cancelSubs();
    _active = true;
    _activePhysicalSourceKey = item.physicalCacheKey;
    _playlistCtrl = PlaylistController(
      playlist: playlist,
      currentIndex: currentIndex,
      loopMode: loopMode,
    );

    final resolvedTag = audioTag ?? AudioTagService.instance.getCached(item);
    final effectiveTag = (resolvedTag != null && resolvedTag.isNotEmpty)
        ? resolvedTag
        : null;
    state.value = MiniAudioState(
      item: item,
      title: _resolveDisplayTitle(item, effectiveTag),
      artist: _resolveDisplayArtist(item, effectiveTag),
      album: _resolveDisplayAlbum(item, effectiveTag),
      audioTag: effectiveTag,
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
      if (cur.item.isCueTrack) {
        final endMs = cur.item.cueEndMs;
        if (!_advancing && endMs != null && pos.inMilliseconds >= endMs) {
          AppLogger.instance.log(
            'MINI_AUDIO',
            'CUE 轨道播毕自动切歌: ${cur.item.name} (pos=${pos.inMilliseconds}ms >= end=${endMs}ms)',
          );
          unawaited(playNext(fromCompletion: true));
          return;
        }
        state.value = cur.copyWith(position: _trackRelativePosition(cur.item, pos));
        return;
      }
      state.value = cur.copyWith(position: pos);
    }));
    _subs.add(m3.durationStream.listen((dur) {
      final cur = state.value;
      if (cur == null) return;
      state.value = cur.copyWith(duration: _trackRelativeDuration(cur.item, dur));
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
    if (resolvedTag == null) {
      unawaited(_hydrateAudioTag(item));
    }
    unawaited(_prepareNextMedia3Track());

    BackgroundPlaybackService.instance.setCommandHandler((action) {
      AppLogger.instance.log('MINI_AUDIO', '收到通知栏控制指令: $action');
      if (action.startsWith('seek:')) {
        final posMs = int.tryParse(action.substring(5));
        if (posMs != null) {
          final cur = state.value;
          final absMs = (cur != null && cur.item.isCueTrack)
              ? (cur.item.cueStartMs ?? 0) + posMs
              : posMs;
          unawaited(
            Media3AudioService.instance.seek(Duration(milliseconds: absMs)),
          );
        }
        return;
      }
      switch (action) {
        case 'playPause':
        case 'play_pause':
          unawaited(togglePlayPause());
          break;
        case 'play':
          unawaited(Media3AudioService.instance.play());
          break;
        case 'pause':
          unawaited(Media3AudioService.instance.pause());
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
      '已接管后台音频播放 (Media3): ${item.name}',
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
      manageAudioFocus: false,
    );
  }

  /// 将存活的音频会话无缝归还给全屏播放页（不中断音频）。
  MiniAudioResumePayload? detachForResume() {
    final cur = state.value;
    if (cur == null || !_active) return null;
    _saveTimer?.cancel();
    _saveTimer = null;
    _cancelSubs();
    BackgroundPlaybackService.instance.clearCommandHandler(this);
    _active = false;
    _activePhysicalSourceKey = null;
    _playlistCtrl = null;
    state.value = null;
    AppLogger.instance.log(
      'MINI_AUDIO',
      '已归还音频会话至全屏播放页 (Media3): ${cur.item.name}',
    );
    return MiniAudioResumePayload(
      item: cur.item,
      playlist: cur.playlist,
      directoryItems: cur.directoryItems,
      currentIndex: cur.currentIndex,
      loopMode: cur.loopMode,
      audioTag: cur.audioTag,
      coverBytes: cur.coverBytes,
      lyrics: cur.lyrics,
      position: cur.position,
      duration: cur.duration,
    );
  }

  Future<void> togglePlayPause() async {
    if (!_active) return;
    await Media3AudioService.instance.togglePlayPause();
  }

  Future<void> playNext({bool fromCompletion = false}) async {
    final ctrl = _playlistCtrl;
    final cur = state.value;
    if (ctrl == null || cur == null || !_active) return;
    final target = ctrl.resolveNextIndex(fromCompletion: fromCompletion);
    if (target == null) return;
    if (target == -1) {
      final startMs = cur.item.isCueTrack ? (cur.item.cueStartMs ?? 0) : 0;
      await Media3AudioService.instance.seek(Duration(milliseconds: startMs));
      await Media3AudioService.instance.play();
      return;
    }
    await _switchToIndex(target);
  }

  Future<void> playPrevious() async {
    final ctrl = _playlistCtrl;
    final cur = state.value;
    if (ctrl == null || cur == null || !_active) return;
    final target = ctrl.resolvePrevIndex();
    if (target == null) return;
    if (target == -1) {
      final startMs = cur.item.isCueTrack ? (cur.item.cueStartMs ?? 0) : 0;
      await Media3AudioService.instance.seek(Duration(milliseconds: startMs));
      await Media3AudioService.instance.play();
      return;
    }
    await _switchToIndex(target);
  }

  Future<void> _switchToIndex(int index) async {
    final ctrl = _playlistCtrl;
    final cur = state.value;
    if (ctrl == null || cur == null || !_active) return;
    if (index < 0 || index >= ctrl.playlist.length) return;
    _advancing = true;
    try {
      await _saveProgress();
      ctrl.currentIndex = index;
      final item = ctrl.currentItem;
      final uri = item.sourceType == MediaSourceType.local
          ? item.path
          : SmbStreamProxy.instance.buildUrl(
              serverId: item.requireServerId(),
              smbPath: item.path,
              size: item.size,
              isWebDav: item.sourceType == MediaSourceType.webdav,
            );
      final samePhysical = _activePhysicalSourceKey != null &&
          _activePhysicalSourceKey == item.physicalCacheKey &&
          cur.item.isCueTrack &&
          item.isCueTrack;
      final cueStartMs = item.isCueTrack ? (item.cueStartMs ?? 0) : 0;
      final initialDur = _trackRelativeDuration(item, Duration.zero);
      final cachedTag = AudioTagService.instance.getCached(item);
      final keepCover = samePhysical ? cur.coverBytes : null;

      // 先立即刷新迷你播放栏与通知栏（CUE 曲目无需等网络/磁盘读取即可切换标题）
      state.value = MiniAudioState(
        item: item,
        title: _resolveDisplayTitle(item, cachedTag),
        artist: _resolveDisplayArtist(item, cachedTag),
        album: _resolveDisplayAlbum(item, cachedTag),
        audioTag: cachedTag,
        coverBytes: keepCover,
        lyrics: null,
        playlist: cur.playlist,
        directoryItems: cur.directoryItems,
        currentIndex: index,
        loopMode: ctrl.loopMode,
        isPlaying: true,
        position: Duration.zero,
        duration: initialDur,
      );
      unawaited(_syncNotification(includeArtwork: keepCover != null));

      if (samePhysical) {
        AppLogger.instance.log(
          'MINI_AUDIO',
          '同文件 CUE 轨道瞬时跳转: ${item.name} (start=${cueStartMs}ms)',
        );
        await Media3AudioService.instance.seek(Duration(milliseconds: cueStartMs));
        await Media3AudioService.instance.play();
      } else {
        final ps = await PlaybackSettings.load();
        final info = await AudioLoudnessService.instance.resolveForMedia3(item, ps);
        final useGapless = ps.audioGaplessEnabled && !item.isCueTrack;
        final crossfadeMs = item.isCueTrack ? 0 : ps.audioCrossfadeMs;
        await Media3AudioService.instance.open(
          uri,
          mediaId: item.cacheKey,
          startPosition: Duration(milliseconds: cueStartMs),
          playWhenReady: true,
          gainDb: info.appliedGainDb,
          gaplessEnabled: useGapless,
          crossfadeMs: crossfadeMs,
          fadeOnPlayPauseMs: ps.audioFadeOnPlayPauseMs,
        );
        _activePhysicalSourceKey = item.physicalCacheKey;
      }

      // 异步并行补齐歌词、音频 tag 与封面
      final metaResults = await Future.wait([
        LyricsService.instance.loadFor(
          item,
          siblingItems: cur.directoryItems,
        ),
        AudioTagService.instance.readFor(item),
      ]);
      final latest = state.value;
      if (_active && latest != null && latest.item.cacheKey == item.cacheKey) {
        final lyrics = metaResults[0] as LyricsDocument?;
        final audioTag = metaResults[1] as AudioTagInfo?;
        state.value = latest.copyWith(
          title: _resolveDisplayTitle(item, audioTag),
          artist: _resolveDisplayArtist(item, audioTag),
          album: _resolveDisplayAlbum(item, audioTag),
          audioTag: audioTag,
          lyrics: lyrics,
        );
        unawaited(_syncNotification(includeArtwork: false));
      }
      unawaited(_prepareNextMedia3Track());
      if (keepCover == null) {
        unawaited(_loadCoverFor(item));
      }
    } finally {
      _advancing = false;
    }
  }

  Future<void> _onMedia3AutoTransition(int index, String reason) async {
    final ctrl = _playlistCtrl;
    final cur = state.value;
    if (ctrl == null || cur == null || !_active) return;
    _advancing = true;
    try {
      await _saveProgress();
      ctrl.currentIndex = index;
      final item = ctrl.currentItem;
      _activePhysicalSourceKey = item.physicalCacheKey;
      final ps = await PlaybackSettings.load();
      final info = await AudioLoudnessService.instance.resolveForMedia3(item, ps);
      unawaited(Media3AudioService.instance.setLoudnessGain(info.appliedGainDb));
      final metaResults = await Future.wait([
        LyricsService.instance.loadFor(
          item,
          siblingItems: cur.directoryItems,
        ),
        AudioTagService.instance.readFor(item),
      ]);
      final lyrics = metaResults[0] as LyricsDocument?;
      final audioTag = metaResults[1] as AudioTagInfo?;
      state.value = MiniAudioState(
        item: item,
        title: _resolveDisplayTitle(item, audioTag),
        artist: _resolveDisplayArtist(item, audioTag),
        album: _resolveDisplayAlbum(item, audioTag),
        audioTag: audioTag,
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
    if (!_active || ctrl == null) return;
    final ps = await PlaybackSettings.load();
    final curItem = state.value?.item;
    final needPreQueue = ps.audioGaplessEnabled || ps.audioCrossfadeMs > 0;
    if (!needPreQueue || (curItem != null && curItem.isCueTrack)) {
      await Media3AudioService.instance.setNextMediaItem();
      return;
    }
    final target = ctrl.resolveNextIndex(fromCompletion: true);
    if (target == null || target == -1 || target == ctrl.currentIndex) {
      await Media3AudioService.instance.setNextMediaItem();
      return;
    }
    final nextItem = ctrl.playlist[target];
    if (nextItem.isCueTrack) {
      await Media3AudioService.instance.setNextMediaItem();
      return;
    }
    final nextGain = await AudioLoudnessService.instance.resolveForMedia3(
      nextItem,
      ps,
      triggerAutoScan: false,
      updateCurrent: false,
    );
    final nextUri = nextItem.sourceType == MediaSourceType.local
        ? nextItem.path
        : SmbStreamProxy.instance.buildUrl(
            serverId: nextItem.requireServerId(),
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

  /// 完全停止并释放音频播放会话（关闭控制栏按钮或切换新会话前调用）。
  /// [cancelProxyStreams] 与 [stopForegroundService] 在“立即切换新曲目”场景可置为 false，
  /// 避免异步销毁误杀新曲目的流或前台服务。
  Future<void> stopAndDispose({
    bool cancelProxyStreams = true,
    bool stopForegroundService = true,
  }) async {
    if (!_active && state.value == null) return;
    // 立即同步取消订阅并清空活跃状态，避免 await _saveProgress() 期间触发旧专辑事件或竞态
    final snapshot = state.value;
    final prevName = snapshot?.item.name ?? '';
    final prevMediaId = snapshot?.item.cacheKey;
    _saveTimer?.cancel();
    _saveTimer = null;
    _cancelSubs();
    _active = false;
    _activePhysicalSourceKey = null;
    _playlistCtrl = null;
    state.value = null;
    BackgroundPlaybackService.instance.clearCommandHandler(this);
    if (snapshot != null) {
      await _saveProgressSnapshot(snapshot);
    }
    if (stopForegroundService) {
      await BackgroundPlaybackService.instance.stop();
    }
    if (cancelProxyStreams) {
      SmbStreamProxy.instance.cancelPlaybackStreams();
    }
    try {
      await Media3AudioService.instance.stop(expectedMediaId: prevMediaId);
    } catch (e) {
      AppLogger.instance.log('MINI_AUDIO_PLAYER_SERVICE', '捕获异常(L651): $e');
    }
    if (prevName.isNotEmpty) {
      AppLogger.instance.log(
        'MINI_AUDIO',
        '已完全停止并关闭后台音频 (Media3): $prevName',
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
    await _saveProgressSnapshot(cur);
  }

  Future<void> _saveProgressSnapshot(MiniAudioState cur) async {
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
