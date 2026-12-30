import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:volume_controller/volume_controller.dart';

import '../models/browser_item.dart';
import '../models/browser_settings.dart';
import '../models/playback_settings.dart';
import '../services/app_database.dart';
import '../services/app_logger.dart';
import '../services/audio_loudness_service.dart';
import '../services/audio_tag_service.dart';
import '../services/background_playback_service.dart';
import '../services/lyrics_service.dart';
import '../services/netease_lyric_service.dart';
import '../services/media3_audio_service.dart';
import '../services/media_history_service.dart';
import '../services/mini_audio_player_service.dart';
import '../services/playlist_controller.dart';
import '../services/smb_stream_proxy.dart';
import '../services/thumbnail_service.dart';
import '../services/album_folder_cover_service.dart';
import '../widgets/album_cover_picker_sheet.dart';
import '../widgets/audio_equalizer_sheet.dart';
import '../widgets/audio_player_view.dart';
import '../widgets/audio_signal_path_sheet.dart';
import '../widgets/netease_lyric_picker_sheet.dart';

/// 专为 Android 纯音频打造的 Media3 (ExoPlayer) 播放页面。
///
/// - 复用 `AudioPlayerView` 完整 UI（封面/歌词双态、横竖屏分栏、歌词排版设置）；
/// - 退出页面时无缝将播放控制移交给 `MiniAudioPlayerService`（底层 ExoPlayer 不中断）；
/// - 视频播放继续走 `PlayerScreen`（mpv / media_kit），两者互不干扰。
class AudioPlayerScreen extends StatefulWidget {
  final List<BrowserItem> playlist;
  final int initialIndex;
  final List<BrowserItem> directoryItems;
  final MiniAudioResumePayload? resumeAudio;

  const AudioPlayerScreen({
    super.key,
    required this.playlist,
    required this.initialIndex,
    this.directoryItems = const [],
    this.resumeAudio,
  });

  @override
  State<AudioPlayerScreen> createState() => _AudioPlayerScreenState();
}

class _AudioPlayerScreenState extends State<AudioPlayerScreen>
    with WidgetsBindingObserver {
  final Media3AudioService _audio = Media3AudioService.instance;
  late final PlaylistController _playlistCtrl;
  final List<StreamSubscription<dynamic>> _subs = [];

  PlaybackSettings _playbackSettings = const PlaybackSettings();
  Uint8List? _coverBytes;
  AudioTagInfo? _audioTag;
  LyricsDocument? _lyrics;
  int _lyricsOffsetMs = 0;
  bool _lyricsAutoDownloading = false;
  int _autoLyricSeq = 0;
  final Set<String> _autoLyricAttemptedKeys = {};
  StreamSubscription<
      ({String cacheKey, LyricsDocument? doc, SavedOnlineLyricMeta meta})>?
      _lyricSavedSub;

  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  bool _isPlaying = false;
  bool _opening = false;
  bool _cueAdvancing = false;
  String? _activePhysicalSourceKey;
  final _trackPosCtrl = StreamController<Duration>.broadcast();
  bool _isInBackground = false;
  bool _handedOffToMini = false;
  bool _isExiting = false;
  double _systemVolume = 0.5;
  DateTime _lastBgProgressSync = DateTime.fromMillisecondsSinceEpoch(0);
  Timer? _saveTimer;

  BrowserItem get _currentItem => _playlistCtrl.currentItem;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final resume = widget.resumeAudio;
    final startIdx = resume != null ? resume.currentIndex : widget.initialIndex;
    _playlistCtrl = PlaylistController(
      playlist: resume != null ? resume.playlist : widget.playlist,
      currentIndex: startIdx,
      loopMode: resume != null ? resume.loopMode : PlayLoopMode.listLoop,
    );

    if (resume != null) {
      _coverBytes = resume.coverBytes;
      _audioTag = resume.audioTag;
      _lyrics = resume.lyrics;
      _position = _audio.position;
      _duration = _audio.duration;
      _isPlaying = _audio.isPlaying;
    }

    if (resume != null) {
      _bindBackgroundCommands();
      _bindStreams();
    }
    _lyricSavedSub = NeteaseLyricService.instance.onLyricSaved.listen((evt) {
      if (!mounted || _isExiting) return;
      if (evt.cacheKey != _currentItem.cacheKey) return;
      setState(() {
        if (evt.doc != null && evt.doc!.lines.isNotEmpty) {
          _lyrics = evt.doc;
        }
        _lyricsAutoDownloading = false;
      });
      AppLogger.instance.log(
        'LYRICS',
        '播放器收到歌词保存广播并刷新 UI: ${_currentItem.name} (${evt.doc?.lines.length ?? 0} 行)',
      );
    });
    unawaited(_initVolume());

    if (resume != null) {
      unawaited(() async {
        final ps = await PlaybackSettings.load();
        final off = await LyricsService.instance.getOffsetMs(_currentItem);
        if (mounted) {
          setState(() {
            _playbackSettings = ps;
            _lyricsOffsetMs = off;
          });
        }
        if (_coverBytes == null) {
          unawaited(_loadCover(_currentItem));
        }
        if (_lyrics == null) {
          unawaited(_loadLyrics(_currentItem));
        }
        _syncBackgroundNotification(includeArtwork: true);
        unawaited(
          AudioLoudnessService.instance
              .resolveForMedia3(_currentItem, ps, triggerAutoScan: false)
              .then((_) => _prepareNextTrack()),
        );
      }());
    } else {
      unawaited(_initAndOpen());
    }
  }

  Future<void> _initVolume() async {
    try {
      VolumeController.instance.showSystemUI = false;
      final v = await VolumeController.instance.getVolume();
      if (mounted) setState(() => _systemVolume = v);
    } catch (_) {}
  }

  Future<void> _initAndOpen() async {
    // 顺序等待旧的迷你会话释放（不杀共享代理与前台服务），杜绝与新曲目 open() 竞态
    if (MiniAudioPlayerService.instance.hasActiveSession) {
      await MiniAudioPlayerService.instance.stopAndDispose(
        cancelProxyStreams: false,
        stopForegroundService: false,
      );
    }
    if (_isExiting || !mounted) return;
    _bindBackgroundCommands();
    _bindStreams();
    final ps = await PlaybackSettings.load(forceRefresh: true);
    if (_isExiting || !mounted) return;
    final savedLoop = await AppDatabase.instance.getKv('player_loop_mode_v1');
    PlayLoopMode initLoop = PlayLoopMode.listLoop;
    if (savedLoop != null) {
      for (final m in PlayLoopMode.values) {
        if (m.name == savedLoop) {
          initLoop = m;
          break;
        }
      }
    }
    if (mounted) {
      setState(() {
        _playbackSettings = ps;
        _playlistCtrl.loopMode = initLoop;
      });
    }
    await _openCurrent();
  }

  void _bindBackgroundCommands() {
    BackgroundPlaybackService.instance.setCommandHandler((cmd) {
      AppLogger.instance.log('MEDIA3', '收到通知栏控制指令: $cmd');
      if (!mounted || _isExiting) return;
      if (cmd.startsWith('seek:')) {
        final posMs = int.tryParse(cmd.substring(5));
        if (posMs != null) {
          final target = Duration(milliseconds: posMs);
          if (mounted) setState(() => _position = target);
          unawaited(_audio.seek(target));
          _syncBackgroundNotification(progressOnly: true);
        }
        return;
      }
      switch (cmd) {
        case 'playPause':
        case 'play_pause':
          unawaited(_audio.togglePlayPause());
          break;
        case 'play':
          unawaited(_audio.play());
          break;
        case 'pause':
          unawaited(_audio.pause());
          break;
        case 'next':
          unawaited(_playNext());
          break;
        case 'previous':
        case 'prev':
          unawaited(_playPrevious());
          break;
        case 'stop':
          unawaited(_audio.pause());
          unawaited(BackgroundPlaybackService.instance.stop());
          break;
      }
    }, owner: this);
  }

  void _bindStreams() {
    _subs.add(_audio.positionStream.listen((p) {
      if (!mounted) return;
      final item = _currentItem;
      if (item.isCueTrack) {
        final startMs = item.cueStartMs ?? 0;
        final endMs = item.cueEndMs;
        final relMs = (p.inMilliseconds - startMs).clamp(0, 360000000);
        _position = Duration(milliseconds: relMs);
        _trackPosCtrl.add(_position);
        if (endMs != null &&
            endMs > startMs &&
            p.inMilliseconds >= endMs &&
            !_opening &&
            !_cueAdvancing &&
            !_isExiting) {
          _cueAdvancing = true;
          unawaited(_playNext(fromCompletion: true).whenComplete(() {
            _cueAdvancing = false;
          }));
        }
      } else {
        _position = p;
        _trackPosCtrl.add(p);
      }
      if (_isInBackground) {
        if (_isPlaying &&
            _playbackSettings.audioBackgroundPlayback &&
            DateTime.now().difference(_lastBgProgressSync).inSeconds >= 2) {
          _syncBackgroundNotification(progressOnly: true);
        }
      }
    }));

    _subs.add(_audio.durationStream.listen((d) {
      if (!mounted) return;
      final item = _currentItem;
      Duration effectiveDur = d;
      if (item.isCueTrack) {
        final startMs = item.cueStartMs ?? 0;
        final endMs = item.cueEndMs;
        if (endMs != null && endMs > startMs) {
          effectiveDur = Duration(milliseconds: endMs - startMs);
        } else if (d.inMilliseconds > startMs) {
          effectiveDur = Duration(milliseconds: d.inMilliseconds - startMs);
        }
      }
      setState(() => _duration = effectiveDur);
      if (_isPlaying && _playbackSettings.audioBackgroundPlayback) {
        _syncBackgroundNotification(progressOnly: true);
      }
    }));

    _subs.add(_audio.playingStream.listen((playing) {
      if (!mounted) return;
      setState(() => _isPlaying = playing);
      _syncBackgroundNotification(includeArtwork: false);
    }));

    _subs.add(_audio.mediaItemTransitionStream.listen((evt) {
      if (!mounted || _isExiting) return;
      final mediaId = evt.mediaId;
      if (mediaId == null || mediaId.isEmpty) return;
      final nextIdx = _playlistCtrl.playlist.indexWhere((e) => e.cacheKey == mediaId);
      if (nextIdx < 0 || nextIdx == _playlistCtrl.currentIndex) return;
      unawaited(_onNativeAutoTransition(nextIdx, evt.reason));
    }));

    _subs.add(_audio.completedStream.listen((done) {
      if (done && !_opening) {
        _position = Duration.zero;
        unawaited(_playNext(fromCompletion: true));
      }
    }));

    _subs.add(_audio.errorStream.listen((err) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('音频播放失败：$err')),
      );
    }));

    _saveTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      unawaited(_saveProgress());
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_isExiting) return;
    if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) {
      _isInBackground = true;
      if (_playbackSettings.audioBackgroundPlayback) {
        if (_isPlaying) {
          _syncBackgroundNotification(includeArtwork: true);
        }
        AppLogger.instance.log('MEDIA3', '音频进入后台播放模式: ${_currentItem.name}');
      } else if (_isPlaying) {
        unawaited(_audio.pause());
      }
    } else if (state == AppLifecycleState.resumed) {
      _isInBackground = false;
      if (mounted) {
        setState(() {
          _position = _audio.position;
          _duration = _audio.duration;
          _isPlaying = _audio.isPlaying;
        });
      }
    }
  }

  String _resolveUri(BrowserItem item) {
    if (item.sourceType == MediaSourceType.local) {
      return item.path;
    }
    return SmbStreamProxy.instance.buildUrl(
      serverId: item.requireServerId(),
      smbPath: item.path,
      size: item.size,
      isWebDav: item.sourceType == MediaSourceType.webdav,
    );
  }

  Future<void> _openCurrent() async {
    _opening = true;
    final item = _currentItem;
    if (mounted) {
      setState(() {
        _coverBytes = null;
        _audioTag = null;
        _lyrics = null;
        _lyricsAutoDownloading = false;
        _position = Duration.zero;
        _duration = Duration.zero;
      });
    }
    try {
      // CUE 虚拟分轨切换：若底层物理音频文件未变，直接 seek 到新曲目起点实现零延迟瞬切！
      if (item.isCueTrack) {
        final cueStart = Duration(milliseconds: item.cueStartMs ?? 0);
        final cueDur = (item.cueEndMs != null && item.cueEndMs! > (item.cueStartMs ?? 0))
            ? Duration(milliseconds: item.cueEndMs! - (item.cueStartMs ?? 0))
            : Duration.zero;
        if (mounted && cueDur > Duration.zero) {
          setState(() => _duration = cueDur);
        }
        if (_activePhysicalSourceKey == item.physicalCacheKey) {
          AppLogger.instance.log(
            'CUE_PLAY',
            '同整轨瞬切: "${item.name}" -> ${cueStart.inMilliseconds}ms',
          );
          await _audio.seek(cueStart);
          await _audio.play();
          if (_isExiting || !mounted || _currentItem.cacheKey != item.cacheKey) return;
          unawaited(_loadCover(item));
          unawaited(_loadLyrics(item));
          unawaited(_prepareNextTrack());
          _syncBackgroundNotification(includeArtwork: true);
          return;
        }
      }

      final saved = (!item.isCueTrack && _playbackSettings.rememberAudioPosition)
          ? await MediaHistoryService.instance.getProgress(item.cacheKey)
          : null;
      if (_isExiting || !mounted || _currentItem.cacheKey != item.cacheKey) return;
      final startPos = item.isCueTrack
          ? Duration(milliseconds: item.cueStartMs ?? 0)
          : ((_playbackSettings.rememberAudioPosition &&
                  saved != null &&
                  saved.durationMs > 0 &&
                  saved.positionMs > 1500 &&
                  saved.positionMs < saved.durationMs - 5000)
              ? Duration(milliseconds: saved.positionMs)
              : Duration.zero);

      final loudnessInfo = await AudioLoudnessService.instance.resolveForMedia3(
        item,
        _playbackSettings,
      );
      if (_isExiting || !mounted || _currentItem.cacheKey != item.cacheKey) return;

      final uri = _resolveUri(item);
      final allowGapless = _playbackSettings.audioGaplessEnabled && !item.isCueTrack;
      final allowCrossfade = item.isCueTrack ? 0 : _playbackSettings.audioCrossfadeMs;
      await _audio.open(
        uri,
        mediaId: item.cacheKey,
        startPosition: startPos,
        playWhenReady: true,
        gainDb: loudnessInfo.appliedGainDb,
        gaplessEnabled: allowGapless,
        crossfadeMs: allowCrossfade,
        fadeOnPlayPauseMs: _playbackSettings.audioFadeOnPlayPauseMs,
      );
      _activePhysicalSourceKey = item.physicalCacheKey;
      if (_isExiting || !mounted || _currentItem.cacheKey != item.cacheKey) return;
      unawaited(_loadCover(item));
      unawaited(_loadLyrics(item));
      unawaited(_prepareNextTrack());
      _syncBackgroundNotification(includeArtwork: true);
    } catch (e, st) {
      AppLogger.instance.log('MEDIA3', '打开音频异常(${item.name}): $e\n$st');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('音频加载失败：$e')),
        );
      }
    } finally {
      _opening = false;
    }
  }


  Future<void> _onNativeAutoTransition(int nextIdx, String reason) async {
    await _saveProgress();
    _playlistCtrl.currentIndex = nextIdx;
    final item = _currentItem;
    if (mounted) {
      setState(() {
        _coverBytes = null;
        _audioTag = null;
        _lyrics = null;
        _lyricsAutoDownloading = false;
        _position = Duration.zero;
        _duration = Duration.zero;
      });
    }
    AppLogger.instance.log(
      'MEDIA3',
      '同步原生无缝切换($reason): idx=$nextIdx ${item.name}',
    );
    final info = await AudioLoudnessService.instance.resolveForMedia3(
      item,
      _playbackSettings,
    );
    // 确保原生端收到最新响度增益（跨模式/专辑均值或后台补扫更新时也能准确生效）
    unawaited(_audio.setLoudnessGain(info.appliedGainDb));
    unawaited(_loadCover(item));
    unawaited(_loadLyrics(item));
    unawaited(_prepareNextTrack());
    _syncBackgroundNotification(includeArtwork: true);
  }

  Future<void> _prepareNextTrack() async {
    if (_isExiting || !mounted) return;
    final needPreQueue = _playbackSettings.audioGaplessEnabled ||
        _playbackSettings.audioCrossfadeMs > 0;
    if (!needPreQueue) {
      await _audio.setNextMediaItem();
      return;
    }
    final target = _playlistCtrl.resolveNextIndex(fromCompletion: true);
    if (target == null || target == -1 || target == _playlistCtrl.currentIndex) {
      await _audio.setNextMediaItem();
      return;
    }
    final nextItem = _playlistCtrl.playlist[target];
    if (_currentItem.isCueTrack || nextItem.isCueTrack) {
      await _audio.setNextMediaItem();
      return;
    }
    final nextGain = await AudioLoudnessService.instance.resolveForMedia3(
      nextItem,
      _playbackSettings,
      triggerAutoScan: false,
      updateCurrent: false,
    );
    if (_isExiting || !mounted) return;
    final nextUri = _resolveUri(nextItem);
    await _audio.setNextMediaItem(
      uri: nextUri,
      mediaId: nextItem.cacheKey,
      gainDb: nextGain.appliedGainDb,
    );
  }

  Future<void> _loadCover(BrowserItem item) async {
    final bytes = await ThumbnailService.instance.getAudioCoverForPlayer(item);
    if (mounted && _currentItem.cacheKey == item.cacheKey) {
      setState(() => _coverBytes = bytes);
      _syncBackgroundNotification(includeArtwork: true);
    }
  }

  Future<void> _showCoverPickerSheet() async {
    final item = _currentItem;
    final rawBytes = await showAlbumCoverPickerSheet(
      context,
      currentItem: item,
    );
    if (rawBytes == null || rawBytes.isEmpty || !mounted) return;
    final dirKey = AlbumFolderCoverService.buildDirKeyForItem(item);
    final hdBytes = await AlbumFolderCoverService.instance.setManualCover(
      dirKey,
      rawBytes,
      albumItems: _playlistCtrl.playlist,
    );
    if (!mounted) return;
    if (hdBytes == null || hdBytes.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('封面图片解析失败，请尝试其他图片')),
      );
      return;
    }
    if (_currentItem.cacheKey == item.cacheKey ||
        AlbumFolderCoverService.buildDirKeyForItem(_currentItem) == dirKey) {
      setState(() => _coverBytes = hdBytes);
      _syncBackgroundNotification(includeArtwork: true);
    }
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('已设为当前专辑文件夹封面')),
    );
  }

  Future<void> _loadLyrics(BrowserItem item, {bool forceReload = false}) async {
    final results = await Future.wait([
      LyricsService.instance.loadFor(
        item,
        siblingItems: widget.directoryItems,
        forceReload: forceReload,
      ),
      LyricsService.instance.getOffsetMs(item),
      AudioTagService.instance.readFor(item),
    ]);
    if (mounted && _currentItem.cacheKey == item.cacheKey) {
      final doc = results[0] as LyricsDocument?;
      final tag = results[2] as AudioTagInfo?;
      setState(() {
        _lyrics = doc;
        _lyricsOffsetMs = results[1] as int;
        _audioTag = tag;
      });
      if ((doc == null || doc.isEmpty) && _playbackSettings.audioShowLyrics) {
        unawaited(_maybeAutoDownloadLyrics(item));
      }
    }
  }

  Future<void> _maybeAutoDownloadLyrics(BrowserItem item) async {
    if (!item.isAudio || _isExiting) return;
    final key = item.cacheKey;
    if (_autoLyricAttemptedKeys.contains(key)) return;
    final browser = await BrowserSettings.load();
    if (!browser.expNeteaseLyricDownload) return;
    if (!_playbackSettings.audioShowLyrics) return;
    if (_lyrics != null && !_lyrics!.isEmpty) return;

    final override = await LyricsService.instance.getOverride(item);
    if (override == LyricsService.overrideOff || override == '__none__') return;
    if (_isExiting || !mounted || _currentItem.cacheKey != key) return;

    // 若本地已存在缓存 LRC（例如刚由上一轮下载完成），直接加载避免重复请求
    final existingLrc = await NeteaseLyricService.instance.readCachedLrc(item);
    if (existingLrc != null && existingLrc.trim().isNotEmpty) {
      final doc = LyricsService.parseLrc(existingLrc, source: 'netease:lrc');
      if (doc != null && doc.lines.isNotEmpty) {
        LyricsService.instance.putCache(key, doc);
        if (mounted && _currentItem.cacheKey == key) {
          setState(() {
            _lyrics = doc;
            _lyricsAutoDownloading = false;
          });
          AppLogger.instance.log(
            'LYRICS',
            '命中本地已缓存网易云歌词并直接显示: ${item.name} (${doc.lines.length} 行)',
          );
        }
        return;
      }
    }

    _autoLyricAttemptedKeys.add(key);
    final seq = ++_autoLyricSeq;
    setState(() => _lyricsAutoDownloading = true);
    AppLogger.instance.log('LYRICS', '开始后台自动下载歌词(seq=$seq): ${item.name}');

    // 兜底看门狗：避免异常网络状况下永远卡在“正在后台搜索并下载歌词…”
    final watchdog = Timer(const Duration(seconds: 25), () {
      if (mounted && seq == _autoLyricSeq && _lyricsAutoDownloading) {
        AppLogger.instance.log('LYRICS', '后台下载歌词超时复位状态(seq=$seq): ${item.name}');
        setState(() => _lyricsAutoDownloading = false);
      }
    });

    try {
      final saved = await NeteaseLyricService.instance.autoMatchAndDownload(
        item,
        playerDurationMs: _duration.inMilliseconds > 0
            ? _duration.inMilliseconds
            : null,
      );
      AppLogger.instance.log(
        'LYRICS',
        'autoMatchAndDownload 返回(seq=$seq): saved=${saved != null}, mounted=$mounted, isExiting=$_isExiting, keyMatch=${_currentItem.cacheKey == key}',
      );
      if (saved != null && !_isExiting && mounted && _currentItem.cacheKey == key) {
        final rawText = saved.rawLrc ??
            await NeteaseLyricService.instance.readCachedLrc(item);
        LyricsDocument? doc;
        if (rawText != null && rawText.trim().isNotEmpty) {
          doc = LyricsService.parseLrc(rawText, source: 'netease:lrc');
          if (doc != null && doc.lines.isNotEmpty) {
            LyricsService.instance.putCache(key, doc);
          }
        }
        if (mounted && _currentItem.cacheKey == key) {
          setState(() {
            if (doc != null && doc.lines.isNotEmpty) {
              _lyrics = doc;
            }
            _lyricsAutoDownloading = false;
          });
          AppLogger.instance.log(
            'LYRICS',
            '自动下载完成并即时刷新界面(seq=$seq): ${item.name} (${doc?.lines.length ?? 0} 行)',
          );
          return;
        }
      }
    } catch (e) {
      AppLogger.instance.log('LYRICS', '自动下载歌词流程异常(seq=$seq, ${item.name}): $e');
    } finally {
      watchdog.cancel();
      if (mounted && seq == _autoLyricSeq && _lyricsAutoDownloading) {
        setState(() => _lyricsAutoDownloading = false);
        AppLogger.instance.log('LYRICS', '结束后台自动下载并复位加载态(seq=$seq): ${item.name}');
      }
    }
  }

  void _syncBackgroundNotification({
    bool includeArtwork = true,
    bool progressOnly = false,
  }) {
    if (_isExiting || !_playbackSettings.audioBackgroundPlayback) return;
    if (!_isPlaying && !_isInBackground) return;
    _lastBgProgressSync = DateTime.now();
    if (progressOnly) {
      unawaited(
        BackgroundPlaybackService.instance.updateProgress(
          isPlaying: _isPlaying,
          positionMs: _position.inMilliseconds,
          durationMs: _duration.inMilliseconds,
        ),
      );
      return;
    }
    final item = _currentItem;
    final cueTitle = item.isCueTrack ? item.cueTitle?.trim() : null;
    final tagTitle = _audioTag?.title?.trim();
    final title = (cueTitle != null && cueTitle.isNotEmpty)
        ? cueTitle
        : (tagTitle != null && tagTitle.isNotEmpty)
            ? tagTitle
            : AudioTagService.stripExtension(item.name);
    final cueArtist = item.isCueTrack ? item.cuePerformer?.trim() : null;
    final tagArtist = _audioTag?.artist?.trim();
    final subtitle = (cueArtist != null && cueArtist.isNotEmpty)
        ? cueArtist
        : (tagArtist != null && tagArtist.isNotEmpty)
            ? tagArtist
            : (_isPlaying ? '正在后台播放音频 (Media3)' : '音频已暂停');
    unawaited(
      BackgroundPlaybackService.instance.startOrUpdate(
        title: title,
        subtitle: subtitle,
        isPlaying: _isPlaying,
        positionMs: _position.inMilliseconds,
        durationMs: _duration.inMilliseconds,
        artwork: _coverBytes,
        includeArtwork: includeArtwork,
        manageAudioFocus: false,
      ),
    );
  }

  Future<void> _saveProgress() async {
    final item = _currentItem;
    final posMs = _position.inMilliseconds;
    final durMs = _duration.inMilliseconds;
    if (posMs <= 0 && durMs <= 0) return;
    await MediaHistoryService.instance.savePosition(
      item.cacheKey,
      posMs,
      itemName: item.name,
      sourceType: item.sourceType.name,
      smbServerId: item.smbServerId,
      itemPath: item.path,
      fileSize: item.size,
    );
    if (durMs > 0) {
      await MediaHistoryService.instance.saveDuration(item.cacheKey, durMs);
    }
  }

  Future<void> _playNext({bool fromCompletion = false}) async {
    final target = _playlistCtrl.resolveNextIndex(fromCompletion: fromCompletion);
    if (target == null) return;
    if (target == -1) {
      await _audio.seek(Duration.zero);
      await _audio.play();
      _syncBackgroundNotification(progressOnly: true);
      return;
    }
    await _saveProgress();
    _playlistCtrl.currentIndex = target;
    await _openCurrent();
  }

  Future<void> _playPrevious() async {
    final target = _playlistCtrl.resolvePrevIndex();
    if (target == null) return;
    if (target == -1) {
      await _audio.seek(Duration.zero);
      await _audio.play();
      return;
    }
    await _saveProgress();
    _playlistCtrl.currentIndex = target;
    await _openCurrent();
  }

  void _cycleLoopMode() {
    final next = _playlistCtrl.cycleMode();
    setState(() {});
    unawaited(AppDatabase.instance.setKv('player_loop_mode_v1', next.name));
    unawaited(_prepareNextTrack());
  }

  Future<void> _exitToMini() async {
    if (_isExiting) return;
    _isExiting = true;
    _handedOffToMini = true;
    _saveTimer?.cancel();
    await _saveProgress();

    MiniAudioPlayerService.instance.attach(
      item: _currentItem,
      playlist: _playlistCtrl.playlist,
      directoryItems: widget.directoryItems,
      currentIndex: _playlistCtrl.currentIndex,
      loopMode: _playlistCtrl.loopMode,
      audioTag: _audioTag,
      coverBytes: _coverBytes,
      lyrics: _lyrics,
      position: _position,
      duration: _duration,
      isPlaying: _isPlaying,
    );

    if (mounted) {
      Navigator.of(context).pop(true);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _saveTimer?.cancel();
    _lyricSavedSub?.cancel();
    unawaited(_trackPosCtrl.close());
    for (final s in _subs) {
      s.cancel();
    }
    if (!_handedOffToMini) {
      BackgroundPlaybackService.instance.clearCommandHandler(this);
      unawaited(BackgroundPlaybackService.instance.stop());
      unawaited(_audio.stop(expectedMediaId: _currentItem.cacheKey));
    }
    super.dispose();
  }

  Future<void> _showPlaylistSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF181A24),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 14, 18, 8),
              child: Row(
                children: [
                  const Text(
                    '播放列表',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const Spacer(),
                  Text(
                    '共 ${_playlistCtrl.playlist.length} 首',
                    style: TextStyle(
                      color: Colors.white.withValues(alpha: 0.6),
                      fontSize: 13,
                    ),
                  ),
                ],
              ),
            ),
            const Divider(height: 1, color: Colors.white12),
            Flexible(
              child: _CenteredPlaylistView(
                playlist: _playlistCtrl.playlist,
                currentIndex: _playlistCtrl.currentIndex,
                onSelect: (i) async {
                  Navigator.pop(ctx);
                  if (i == _playlistCtrl.currentIndex) return;
                  await _saveProgress();
                  _playlistCtrl.currentIndex = i;
                  await _openCurrent();
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _showLyricsSheet() async {
    final item = _currentItem;
    final currentOverride = await LyricsService.instance.getOverride(item);
    final lyricFiles = LyricsService.listSiblingLyrics(widget.directoryItems);
    final savedOnline = await NeteaseLyricService.instance.getSavedMeta(item);
    final browser = await BrowserSettings.load();
    if (!mounted) return;

    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF181A24),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) {
        Widget buildOption({
          required IconData icon,
          required String title,
          String? subtitle,
          required bool selected,
          required Future<void> Function() onTap,
        }) {
          return ListTile(
            leading: Icon(
              selected ? Icons.check_circle_rounded : icon,
              color: selected ? const Color(0xFF4F8EF7) : Colors.white70,
            ),
            title: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: selected ? const Color(0xFF4F8EF7) : Colors.white,
                fontWeight: selected ? FontWeight.w700 : FontWeight.normal,
              ),
            ),
            subtitle: subtitle != null
                ? Text(
                    subtitle,
                    style: TextStyle(
                      color: Colors.white.withValues(alpha: 0.55),
                      fontSize: 12,
                    ),
                  )
                : null,
            onTap: () async {
              Navigator.pop(ctx);
              await onTap();
            },
          );
        }

        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(18, 14, 18, 8),
                child: Row(
                  children: [
                    const Text(
                      '选择歌词',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const Spacer(),
                    Text(
                      '外挂 ${lyricFiles.length} 个',
                      style: TextStyle(
                        color: Colors.white.withValues(alpha: 0.6),
                        fontSize: 13,
                      ),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1, color: Colors.white12),
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    buildOption(
                      icon: Icons.auto_awesome_outlined,
                      title: '自动匹配',
                      subtitle: '同名优先，未匹配项使用 Bigram Dice 模糊匹配',
                      selected: currentOverride == null || currentOverride.isEmpty,
                      onTap: () async {
                        await LyricsService.instance.setOverride(item, null);
                        await _loadLyrics(item, forceReload: true);
                      },
                    ),
                    buildOption(
                      icon: Icons.audio_file_outlined,
                      title: '仅使用内嵌歌词',
                      selected: currentOverride == '__embedded__',
                      onTap: () async {
                        await LyricsService.instance.setOverride(item, '__embedded__');
                        await _loadLyrics(item, forceReload: true);
                      },
                    ),
                    if (browser.expNeteaseLyricDownload || savedOnline != null)
                      buildOption(
                        icon: Icons.cloud_download_outlined,
                        title: '在线搜索 / 更换歌词（网易云）',
                        subtitle: savedOnline != null
                            ? '已缓存：${savedOnline.title} - ${savedOnline.artist}（${savedOnline.matchPercent}%）'
                            : '模糊搜索并保存到本地 LRC',
                        selected: currentOverride == LyricsService.overrideNetease,
                        onTap: () async {
                          final changed = await NeteaseLyricPickerSheet.show(
                            context,
                            item: item,
                            durationMs: _duration.inMilliseconds > 0
                                ? _duration.inMilliseconds
                                : null,
                          );
                          if (changed) {
                            await LyricsService.instance.setOverride(item, null);
                            await _loadLyrics(item, forceReload: true);
                          }
                        },
                      ),
                    buildOption(
                      icon: Icons.subtitles_off_outlined,
                      title: '关闭歌词',
                      selected: currentOverride == LyricsService.overrideOff ||
                          currentOverride == '__none__',
                      onTap: () async {
                        await LyricsService.instance.setOverride(
                          item,
                          LyricsService.overrideOff,
                        );
                        await _loadLyrics(item, forceReload: true);
                      },
                    ),
                    if (lyricFiles.isNotEmpty) ...[
                      const Divider(height: 1, color: Colors.white12),
                      ...lyricFiles.map(
                        (lf) => buildOption(
                          icon: Icons.description_outlined,
                          title: lf.name,
                          selected: currentOverride == lf.path,
                          onTap: () async {
                            await LyricsService.instance.setOverride(item, lf.path);
                            await _loadLyrics(item, forceReload: true);
                          },
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _showAppearanceSheet() async {
    final item = _currentItem;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF181A24),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          Future<void> updateSettings(PlaybackSettings next) async {
            setState(() => _playbackSettings = next);
            setModalState(() {});
            await next.save();
          }

          Future<void> updateOffset(int nextMs) async {
            final clamped = nextMs.clamp(-40000, 40000);
            setState(() => _lyricsOffsetMs = clamped);
            setModalState(() {});
            await LyricsService.instance.setOffsetMs(item, clamped);
          }

          final offsetSec = _lyricsOffsetMs / 1000.0;
          final offsetText = offsetSec == 0
              ? '0.0s'
              : '${offsetSec > 0 ? '+' : ''}${offsetSec.toStringAsFixed(1)}s';

          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 14, 20, 18),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Text(
                          '歌词排版与时间轴',
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const Spacer(),
                        TextButton(
                          onPressed: () {
                            updateSettings(_playbackSettings.copyWith(
                              lyricsFontSize: 25.0,
                              lyricsLineHeight: 1.28,
                              lyricsLetterSpacing: -0.2,
                              lyricsLineSpacing: 10.0,
                              lyricsCenterAlign: false,
                            ));
                          },
                          child: const Text('重置排版'),
                        ),
                      ],
                    ),
                    const Divider(height: 12, color: Colors.white12),
                    Text(
                      '时间轴偏移：$offsetText（正数提前，负数延后）',
                      style: const TextStyle(color: Colors.white70, fontSize: 13),
                    ),
                    const SizedBox(height: 6),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        OutlinedButton(
                          onPressed: () => updateOffset(_lyricsOffsetMs - 500),
                          child: const Text('-0.5s'),
                        ),
                        OutlinedButton(
                          onPressed: () => updateOffset(_lyricsOffsetMs - 100),
                          child: const Text('-0.1s'),
                        ),
                        OutlinedButton(
                          onPressed: () => updateOffset(0),
                          child: const Text('归零'),
                        ),
                        OutlinedButton(
                          onPressed: () => updateOffset(_lyricsOffsetMs + 100),
                          child: const Text('+0.1s'),
                        ),
                        OutlinedButton(
                          onPressed: () => updateOffset(_lyricsOffsetMs + 500),
                          child: const Text('+0.5s'),
                        ),
                      ],
                    ),
                    Slider(
                      value: _lyricsOffsetMs.toDouble().clamp(-40000.0, 40000.0),
                      min: -40000,
                      max: 40000,
                      divisions: 800,
                      onChanged: (v) => updateOffset((v / 100).round() * 100),
                    ),
                    const Divider(height: 12, color: Colors.white12),
                    Text(
                      '字体大小：${_playbackSettings.lyricsFontSize.toStringAsFixed(0)} px',
                      style: const TextStyle(color: Colors.white70, fontSize: 13),
                    ),
                    Slider(
                      value: _playbackSettings.lyricsFontSize,
                      min: 16,
                      max: 38,
                      divisions: 22,
                      onChanged: (v) => updateSettings(
                        _playbackSettings.copyWith(lyricsFontSize: v),
                      ),
                    ),
                    Text(
                      '行高：${_playbackSettings.lyricsLineHeight.toStringAsFixed(2)}',
                      style: const TextStyle(color: Colors.white70, fontSize: 13),
                    ),
                    Slider(
                      value: _playbackSettings.lyricsLineHeight,
                      min: 1.0,
                      max: 2.0,
                      divisions: 20,
                      onChanged: (v) => updateSettings(
                        _playbackSettings.copyWith(lyricsLineHeight: v),
                      ),
                    ),
                    Text(
                      '字间距：${_playbackSettings.lyricsLetterSpacing.toStringAsFixed(1)}',
                      style: const TextStyle(color: Colors.white70, fontSize: 13),
                    ),
                    Slider(
                      value: _playbackSettings.lyricsLetterSpacing,
                      min: -1.0,
                      max: 4.0,
                      divisions: 50,
                      onChanged: (v) => updateSettings(
                        _playbackSettings.copyWith(lyricsLetterSpacing: v),
                      ),
                    ),
                    Text(
                      '行间距：${_playbackSettings.lyricsLineSpacing.toStringAsFixed(0)} px',
                      style: const TextStyle(color: Colors.white70, fontSize: 13),
                    ),
                    Slider(
                      value: _playbackSettings.lyricsLineSpacing,
                      min: 2,
                      max: 28,
                      divisions: 26,
                      onChanged: (v) => updateSettings(
                        _playbackSettings.copyWith(lyricsLineSpacing: v),
                      ),
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text(
                        '居中对齐',
                        style: TextStyle(color: Colors.white, fontSize: 14),
                      ),
                      value: _playbackSettings.lyricsCenterAlign,
                      onChanged: (v) => updateSettings(
                        _playbackSettings.copyWith(lyricsCenterAlign: v),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _exitToMini();
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: AudioPlayerView(
          title: (_currentItem.isCueTrack &&
                  (_currentItem.cueTitle?.trim().isNotEmpty ?? false))
              ? _currentItem.cueTitle!.trim()
              : ((_audioTag?.title?.trim().isNotEmpty ?? false)
                  ? _audioTag!.title!.trim()
                  : AudioTagService.stripExtension(_currentItem.name)),
          artist: (_currentItem.isCueTrack &&
                  (_currentItem.cuePerformer?.trim().isNotEmpty ?? false))
              ? _currentItem.cuePerformer!.trim()
              : _audioTag?.artist?.trim(),
          coverBytes: _coverBytes,
          lyrics: _lyrics,
          isPlaying: _isPlaying,
          positionStream: _trackPosCtrl.stream,
          initialPosition: _position,
          duration: _duration,
          loopMode: _playlistCtrl.loopMode,
          volume: _systemVolume,
          canGoPrev: _playlistCtrl.canGoPrev,
          canGoNext: _playlistCtrl.canGoNext,
          onTogglePlay: () => unawaited(_audio.togglePlayPause()),
          onSeek: (target) {
            final absTarget = _currentItem.isCueTrack
                ? Duration(
                    milliseconds: (_currentItem.cueStartMs ?? 0) +
                        target.inMilliseconds,
                  )
                : target;
            unawaited(_audio.seek(absTarget));
          },
          onPrev: _playlistCtrl.canGoPrev ? () => unawaited(_playPrevious()) : null,
          onNext: _playlistCtrl.canGoNext ? () => unawaited(_playNext()) : null,
          onCycleMode: _cycleLoopMode,
          onVolumeChanged: (v) {
            final clamped = v.clamp(0.0, 1.0);
            setState(() => _systemVolume = clamped);
            unawaited(VolumeController.instance.setVolume(clamped));
          },
          onOpenPlaylist: _showPlaylistSheet,
          onPickLyrics: _showLyricsSheet,
          onOpenSettings: _showAppearanceSheet,
          onOpenEqualizer: () => unawaited(AudioEqualizerSheet.show(context)),
          onPickCover: () => unawaited(_showCoverPickerSheet()),
          onOpenAudioInfo: () => unawaited(
            showAudioSignalPathSheet(
              context,
              item: _currentItem,
              settings: _playbackSettings,
              duration: _duration,
            ),
          ),
          lyricsFontSize: _playbackSettings.lyricsFontSize,
          lyricsLineHeight: _playbackSettings.lyricsLineHeight,
          lyricsLetterSpacing: _playbackSettings.lyricsLetterSpacing,
          lyricsLineSpacing: _playbackSettings.lyricsLineSpacing,
          lyricsCenterAlign: _playbackSettings.lyricsCenterAlign,
          lyricsOffsetMs: _lyricsOffsetMs,
          lyricsAutoDownloading: _lyricsAutoDownloading,
          initialShowLyrics: _playbackSettings.audioShowLyrics,
          onToggleLyrics: (shown) {
            final next = _playbackSettings.copyWith(audioShowLyrics: shown);
            setState(() => _playbackSettings = next);
            unawaited(next.save());
            if (shown && (_lyrics == null || _lyrics!.isEmpty)) {
              unawaited(_maybeAutoDownloadLyrics(_currentItem));
            }
          },
          onBack: _exitToMini,
        ),
      ),
    );
  }
}


class _CenteredPlaylistView extends StatefulWidget {
  final List<BrowserItem> playlist;
  final int currentIndex;
  final ValueChanged<int> onSelect;

  const _CenteredPlaylistView({
    required this.playlist,
    required this.currentIndex,
    required this.onSelect,
  });

  @override
  State<_CenteredPlaylistView> createState() => _CenteredPlaylistViewState();
}

class _CenteredPlaylistViewState extends State<_CenteredPlaylistView> {
  static const double _itemExtent = 56.0;
  ScrollController? _scrollCtrl;
  bool _centered = false;

  @override
  void dispose() {
    _scrollCtrl?.dispose();
    super.dispose();
  }

  double _calcTargetOffset(double viewportHeight) {
    final totalH = widget.playlist.length * _itemExtent;
    final maxExtent = (totalH - viewportHeight).clamp(0.0, double.infinity);
    final raw =
        widget.currentIndex * _itemExtent + _itemExtent / 2 - viewportHeight / 2;
    return raw.clamp(0.0, maxExtent);
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxH = constraints.maxHeight;
        final totalH = widget.playlist.length * _itemExtent;
        final effectiveH = maxH.isFinite ? maxH.clamp(0.0, totalH) : totalH;
        final target = _calcTargetOffset(effectiveH);

        if (_scrollCtrl == null) {
          _scrollCtrl = ScrollController(initialScrollOffset: target);
        } else if (!_centered) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted || _centered) return;
            final ctrl = _scrollCtrl;
            if (ctrl != null && ctrl.hasClients) {
              final maxExt = ctrl.position.maxScrollExtent;
              final desired = _calcTargetOffset(ctrl.position.viewportDimension)
                  .clamp(0.0, maxExt);
              if ((ctrl.offset - desired).abs() > 1.0) {
                ctrl.jumpTo(desired);
              }
              _centered = true;
            }
          });
        }

        return ListView.builder(
          controller: _scrollCtrl,
          shrinkWrap: true,
          itemExtent: _itemExtent,
          itemCount: widget.playlist.length,
          itemBuilder: (_, i) {
            final it = widget.playlist[i];
            final active = i == widget.currentIndex;
            return ListTile(
              leading: Icon(
                active ? Icons.equalizer_rounded : Icons.music_note_rounded,
                color: active ? const Color(0xFF4F8EF7) : Colors.white60,
              ),
              title: Text(
                it.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: active ? const Color(0xFF4F8EF7) : Colors.white,
                  fontWeight: active ? FontWeight.w700 : FontWeight.normal,
                ),
              ),
              onTap: () => widget.onSelect(i),
            );
          },
        );
      },
    );
  }
}
