import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:screen_brightness/screen_brightness.dart';
import 'package:volume_controller/volume_controller.dart';

import '../l10n/l10n_ext.dart';
import '../models/browser_item.dart';
import '../models/browser_settings.dart';
import '../models/smb_server.dart';
import '../models/gesture_settings.dart';
import '../models/playback_settings.dart';
import '../services/app_database.dart';
import '../services/app_logger.dart';
import '../services/lyrics_service.dart';
import '../services/netease_lyric_service.dart';
import '../services/mini_audio_player_service.dart';
import '../services/background_playback_service.dart';
import '../services/media_history_service.dart';
import '../services/playlist_controller.dart';
import '../services/remote_server_repository.dart';
import '../services/seek_preview_service.dart';
import '../services/smb2_avio_service.dart';
import '../services/smb_stream_proxy.dart';
import '../services/thumbnail_service.dart';
import '../widgets/audio_player_view.dart';
import '../widgets/netease_lyric_picker_sheet.dart';
import '../widgets/player_sheets.dart';
import '../widgets/player_stats_overlay.dart';
import '../widgets/seek_preview_debug_overlay.dart';
import '../widgets/seek_preview_overlay.dart';

class PlayerScreen extends StatefulWidget {
  final List<BrowserItem> playlist;
  final int initialIndex;
  final List<BrowserItem> directoryItems;
  final MediaSourceType? sourceType;
  final String? dirPath;
  final SmbServerConfig? smbServer;

  const PlayerScreen({
    super.key,
    required this.playlist,
    required this.initialIndex,
    this.directoryItems = const [],
    this.sourceType,
    this.dirPath,
    this.smbServer,
    this.resumeAudio,
  });

  final MiniAudioResumePayload? resumeAudio;

  @override
  State<PlayerScreen> createState() => _PlayerScreenState();
}

const String _kHwdecZeroCopyOrder = 'mediacodec,mediacodec-copy,auto-safe';

class _PlayerScreenState extends State<PlayerScreen> with WidgetsBindingObserver {
  late final Player _player;
  late final VideoController _controller;
  late int _currentIndex;

  bool _showControls = true;
  bool _locked = false;
  bool _isLandscape = true;
  BoxFit _boxFit = BoxFit.contain;
  double _speed = 1.0;
  double _lastAppliedRate = 1.0;
  bool _isLongPress2x = false;
  bool _isExiting = false;
  bool _handedOffToMini = false;
  bool _openingMedia = false;
  bool _isInBackground = false;
  bool _wasPlayingBeforeBackground = false;
  late final PlaylistController _playlistCtrl;
  DateTime _lastBgProgressSync = DateTime.fromMillisecondsSinceEpoch(0);
  Uint8List? _audioCoverBytes;
  LyricsDocument? _lyrics;
  int _lyricsOffsetMs = 0;
  bool _lyricsAutoDownloading = false;
  int _autoLyricSeq = 0;
  final Set<String> _autoLyricAttemptedKeys = {};
  StreamSubscription<
      ({String cacheKey, LyricsDocument? doc, SavedOnlineLyricMeta meta})>?
      _lyricSavedSub;
  List<BrowserItem> _externalSubtitles = [];
  String? _activeExternalSubKey;
  bool _isSpeedLocked = false;
  bool _longPressHandledToggle = false;
  bool _longPressShowFeedback = false;
  bool _longPressWillUnlock = false;
  double _longPressSlideProgress = 0.0;
  double _longPressActiveRate = 2.0;
  Timer? _hintClearTimer;
  GestureSettings _gestures = const GestureSettings();
  PlaybackSettings _playbackSettings = const PlaybackSettings();
  bool _isSliderDragging = false;
  double _sliderValueMs = 0;
  Uint8List? _seekPreviewBytes;
  int _onDemandPreviewGen = 0;
  Timer? _onDemandPreviewTimer;
  bool _showStats = false;
  bool _useHardwareDecode = true;
  PlayerStatsSnapshot? _statsSnapshot;
  bool _statsRefreshing = false;
  Timer? _statsTimer;

  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  bool _isPlaying = false;
  bool _isBuffering = true;
  double _systemVolume = 0.5;
  double _brightness = 0.5;
  bool _brightnessModified = false;
  String? _gestureHint;
  Offset? _lastDoubleTapPos;

  // Horizontal drag seek state
  static const double _seekDragThresholdPx = 28.0;
  static const double _longPressLockSlidePx = 56.0;
  bool _isDraggingSeek = false;
  bool _seekDragActive = false;
  bool _wasPlayingBeforeSeekDrag = false;
  double _dragAccumulatedDx = 0.0;
  Duration _dragStartPosition = Duration.zero;
  Duration _dragTargetPosition = Duration.zero;
  double _dragSignedDeltaMs = 0.0;
  double _dragSmoothedSpeed = 0.45;
  DateTime _lastDragTime = DateTime.now();
  Timer? _seekDebounceTimer;

  Timer? _hideTimer;
  Timer? _saveTimer;
  final List<StreamSubscription> _subs = [];

  BrowserItem get _currentItem => _playlistCtrl.currentItem;
  bool get _bgPlaybackEnabled => _currentItem.isAudio
      ? _playbackSettings.audioBackgroundPlayback
      : _playbackSettings.backgroundPlayback;

  @override
  void initState() {
    super.initState();
    ThumbnailService.instance.setPlaybackPaused(true);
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
    final resume = widget.resumeAudio;
    _currentIndex = resume != null ? resume.currentIndex : widget.initialIndex;
    _playlistCtrl = PlaylistController(
      playlist: resume != null ? resume.playlist : widget.playlist,
      currentIndex: _currentIndex,
      loopMode: resume != null ? resume.loopMode : PlayLoopMode.listLoop,
    );
    if (resume != null && resume.player != null) {
      _player = resume.player!;
      _audioCoverBytes = resume.coverBytes;
      _lyrics = resume.lyrics;
      _position = resume.position;
      _duration = resume.duration;
      _isPlaying = resume.player!.state.playing;
    } else {
      _player = Player(
        configuration: const PlayerConfiguration(
          bufferSize: 32 * 1024 * 1024,
        ),
      );
    }
    _controller = VideoController(
      _player,
      configuration: const VideoControllerConfiguration(
        enableHardwareAcceleration: true,
        hwdec: _kHwdecZeroCopyOrder,
      ),
    );

    WidgetsBinding.instance.addObserver(this);
    _bindBackgroundCommands();
    _enterSavedFullscreenOrientation();
    _initBrightness();
    _bindStreams();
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
        if (_audioCoverBytes == null) {
          unawaited(_loadAudioCover(_currentItem));
        }
      }());
    } else {
      _initAndOpen();
    }
    _resetHideTimer();
  }


  void _bindBackgroundCommands() {
    BackgroundPlaybackService.instance.setCommandHandler((cmd) {
      AppLogger.instance.log('BG', '收到通知栏控制指令: $cmd');
      if (!mounted || _isExiting) return;
      if (cmd.startsWith('seek:')) {
        final posMs = int.tryParse(cmd.substring(5));
        if (posMs != null) {
          final target = Duration(milliseconds: posMs);
          if (mounted) setState(() => _position = target);
          _player.seek(target);
          _syncBackgroundNotification(progressOnly: true);
        }
        return;
      }
      switch (cmd) {
        case 'playPause':
          _player.playOrPause();
          break;
        case 'play':
          _player.play();
          break;
        case 'pause':
          _player.pause();
          break;
        case 'next':
          _playNext();
          break;
        case 'previous':
          _playPrevious();
          break;
        case 'stop':
          _player.pause();
          BackgroundPlaybackService.instance.stop();
          break;
      }
    }, owner: this);
  }

  void _syncBackgroundNotification({
    bool includeArtwork = true,
    bool progressOnly = false,
  }) {
    if (_isExiting || !_bgPlaybackEnabled) return;
    if (!_isPlaying && !_isInBackground) return;
    _lastBgProgressSync = DateTime.now();
    if (progressOnly) {
      BackgroundPlaybackService.instance.updateProgress(
        isPlaying: _isPlaying,
        positionMs: _position.inMilliseconds,
        durationMs: _duration.inMilliseconds,
      );
      return;
    }
    final item = _currentItem;
    BackgroundPlaybackService.instance.startOrUpdate(
      title: item.name,
      subtitle: item.isAudio
          ? (_isPlaying ? '正在后台播放音频' : '音频已暂停')
          : (_isPlaying ? '正在后台播放视频' : '视频已暂停'),
      isPlaying: _isPlaying,
      positionMs: _position.inMilliseconds,
      durationMs: _duration.inMilliseconds,
      artwork: item.isAudio ? _audioCoverBytes : null,
      includeArtwork: includeArtwork,
    );
  }

  Future<void> _playNext({bool fromCompletion = false}) async {
    final target = _playlistCtrl.resolveNextIndex(fromCompletion: fromCompletion);
    if (target == null) return;
    if (target == -1) {
      await _player.seek(Duration.zero);
      await _player.play();
      _syncBackgroundNotification(progressOnly: true);
      return;
    }
    await _playIndex(target);
  }

  Future<void> _playPrevious() async {
    final target = _playlistCtrl.resolvePrevIndex();
    if (target == null) return;
    if (target == -1) {
      await _player.seek(Duration.zero);
      await _player.play();
      return;
    }
    await _playIndex(target);
  }

  void _cycleLoopMode() {
    final next = _playlistCtrl.cycleMode();
    setState(() {});
    unawaited(AppDatabase.instance.setKv('player_loop_mode_v1', next.name));
    _showHintTemporarily(PlaylistController.modeLabel(next));
    _resetHideTimer();
  }

  IconData _loopModeIcon(PlayLoopMode mode) {
    switch (mode) {
      case PlayLoopMode.listLoop:
        return Icons.repeat_rounded;
      case PlayLoopMode.singleLoop:
        return Icons.repeat_one_rounded;
      case PlayLoopMode.sequential:
        return Icons.playlist_play_rounded;
      case PlayLoopMode.shuffle:
        return Icons.shuffle_rounded;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_isExiting) return;
    if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) {
      _isInBackground = true;
      if (_bgPlaybackEnabled) {
        if (_currentItem.isVideo && _player.platform is NativePlayer) {
          (_player.platform as NativePlayer).setProperty('vid', 'no');
        }
        if (_isPlaying) {
          _syncBackgroundNotification();
        }
        AppLogger.instance.log('PLAYER', '进入后台播放模式: ${_currentItem.name}');
      } else {
        _wasPlayingBeforeBackground = _isPlaying;
        if (_isPlaying) {
          _player.pause();
        }
      }
    } else if (state == AppLifecycleState.resumed) {
      _isInBackground = false;
      if (_bgPlaybackEnabled) {
        if (_currentItem.isVideo && _player.platform is NativePlayer) {
          (_player.platform as NativePlayer).setProperty('vid', 'auto');
        }
      } else if (_wasPlayingBeforeBackground) {
        _wasPlayingBeforeBackground = false;
        _player.play();
      }
      if (mounted) setState(() {});
    }
  }

  Future<void> _enterSavedFullscreenOrientation() async {
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    final saved = await AppDatabase.instance.getKv('player_landscape_v1');
    final landscape = saved != 'false';
    _isLandscape = landscape;
    if (landscape) {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    } else {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
    }
  }

  Future<void> _restoreOrientation() async {
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    await SystemChrome.setPreferredOrientations([
      DeviceOrientation.portraitUp,
      DeviceOrientation.portraitDown,
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
  }

  Future<void> _initAndOpen() async {
    if (MiniAudioPlayerService.instance.hasActiveSession) {
      await MiniAudioPlayerService.instance.stopAndDispose();
    }
    if (_isExiting || !mounted) return;
    ThumbnailService.instance.setPlaybackPaused(true);
    final gs = await GestureSettings.load();
    final ps = await PlaybackSettings.load(forceRefresh: true);
    final savedHwdec = await AppDatabase.instance.getKv('player_hwdec_v1');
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
    final useHw = savedHwdec != 'false';
    if (mounted) {
      setState(() {
        _gestures = gs;
        _playbackSettings = ps;
        _useHardwareDecode = useHw;
        _playlistCtrl.loopMode = initLoop;
      });
    }
    try {
      await _controller.platform.future.timeout(const Duration(seconds: 3));
    } catch (_) {}
    if (_player.platform is NativePlayer) {
      final native = _player.platform as NativePlayer;
      // Fast keyframe seek (<0.5s) instead of decoding intermediate frames.
      await native.setProperty('hr-seek', 'no');
      await native.setProperty('hwdec', useHw ? _kHwdecZeroCopyOrder : 'no');
      // Larger audio output buffer (1.0s) to prevent underrun/stuttering under Android 10 background throttling.
      await native.setProperty('audio-buffer', '1.0');
      if (ps.bufferSizeMb == 0) {
        await native.setProperty('cache', 'no');
        await native.setProperty('demuxer-max-bytes', '0');
      } else {
        await native.setProperty('cache-secs', '${ps.cacheSeconds}');
        await native.setProperty(
          'demuxer-max-bytes',
          '${ps.bufferSizeMb * 1024 * 1024}',
        );
      }
    }
    await _openCurrent();
  }

  void _runTapAction(GestureAction action) {
    switch (action) {
      case GestureAction.toggleControls:
        _toggleControls();
        break;
      case GestureAction.playPause:
        final willPlay = !_isPlaying;
        _player.playOrPause();
        _showHintTemporarily(willPlay ? '继续播放' : '已暂停');
        break;
      case GestureAction.seekBackward10:
      case GestureAction.seekForward10:
        final step = _gestures.doubleTapSeekSeconds;
        final sec = action == GestureAction.seekForward10 ? step : -step;
        final target = _position + Duration(seconds: sec);
        final maxMs =
            _duration.inMilliseconds > 0 ? _duration.inMilliseconds : 0;
        _player.seek(Duration(milliseconds: target.inMilliseconds.clamp(0, maxMs)));
        _showHintTemporarily(sec > 0 ? '快进 $step 秒' : '快退 $step 秒');
        break;
      default:
        break;
    }
  }

  void _showHintTemporarily(String msg) {
    setState(() => _gestureHint = msg);
    Future.delayed(const Duration(milliseconds: 700), () {
      if (mounted && !_isDraggingSeek && !_isLongPress2x) {
        setState(() => _gestureHint = null);
      }
    });
  }

  Future<void> _restoreBrightness() async {
    if (!_brightnessModified) return;
    _brightnessModified = false;
    try {
      await ScreenBrightness().resetApplicationScreenBrightness();
    } catch (_) {}
  }

  Future<void> _initBrightness() async {
    try {
      _brightness = await ScreenBrightness().application;
    } catch (_) {}
    try {
      VolumeController.instance.showSystemUI = false;
      _systemVolume = await VolumeController.instance.getVolume();
    } catch (_) {}
  }

  void _bindStreams() {
    _subs.add(_player.stream.position.listen((p) {
      if (mounted && !_isDraggingSeek) {
        if (_isInBackground) {
          _position = p;
          if (_isPlaying &&
              _bgPlaybackEnabled &&
              DateTime.now().difference(_lastBgProgressSync).inSeconds >= 2) {
            _syncBackgroundNotification(progressOnly: true);
          }
        } else {
          setState(() => _position = p);
        }
      }
    }));
    _subs.add(_player.stream.duration.listen((d) {
      if (mounted) {
        setState(() => _duration = d);
        if (_isPlaying && _bgPlaybackEnabled) {
          _syncBackgroundNotification(progressOnly: true);
        }
      }
    }));
    _subs.add(_player.stream.playing.listen((p) {
      if (mounted) {
        setState(() => _isPlaying = p);
        _syncBackgroundNotification();
      }
    }));
    _subs.add(_player.stream.buffering.listen((b) {
      SeekPreviewService.instance.setBufferingPaused(b || _isSliderDragging || (_isDraggingSeek && _seekDragActive));
      if (mounted) setState(() => _isBuffering = b);
    }));

    _subs.add(_player.stream.completed.listen((done) {
      if (done && !_openingMedia) {
        // 播放自然结束时重置当前条目进度为 0，避免下次点击直接秒播结束跳下一首
        _position = Duration.zero;
        _playNext(fromCompletion: true);
      }
    }));

    _saveTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      _saveProgress();
    });
    _statsTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_showStats) _refreshStats();
    });
  }

  Future<void> _loadAudioCover(BrowserItem item) async {
    final bytes = await ThumbnailService.instance.getAudioCoverForPlayer(item);
    if (mounted && _currentItem.cacheKey == item.cacheKey) {
      setState(() => _audioCoverBytes = bytes);
      _syncBackgroundNotification();
    }
  }

  Future<void> _loadLyrics(BrowserItem item, {bool forceReload = false}) async {
    final results = await Future.wait([
      LyricsService.instance.loadFor(
        item,
        siblingItems: widget.directoryItems,
        forceReload: forceReload,
      ),
      LyricsService.instance.getOffsetMs(item),
    ]);
    if (mounted && _currentItem.cacheKey == item.cacheKey) {
      final doc = results[0] as LyricsDocument?;
      setState(() {
        _lyrics = doc;
        _lyricsOffsetMs = results[1] as int;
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

  Future<void> _showAudioAppearanceSheet() async {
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

          final offsetSec = (_lyricsOffsetMs / 1000.0);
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

  Future<void> _showAudioLyricsSheet() async {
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
                      title: '仅内嵌歌词',
                      selected: currentOverride == LyricsService.overrideEmbedded,
                      onTap: () async {
                        await LyricsService.instance.setOverride(
                          item,
                          LyricsService.overrideEmbedded,
                        );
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
                      for (final lf in lyricFiles)
                        buildOption(
                          icon: Icons.lyrics_outlined,
                          title: lf.name,
                          subtitle: _lyrics?.matchedLyricKey == lf.cacheKey
                              ? '当前已加载'
                              : null,
                          selected: currentOverride == lf.cacheKey ||
                              (currentOverride == null &&
                                  _lyrics?.matchedLyricKey == lf.cacheKey),
                          onTap: () async {
                            await LyricsService.instance.setOverride(
                              item,
                              lf.cacheKey,
                            );
                            await _loadLyrics(item, forceReload: true);
                          },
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

  void _showAudioPlaylistSheet() {
    final list = _playlistCtrl.playlist;
    showModalBottomSheet<void>(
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
                    '${list.length} 首',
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
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: list.length,
                itemBuilder: (_, i) {
                  final it = list[i];
                  final active = i == _playlistCtrl.currentIndex;
                  return ListTile(
                    leading: Icon(
                      active ? Icons.equalizer_rounded : Icons.music_note_rounded,
                      color: active ? const Color(0xFF4F8EF7) : Colors.white54,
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
                    onTap: () {
                      Navigator.pop(ctx);
                      if (!active) unawaited(_playIndex(i));
                    },
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _showEpisodePickerSheet() {
    final list = widget.playlist;
    if (list.isEmpty) return;
    _hideTimer?.cancel();
    final initialOffset = (_currentIndex * 52.0 - 80.0).clamp(0.0, double.infinity);
    final scrollCtrl = ScrollController(initialScrollOffset: initialOffset);

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF181A24),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(ctx).size.height * 0.96,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(18, 14, 18, 10),
                child: Row(
                  children: [
                    const Text(
                      '选集切换',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const Spacer(),
                    Text(
                      '${_currentIndex + 1} / ${list.length}',
                      style: TextStyle(
                        color: Colors.white.withValues(alpha: 0.65),
                        fontSize: 13,
                      ),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1, color: Colors.white12),
              Flexible(
                child: ListView.builder(
                  controller: scrollCtrl,
                  shrinkWrap: true,
                  itemExtent: 52,
                  itemCount: list.length,
                  itemBuilder: (_, i) {
                    final it = list[i];
                    final active = i == _currentIndex;
                    return InkWell(
                      onTap: () {
                        Navigator.pop(ctx);
                        if (!active) unawaited(_playIndex(i));
                      },
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        child: Row(
                          children: [
                            Container(
                              width: 30,
                              height: 24,
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                color: active
                                    ? const Color(0xFF4F8EF7)
                                    : Colors.white.withValues(alpha: 0.1),
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                '${i + 1}',
                                style: TextStyle(
                                  color: active ? Colors.white : Colors.white70,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Text(
                                it.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: active ? const Color(0xFF4F8EF7) : Colors.white,
                                  fontSize: 14,
                                  fontWeight: active ? FontWeight.w700 : FontWeight.normal,
                                ),
                              ),
                            ),
                            if (active) ...[
                              const SizedBox(width: 8),
                              const Icon(
                                Icons.play_arrow_rounded,
                                color: Color(0xFF4F8EF7),
                                size: 20,
                              ),
                            ],
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    ).whenComplete(() {
      scrollCtrl.dispose();
      if (mounted && _showControls) _resetHideTimer();
    });
  }

  Future<void> _openCurrent() async {
    _openingMedia = true;
    final item = _currentItem;
    final matchedExtSubs = item.isVideo
        ? widget.directoryItems
            .where((e) => e.matchesVideoSubtitle(item.name))
            .toList()
        : <BrowserItem>[];
    if (mounted) {
      setState(() {
        _audioCoverBytes = null;
        _lyrics = null;
        _lyricsAutoDownloading = false;
        _externalSubtitles = matchedExtSubs;
        _activeExternalSubKey = null;
      });
    }
    if (item.isAudio) {
      unawaited(_loadAudioCover(item));
      unawaited(_loadLyrics(item));
    }
    try {
      _onDemandPreviewTimer?.cancel();
    unawaited(Smb2AvioService.instance.releaseSession(_currentItem));
    unawaited(SeekPreviewService.instance.stopAndClear());
      SmbStreamProxy.instance.cancelPlaybackStreams();
      final String uri = item.sourceType == MediaSourceType.local
          ? item.path
          : SmbStreamProxy.instance.buildUrl(
              serverId: item.smbServerId!,
              smbPath: item.path,
              size: item.size,
              isWebDav: item.sourceType == MediaSourceType.webdav,
            );

      final progress = await MediaHistoryService.instance.getProgress(item.cacheKey);
      final isNearEnd = progress.durationMs > 5000 &&
          progress.positionMs >= progress.durationMs - 3000;
      final savedMs = (item.isAudio && !_playbackSettings.rememberAudioPosition) ||
              isNearEnd
          ? 0
          : progress.positionMs;
      AppLogger.instance.log(
        'PLAYER',
        '开始播放: ${item.name} (历史进度=${savedMs}ms / 总时长=${progress.durationMs}ms)',
      );

      final media = Media(
        uri,
        start: savedMs > 3000 ? Duration(milliseconds: savedMs) : null,
      );
      await _player.open(media);
      await _applyPlaybackRate(_speed);

      final savedAudio = await MediaHistoryService.instance.getAudioTrack(item.cacheKey);
      final savedSub = await MediaHistoryService.instance.getSubtitleTrack(item.cacheKey);

      if (savedMs > 3000 ||
          savedAudio != null ||
          savedSub != null ||
          _externalSubtitles.isNotEmpty ||
          _playbackSettings.preferredAudioLangs.isNotEmpty ||
          _playbackSettings.preferredSubtitleLangs.isNotEmpty) {
        try {
          await _player.stream.duration
              .firstWhere((d) => d > Duration.zero)
              .timeout(const Duration(seconds: 6));
          if (!mounted || _currentItem.cacheKey != item.cacheKey) return;
          if (savedMs > 3000) {
            await Future.delayed(const Duration(milliseconds: 120));
            if (mounted && _player.state.position.inMilliseconds < 2000) {
              AppLogger.instance.log('PLAYER', '触发续播校准跳转: ${item.name} -> ${savedMs}ms');
              await _player.seek(Duration(milliseconds: savedMs));
            }
          }
          await _restoreSavedTracks(item, savedAudio, savedSub);
        } catch (e) {
          AppLogger.instance.log('PLAYER', '等待视频轨道/时长就绪超时: ${item.name} ($e)');
        }
      }
      if (mounted &&
          _currentItem.cacheKey == item.cacheKey &&
          item.isVideo &&
          _playbackSettings.seekPreviewLevel != SeekPreviewLevel.off) {
        final dur = _player.state.duration;
        final durMs = dur.inMilliseconds > 0
            ? dur.inMilliseconds
            : progress.durationMs;
        if (durMs > 2000) {
          unawaited(
            SeekPreviewService.instance.startForVideo(
              item: item,
              durationMs: durMs,
              level: _playbackSettings.seekPreviewLevel,
              quality: _playbackSettings.seekPreviewQuality,
              maxCacheMb: _playbackSettings.seekPreviewCacheMb,
            ),
          );
        }
      }
    } finally {
      _openingMedia = false;
    }
  }

  Future<void> _restoreSavedTracks(
    BrowserItem item,
    SavedTrackSelection? savedAudio,
    SavedTrackSelection? savedSub,
  ) async {
    if (!mounted) return;
    var tracks = _player.state.tracks;
    // Wait briefly if tracks list hasn't populated beyond auto/no yet
    if (tracks.audio.length <= 2 && tracks.subtitle.length <= 2) {
      try {
        tracks = await _player.stream.tracks
            .firstWhere((t) => t.audio.length > 2 || t.subtitle.length > 2)
            .timeout(const Duration(milliseconds: 1200));
      } catch (_) {
        tracks = _player.state.tracks;
      }
    }
    if (!mounted) return;

    if (savedAudio != null) {
      AudioTrack? match;
      for (final a in tracks.audio) {
        if (a.id == savedAudio.id) {
          match = a;
          break;
        }
      }
      if (match == null && savedAudio.id != 'auto' && savedAudio.id != 'no') {
        for (final a in tracks.audio) {
          if (a.title != null &&
              a.title == savedAudio.title &&
              a.language == savedAudio.language) {
            match = a;
            break;
          }
        }
      }
      if (match != null && _player.state.track.audio != match) {
        await _player.setAudioTrack(match);
        AppLogger.instance.log(
          'PLAYER',
          '自动恢复记忆音轨: ${item.name} -> id=${match.id}, title=${match.title ?? match.language ?? ""}',
        );
      }
    } else if (_playbackSettings.preferredAudioLangs.isNotEmpty) {
      final prefs =
          PlaybackSettings.parseLanguageCodes(_playbackSettings.preferredAudioLangs);
      AudioTrack? matchedAudio;
      String matchedCode = '';
      for (final code in prefs) {
        for (final a in tracks.audio) {
          if (a.id == 'auto' || a.id == 'no') continue;
          if (PlaybackSettings.matchesLanguage(a.language, a.title, code)) {
            matchedAudio = a;
            matchedCode = code;
            break;
          }
        }
        if (matchedAudio != null) break;
      }
      if (matchedAudio != null && _player.state.track.audio != matchedAudio) {
        await _player.setAudioTrack(matchedAudio);
        AppLogger.instance.log(
          'PLAYER',
          '按偏好语言($matchedCode)自动选择音轨: ${item.name} -> id=${matchedAudio.id}, lang=${matchedAudio.language}, title=${matchedAudio.title ?? ""}',
        );
      }
    }

    if (savedSub != null) {
      SubtitleTrack? match;
      for (final s in tracks.subtitle) {
        if (s.id == savedSub.id) {
          match = s;
          break;
        }
      }
      if (match == null && savedSub.id != 'auto' && savedSub.id != 'no') {
        for (final s in tracks.subtitle) {
          if (s.title != null &&
              s.title == savedSub.title &&
              s.language == savedSub.language) {
            match = s;
            break;
          }
        }
      }
      if (match != null && _player.state.track.subtitle != match) {
        await _player.setSubtitleTrack(match);
        AppLogger.instance.log(
          'PLAYER',
          '自动恢复记忆字幕: ${item.name} -> id=${match.id}, title=${match.title ?? match.language ?? ""}',
        );
      }
    } else {
      BrowserItem? selectedExt;
      if (_externalSubtitles.isNotEmpty &&
          _playbackSettings.preferredSubtitleLangs.isNotEmpty) {
        final prefs = PlaybackSettings.parseLanguageCodes(
            _playbackSettings.preferredSubtitleLangs);
        for (final code in prefs) {
          for (final ext in _externalSubtitles) {
            final tag = ext.extractSubtitleTag(item.name);
            if (PlaybackSettings.matchesLanguage(tag, ext.name, code)) {
              selectedExt = ext;
              break;
            }
          }
          if (selectedExt != null) break;
        }
      }
      if (selectedExt != null) {
        await _loadExternalSubtitle(selectedExt);
      } else if (_playbackSettings.preferredSubtitleLangs.isNotEmpty) {
        final prefs = PlaybackSettings.parseLanguageCodes(
            _playbackSettings.preferredSubtitleLangs);
        SubtitleTrack? matchedSub;
        String matchedCode = '';
        for (final code in prefs) {
          for (final s in tracks.subtitle) {
            if (s.id == 'auto' || s.id == 'no') continue;
            if (PlaybackSettings.matchesLanguage(s.language, s.title, code)) {
              matchedSub = s;
              matchedCode = code;
              break;
            }
          }
          if (matchedSub != null) break;
        }
        if (matchedSub != null && _player.state.track.subtitle != matchedSub) {
          await _player.setSubtitleTrack(matchedSub);
          AppLogger.instance.log(
            'PLAYER',
            '按偏好语言($matchedCode)自动选择字幕: ${item.name} -> id=${matchedSub.id}, lang=${matchedSub.language}, title=${matchedSub.title ?? ""}',
          );
        } else if (_externalSubtitles.isNotEmpty) {
          await _loadExternalSubtitle(_externalSubtitles.first);
        }
      } else if (_externalSubtitles.isNotEmpty) {
        await _loadExternalSubtitle(_externalSubtitles.first);
      }
    }
  }

  Future<void> _saveProgress({bool updateThumb = false}) async {
    if (_openingMedia && !updateThumb) return;
    if (_duration.inMilliseconds > 0) {
      await MediaHistoryService.instance.saveDuration(
        _currentItem.cacheKey,
        _duration.inMilliseconds,
      );
    }
    if (_duration.inSeconds < 5) return;
    final smbShare = RemoteServerRepository.instance.getShareOrBasePath(
      _currentItem.sourceType,
      _currentItem.smbServerId,
    );
    final posToSave =
        (_currentItem.isAudio && !_playbackSettings.rememberAudioPosition)
            ? 0
            : _position.inMilliseconds;
    await MediaHistoryService.instance.savePosition(
      _currentItem.cacheKey,
      posToSave,
      itemName: _currentItem.name,
      sourceType: _currentItem.sourceType.name,
      smbServerId: _currentItem.smbServerId,
      smbShare: smbShare,
      itemPath: _currentItem.path,
      fileSize: _currentItem.size,
    );
    if (updateThumb) {
      AppLogger.instance.log(
        'PLAYER',
        '同步保存播放进度: ${_currentItem.name} -> ${_position.inMilliseconds}ms / ${_duration.inMilliseconds}ms',
      );
    }

  }

  Future<void> _playIndex(int index) async {
    await _saveProgress();
    setState(() {
      _currentIndex = index;
      _playlistCtrl.currentIndex = index;
      _position = Duration.zero;
      _duration = Duration.zero;
    });
    await _openCurrent();
  }

  void _resetHideTimer() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 4), () {
      if (mounted && _isPlaying) {
        setState(() => _showControls = false);
      }
    });
  }

  void _toggleControls() {
    setState(() {
      _showControls = !_showControls;
    });
    if (_showControls) {
      _resetHideTimer();
    } else {
      _hideTimer?.cancel();
    }
  }

  Future<void> _toggleOrientation() async {
    _isLandscape = !_isLandscape;
    await AppDatabase.instance.setKv('player_landscape_v1', _isLandscape.toString());
    if (_isLandscape) {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    } else {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
    }
    AppLogger.instance.log('PLAYER', '切换屏幕方向: ${_isLandscape ? "横屏" : "竖屏"}');
    _resetHideTimer();
  }

  void _cycleBoxFit() {
    setState(() {
      if (_boxFit == BoxFit.contain) {
        _boxFit = BoxFit.cover;
      } else if (_boxFit == BoxFit.cover) {
        _boxFit = BoxFit.fill;
      } else {
        _boxFit = BoxFit.contain;
      }
    });
    _resetHideTimer();
  }

  /// 根据目标倍速分级设置播放速率与 mpv 解码跳帧策略：
  /// - `< 2.5x`：全帧解码（`vd-lavc-skipframe = default`, `framedrop = vo`）
  /// - `2.5x ~ 3.x`：跳过非参考帧（`nonref`），降低约 30%~50% 解码负载
  /// - `4.x`：跳过全部 B 帧（`bidir`），进一步减轻解码压力
  /// - `>= 6.0x`：仅解码关键帧（`nonkey`），保障超高倍速流畅度
  Future<void> _applyPlaybackRate(
    double rate, {
    bool flushOnReset = false,
  }) async {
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
    final needPipelineFlush = returningTo1x &&
        _currentItem.isVideo &&
        (flushOnReset || prevRate >= 2.5 || prevRate < 1.0);

    if (_player.platform is NativePlayer) {
      final native = _player.platform as NativePlayer;
      final speedStr = rate.toStringAsFixed(2);
      try {
        if (rate < 2.5) {
          await native.setProperty('vd-lavc-skipframe', skipFrame);
          await native.setProperty('framedrop', frameDrop);
        }
        await native.setProperty('speed', speedStr);
        await _player.setRate(rate);
        if (rate >= 2.5) {
          await native.setProperty('vd-lavc-skipframe', skipFrame);
          await native.setProperty('framedrop', frameDrop);
        }

        // 从高倍速（如 8x 开启非关键帧跳过）或低倍速切回 1x 时，
        // 冲刷解码器/音频输出缓冲并重置 A/V 时钟同步，防止残留高倍速队列导致无法恢复 1x。
        if (needPipelineFlush && mounted) {
          final wasPlaying = _isPlaying;
          final curPos = _player.state.position;
          if (wasPlaying) {
            await _player.pause();
          }
          await native.setProperty('vd-lavc-skipframe', 'default');
          await native.setProperty('framedrop', 'vo');
          await native.setProperty('speed', '1.00');
          await _player.setRate(1.0);
          if (curPos > Duration.zero) {
            await _player.seek(curPos);
          }
          if (wasPlaying && mounted) {
            await _player.play();
          }
        }

        final actualStr = await native.getProperty('speed');
        final actual = double.tryParse(actualStr.trim());
        if (actual == null || (actual - rate).abs() > 0.02) {
          await native.setProperty('speed', speedStr);
          await _player.setRate(rate);
        }
        AppLogger.instance.log(
          'PLAYER',
          '设置倍速 ${formatPlaybackSpeed(rate)} (prev=${formatPlaybackSpeed(prevRate)}, actual=$actualStr, flush=$needPipelineFlush) -> 跳帧策略: $skipFrame ($frameDrop)',
        );
      } catch (e) {
        await _player.setRate(rate);
        AppLogger.instance.log('PLAYER', '设置倍速异常回退 setRate($rate): $e');
      }
    } else {
      await _player.setRate(rate);
    }
  }

  Future<void> _toggleHardwareDecode() async {
    _resetHideTimer();
    final next = !_useHardwareDecode;
    final targetHwdec = next ? _kHwdecZeroCopyOrder : 'no';
    setState(() => _useHardwareDecode = next);
    await AppDatabase.instance.setKv('player_hwdec_v1', next.toString());

    String actualHwdec = '-';
    if (_player.platform is NativePlayer) {
      final native = _player.platform as NativePlayer;
      try {
        await native.setProperty('hwdec', targetHwdec);
        await Future.delayed(const Duration(milliseconds: 200));
        actualHwdec = await native.getProperty('hwdec-current');
        // 若运行中直接改 hwdec 未能触发解码器重建，则从当前进度无缝重载以生效
        final needReopen = next
            ? (actualHwdec == 'no' || actualHwdec.isEmpty)
            : (actualHwdec != 'no' && actualHwdec.isNotEmpty);
        if (needReopen && mounted) {
          final resumePos = _position;
          final item = _currentItem;
          final uri = item.sourceType == MediaSourceType.local
              ? item.path
              : SmbStreamProxy.instance.buildUrl(
                  serverId: item.smbServerId!,
                  smbPath: item.path,
                  size: item.size,
                  isWebDav: item.sourceType == MediaSourceType.webdav,
                );
          AppLogger.instance.log(
            'PLAYER',
            '解码器未热切换(hwdec-current=$actualHwdec)，从 ${resumePos.inMilliseconds}ms 重载以应用 $targetHwdec',
          );
          await _player.open(Media(uri, start: resumePos));
          await _applyPlaybackRate(_speed);
          await Future.delayed(const Duration(milliseconds: 350));
          actualHwdec = await native.getProperty('hwdec-current');
        }
      } catch (_) {}
    }
    AppLogger.instance.log(
      'PLAYER',
      '切换解码模式: ${next ? "硬解" : "软解"} ($targetHwdec), 实际 hwdec-current=$actualHwdec',
    );
    _showHintTemporarily(
      next ? '已切换硬解 ($actualHwdec)' : '已切换软解 ($actualHwdec)',
    );
    if (_showStats && mounted) {
      _refreshStats();
    }
  }

  void _showSpeedSheet() {
    _resetHideTimer();
    showPlayerSpeedSheet(
      context: context,
      currentSpeed: _speed,
      onSelectSpeed: (s) {
        setState(() {
          _speed = s;
          _isSpeedLocked = (s - 1.0).abs() >= 0.01;
        });
        _applyPlaybackRate(s, flushOnReset: true);
      },
    );
  }

  Future<void> _loadExternalSubtitle(BrowserItem sub) async {
    final String uri = sub.sourceType == MediaSourceType.local
        ? sub.path
        : SmbStreamProxy.instance.buildUrl(
            serverId: sub.smbServerId!,
            smbPath: sub.path,
            size: sub.size,
            isWebDav: sub.sourceType == MediaSourceType.webdav,
          );
    final langTag = sub.extractSubtitleTag(_currentItem.name);
    await _player.setSubtitleTrack(
      SubtitleTrack.uri(uri, title: sub.name, language: langTag),
    );
    if (mounted) {
      setState(() {
        _activeExternalSubKey = sub.cacheKey;
        if (!_externalSubtitles.any((e) => e.cacheKey == sub.cacheKey)) {
          _externalSubtitles.add(sub);
        }
      });
    }
    AppLogger.instance.log('PLAYER', '加载外挂字幕: ${sub.name}');
  }

  void _showTracksSheet() {
    _resetHideTimer();
    final item = _currentItem;
    final srcType = widget.sourceType ?? item.sourceType;
    final fallbackDir = item.sourceType == MediaSourceType.local
        ? item.path.substring(0, item.path.lastIndexOf('/'))
        : (item.path.contains('/')
            ? item.path.substring(0, item.path.lastIndexOf('/'))
            : '');
    showPlayerTracksSheet(
      context: context,
      player: _player,
      currentItem: item,
      externalSubtitles: _externalSubtitles,
      activeExternalSubKey: _activeExternalSubKey,
      onSelectExternalSubtitle: _loadExternalSubtitle,
      onPickExternalSubtitle: () => showExternalSubtitlePickerSheet(
        context: context,
        initialItems: widget.directoryItems,
        sourceType: srcType,
        initialDirPath: widget.dirPath ?? fallbackDir,
        smbServer: widget.smbServer,
      ),
    );
  }

  Future<void> _refreshStats() async {
    if (!_showStats || !mounted || _statsRefreshing) return;
    _statsRefreshing = true;
    try {
      final snap = await collectPlayerStats(
        player: _player,
        fallbackFileName: _currentItem.name,
        uiSpeed: _speed,
        position: _position,
        duration: _duration,
        useHardwareDecode: _useHardwareDecode,
        formatDuration: _fmt,
      );
      if (mounted && _showStats) {
        setState(() => _statsSnapshot = snap);
      }
    } finally {
      _statsRefreshing = false;
    }
  }

  void _requestOnDemandSeekPreview(int targetMs) {
    if (!Smb2AvioService.instance.isSupportedPlatform ||
        _currentItem.sourceType != MediaSourceType.smb ||
        !_currentItem.isVideo) {
      return;
    }
    final gen = ++_onDemandPreviewGen;
    final item = _currentItem;
    _onDemandPreviewTimer?.cancel();
    _onDemandPreviewTimer = Timer(const Duration(milliseconds: 35), () async {
      final bytes = await SeekPreviewService.instance.extractKeyframeOnDemand(
        item: item,
        positionMs: targetMs,
        maxEdge: 240,
      );
      if (!mounted || gen != _onDemandPreviewGen || bytes == null) return;
      if (_isSliderDragging || (_isDraggingSeek && _seekDragActive)) {
        setState(() => _seekPreviewBytes = bytes);
      }
    });
  }

  String _fmt(Duration d) {
    final h = d.inHours;
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return h > 0 ? '$h:$m:$s' : '$m:$s';
  }

  String _fmtSwipePreviewLabel(Duration target, Duration start) {
    final diffSec = (target - start).inSeconds;
    final sign = diffSec >= 0 ? '+' : '';
    return '${_fmt(target)} ($sign${diffSec}s)';
  }

  Future<void> _exitPlayer() async {
    if (_isExiting) return;
    _isExiting = true;
    final exitItem = _currentItem;
    final exitPosMs = _position.inMilliseconds;
    AppLogger.instance.log(
      'PLAYER',
      '退出播放器: ${exitItem.name}, 位置=${exitPosMs}ms / ${_duration.inMilliseconds}ms',
    );
    _hideTimer?.cancel();
    _saveTimer?.cancel();
    _statsTimer?.cancel();
    _seekDebounceTimer?.cancel();
    _hintClearTimer?.cancel();

    await _saveProgress(updateThumb: true);
    unawaited(SeekPreviewService.instance.stopAndClear());

    // 音频退出播放页不停止播放：将 Player 移交给 MiniAudioPlayerService 并在浏览器底部显示控制栏
    if (exitItem.isAudio) {
      _handedOffToMini = true;
      MiniAudioPlayerService.instance.attach(
        player: _player,
        item: exitItem,
        playlist: _playlistCtrl.playlist,
        directoryItems: widget.directoryItems,
        currentIndex: _playlistCtrl.currentIndex,
        loopMode: _playlistCtrl.loopMode,
        coverBytes: _audioCoverBytes,
        lyrics: _lyrics,
        position: _position,
        duration: _duration,
        isPlaying: _player.state.playing,
      );
      ThumbnailService.instance.setPlaybackPaused(false);
      await _restoreBrightness();
      await _restoreOrientation();
      if (mounted) {
        Navigator.of(context).pop(true);
      }
      return;
    }

    if (!_handedOffToMini) {
      BackgroundPlaybackService.instance.clearCommandHandler(this);
      unawaited(BackgroundPlaybackService.instance.stop());
    }
    SmbStreamProxy.instance.cancelPlaybackStreams();
    try {
      if (_playbackSettings.stopBufferOnExit) {
        await _player.stop().timeout(const Duration(seconds: 2), onTimeout: () {});
      }
    } catch (_) {}

    ThumbnailService.instance.setPlaybackPaused(false);
    if (exitItem.isVideo && exitPosMs >= 3000) {
      unawaited(
        ThumbnailService.instance.updateThumbnailAtPosition(exitItem, exitPosMs),
      );
    }

    await _restoreBrightness();
    await _restoreOrientation();
    if (mounted) {
      Navigator.of(context).pop(true);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _lyricSavedSub?.cancel();
    unawaited(SeekPreviewService.instance.stopAndClear());
    if (!_handedOffToMini) {
      BackgroundPlaybackService.instance.clearCommandHandler(this);
      unawaited(BackgroundPlaybackService.instance.stop());
    }
    _hideTimer?.cancel();
    _saveTimer?.cancel();
    _statsTimer?.cancel();
    _seekDebounceTimer?.cancel();
    _hintClearTimer?.cancel();
    if (!_isExiting) {
      SmbStreamProxy.instance.cancelPlaybackStreams();
      ThumbnailService.instance.setPlaybackPaused(false);
      _saveProgress(updateThumb: false);
      _restoreBrightness();
      _restoreOrientation();
    } else {
      _restoreBrightness();
    }
    for (final s in _subs) {
      s.cancel();
    }
    if (!_handedOffToMini) {
      _player.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.of(context).size;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _exitPlayer();
      },
      child: Scaffold(
      backgroundColor: Colors.black,
      body: _currentItem.isAudio
          ? AudioPlayerView(
              title: _currentItem.name,
              coverBytes: _audioCoverBytes,
              lyrics: _lyrics,
              isPlaying: _player.state.playing,
              positionStream: _player.stream.position,
              initialPosition: _position,
              duration: _duration,
              loopMode: _playlistCtrl.loopMode,
              volume: _systemVolume,
              canGoPrev: _playlistCtrl.canGoPrev,
              canGoNext: _playlistCtrl.canGoNext,
              onTogglePlay: () => _player.playOrPause(),
              onSeek: (target) => _player.seek(target),
              onPrev: _playlistCtrl.canGoPrev ? _playPrevious : null,
              onNext: _playlistCtrl.canGoNext ? () => _playNext() : null,
              onCycleMode: _cycleLoopMode,
              onVolumeChanged: (v) {
                final clamped = v.clamp(0.0, 1.0);
                setState(() => _systemVolume = clamped);
                unawaited(VolumeController.instance.setVolume(clamped));
              },
              onOpenPlaylist: _showAudioPlaylistSheet,
              onPickLyrics: _showAudioLyricsSheet,
              onOpenSettings: _showAudioAppearanceSheet,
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
              onBack: _exitPlayer,
            )
          : Stack(
        fit: StackFit.expand,
        children: [
          Center(
              child: Video(
                controller: _controller,
                fit: _boxFit,
                controls: NoVideoControls,
              ),
            ),

          // Full-screen gesture detector (always receives taps on empty video area)
          if (!_locked)
            Builder(
              builder: (_) {
                return GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => _runTapAction(_gestures.singleTap),
                  onDoubleTapDown: (d) => _lastDoubleTapPos = d.localPosition,
                  onDoubleTap: () {
                    final dx = _lastDoubleTapPos?.dx ?? (size.width / 2);
                    final sideW = size.width * (_gestures.doubleTapSideWidthPercent / 100.0);
                    final action = dx < sideW
                        ? _gestures.doubleTapLeft
                        : dx > size.width - sideW
                            ? _gestures.doubleTapRight
                            : _gestures.doubleTapCenter;
                    _runTapAction(action);
                  },
                  onLongPressStart: (_) {
                    final action = _gestures.longPress;
                    if (action == GestureAction.speed2x ||
                        action == GestureAction.speed1_5x) {
                      _hintClearTimer?.cancel();
                      final rate = action == GestureAction.speed2x ? 2.0 : 1.5;
                      final willUnlock =
                          _isSpeedLocked || (_speed - 1.0).abs() >= 0.01;
                      _isLongPress2x = true;
                      _longPressHandledToggle = false;
                      _longPressShowFeedback = true;
                      _longPressWillUnlock = willUnlock;
                      _longPressSlideProgress = 0.0;
                      _longPressActiveRate = willUnlock ? _speed : rate;
                      if (!willUnlock) {
                        _applyPlaybackRate(rate);
                      }
                      setState(() => _gestureHint = null);
                    }
                  },
                  onLongPressMoveUpdate: (details) {
                    if (!_isLongPress2x || _longPressHandledToggle) return;
                    final raw =
                        (details.offsetFromOrigin.dy / _longPressLockSlidePx)
                            .clamp(0.0, 1.0);
                    if (raw >= 1.0) {
                      _longPressHandledToggle = true;
                      _longPressSlideProgress = 1.0;
                      HapticFeedback.mediumImpact();
                      final action = _gestures.longPress;
                      final rate = action == GestureAction.speed2x ? 2.0 : 1.5;
                      if (_longPressWillUnlock) {
                        _isSpeedLocked = false;
                        _speed = 1.0;
                        _applyPlaybackRate(1.0);
                      } else {
                        _isSpeedLocked = true;
                        _speed = rate;
                        _applyPlaybackRate(rate);
                      }
                      setState(() {});
                    } else if ((raw - _longPressSlideProgress).abs() >= 0.015 ||
                        raw == 0.0) {
                      setState(() => _longPressSlideProgress = raw);
                    }
                  },
                  onLongPressEnd: (_) {
                    if (_isLongPress2x) {
                      _isLongPress2x = false;
                      _applyPlaybackRate(_speed);
                      if (_longPressHandledToggle) {
                        _hintClearTimer?.cancel();
                        _hintClearTimer = Timer(const Duration(milliseconds: 950), () {
                          if (mounted && !_isLongPress2x) {
                            setState(() {
                              _longPressShowFeedback = false;
                              _longPressSlideProgress = 0.0;
                              _longPressHandledToggle = false;
                            });
                          }
                        });
                      } else {
                        setState(() {
                          _longPressShowFeedback = false;
                          _longPressSlideProgress = 0.0;
                          _longPressHandledToggle = false;
                        });
                      }
                    }
                  },
                  onLongPressCancel: () {
                    if (_isLongPress2x) {
                      _isLongPress2x = false;
                      _longPressHandledToggle = false;
                      _applyPlaybackRate(_speed);
                      setState(() {
                        _longPressShowFeedback = false;
                        _longPressSlideProgress = 0.0;
                      });
                    }
                  },
                  onHorizontalDragStart: (_) {
                    if (_gestures.horizontalDrag != GestureAction.seekTimeline ||
                        _duration.inMilliseconds <= 0) {
                      return;
                    }
                    _seekDebounceTimer?.cancel();
                    _isDraggingSeek = true;
                    _seekDragActive = false;
                    _dragAccumulatedDx = 0.0;
                    _dragSignedDeltaMs = 0.0;
                    _dragSmoothedSpeed = 0.45;
                    _wasPlayingBeforeSeekDrag = false;
                    _dragStartPosition = _position;
                    _dragTargetPosition = _position;
                    _lastDragTime = DateTime.now();
                  },
                  onHorizontalDragUpdate: (details) {
                    if (!_isDraggingSeek || _duration.inMilliseconds <= 0) {
                      return;
                    }
                    final previewEnabled =
                        _playbackSettings.seekPreviewLevel != SeekPreviewLevel.off &&
                            _currentItem.isVideo;
                    if (!_seekDragActive) {
                      _dragAccumulatedDx += details.delta.dx;
                      if (_dragAccumulatedDx.abs() < _seekDragThresholdPx) {
                        return;
                      }
                      _seekDragActive = true;
                      _wasPlayingBeforeSeekDrag = _isPlaying;
                      if (_wasPlayingBeforeSeekDrag) {
                        _player.pause();
                      }
                      SeekPreviewService.instance.setBufferingPaused(true);
                      _dragStartPosition = _position;
                      _dragTargetPosition = _position;
                      _dragSignedDeltaMs = 0.0;
                      _dragSmoothedSpeed = 0.45;
                      _lastDragTime = DateTime.now();
                    }

                    final now = DateTime.now();
                    final dtMs = now.difference(_lastDragTime).inMilliseconds.clamp(1, 500);
                    _lastDragTime = now;

                    final fracDx = details.delta.dx / size.width;
                    final instantSpeed = fracDx.abs() / (dtMs / 1000.0);
                    _dragSmoothedSpeed =
                        _dragSmoothedSpeed * 0.65 + instantSpeed * 0.35;

                    // 单次滑动最大跳转范围可手动设置（默认视频总时长的 10%）：
                    final totalMs = _duration.inMilliseconds;
                    final maxSwipeDeltaMs = _gestures.horizontalSeekLimitMode ==
                            HorizontalSeekLimitMode.fixedSeconds
                        ? (_gestures.horizontalSeekMaxSeconds * 1000).clamp(1000, totalMs)
                        : (totalMs * (_gestures.horizontalSeekMaxPercent / 100.0))
                            .round()
                            .clamp(1, totalMs);
                    final baseSpanMs = maxSwipeDeltaMs / 0.65;
                    final speedT = ((_dragSmoothedSpeed - 0.08) / 1.12).clamp(0.0, 1.0);
                    final gain = 0.45 + 0.90 * speedT;

                    final stepMs = fracDx * baseSpanMs * gain;
                    _dragSignedDeltaMs = (_dragSignedDeltaMs + stepMs)
                        .clamp(-maxSwipeDeltaMs.toDouble(), maxSwipeDeltaMs.toDouble());
                    final nextMs = (_dragStartPosition.inMilliseconds +
                            _dragSignedDeltaMs.round())
                        .clamp(0, totalMs);
                    _dragTargetPosition = Duration(milliseconds: nextMs);
                    final diffSec =
                        (_dragTargetPosition - _dragStartPosition).inSeconds;
                    final sign = diffSec >= 0 ? '+' : '';
                    final memFrame = previewEnabled
                        ? SeekPreviewService.instance
                            .getFrameForPositionMs(_dragTargetPosition.inMilliseconds)
                        : null;
                    setState(() {
                      _position = _dragTargetPosition;
                      if (previewEnabled) {
                        if (memFrame != null) {
                          _seekPreviewBytes = memFrame;
                        }
                        _requestOnDemandSeekPreview(_dragTargetPosition.inMilliseconds);
                        _gestureHint = null;
                      } else {
                        _gestureHint =
                            '${_fmt(_dragTargetPosition)} / ${_fmt(_duration)} ($sign${diffSec}s)';
                      }
                    });
                  },
                  onHorizontalDragEnd: (_) {
                    if (_isDraggingSeek) {
                      final wasActive = _seekDragActive;
                      final shouldResume = _wasPlayingBeforeSeekDrag;
                      final target = _dragTargetPosition;
                      _isDraggingSeek = false;
                      _seekDragActive = false;
                      _dragAccumulatedDx = 0.0;
                      _dragSignedDeltaMs = 0.0;
                      _wasPlayingBeforeSeekDrag = false;
                      SeekPreviewService.instance.setBufferingPaused(false);
                      if (wasActive) {
                        _seekDebounceTimer?.cancel();
                        _seekDebounceTimer = Timer(
                          const Duration(milliseconds: 50),
                          () async {
                            if (!mounted) return;
                            await _player.seek(target);
                            if (mounted && shouldResume) {
                              await _player.play();
                            }
                          },
                        );
                      }
                    }
                    setState(() {
                      _gestureHint = null;
                      _seekPreviewBytes = null;
                    });
                  },
                  onHorizontalDragCancel: () {
                    final shouldResume = _seekDragActive && _wasPlayingBeforeSeekDrag;
                    _isDraggingSeek = false;
                    _seekDragActive = false;
                    _dragAccumulatedDx = 0.0;
                    _dragSignedDeltaMs = 0.0;
                    _wasPlayingBeforeSeekDrag = false;
                    SeekPreviewService.instance.setBufferingPaused(false);
                    if (shouldResume) {
                      _player.play();
                    }
                    setState(() {
                      _gestureHint = null;
                      _seekPreviewBytes = null;
                    });
                  },
                  onVerticalDragUpdate: (details) async {
                    final delta = -details.delta.dy / size.height;
                    final isLeft = details.localPosition.dx < size.width / 2;
                    final action = isLeft
                        ? _gestures.leftVerticalDrag
                        : _gestures.rightVerticalDrag;
                    if (action == GestureAction.brightness) {
                      _brightness = (_brightness + delta).clamp(0.0, 1.0);
                      _brightnessModified = true;
                      try {
                        await ScreenBrightness()
                            .setApplicationScreenBrightness(_brightness);
                      } catch (_) {}
                      if (mounted) {
                        setState(() => _gestureHint =
                            '亮度 ${(_brightness * 100).round()}%');
                      }
                    } else if (action == GestureAction.volume) {
                      _systemVolume = (_systemVolume + delta).clamp(0.0, 1.0);
                      try {
                        await VolumeController.instance.setVolume(_systemVolume);
                      } catch (_) {}
                      if (mounted) {
                        setState(() => _gestureHint =
                            '系统音量 ${(_systemVolume * 100).round()}%');
                      }
                    }
                  },
                  onVerticalDragEnd: (_) =>
                      setState(() => _gestureHint = null),
                );
              },
            )
          else
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _toggleControls,
            ),

          if (_showStats && _statsSnapshot != null)
            PlayerStatsOverlay(
              snapshot: _statsSnapshot!,
              onClose: () {
                setState(() => _showStats = false);
                _resetHideTimer();
              },
            ),

          if (_isBuffering)
            const IgnorePointer(
              child: Center(
                child: CircularProgressIndicator(color: Colors.white),
              ),
            ),

          if (_playbackSettings.seekPreviewDebug && _currentItem.isVideo)
            const SeekPreviewDebugOverlay(),

          if ((_isSliderDragging || (_isDraggingSeek && _seekDragActive)) &&
              _playbackSettings.seekPreviewLevel != SeekPreviewLevel.off &&
              _currentItem.isVideo)
            SeekPreviewOverlay(
              timeLabel: _isSliderDragging
                  ? _fmt(Duration(milliseconds: _sliderValueMs.round()))
                  : _fmtSwipePreviewLabel(_dragTargetPosition, _dragStartPosition),
              imageBytes: _seekPreviewBytes,
            ),

          if (_longPressShowFeedback)
            IgnorePointer(
              child: Center(
                child: _LongPressSpeedLockIndicator(
                  speedLabel: formatPlaybackSpeed(_longPressActiveRate),
                  progress: _longPressSlideProgress,
                  willUnlock: _longPressWillUnlock,
                  triggered: _longPressHandledToggle,
                ),
              ),
            ),

          if (_gestureHint != null && !_longPressShowFeedback)
            IgnorePointer(
              child: Center(
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
                  decoration: BoxDecoration(
                    color: Colors.black54,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    _gestureHint!,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 16,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ),
            ),

          // Top & Bottom bars only (middle remains transparent to GestureDetector!)
          if (_showControls)
            SafeArea(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  // Top bar
                  Container(
                    decoration: const BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [Colors.black54, Colors.transparent],
                      ),
                    ),
                    child: Row(
                      children: [
                        if (!_locked)
                          IconButton(
                            icon: const Icon(Icons.arrow_back,
                                color: Colors.white),
                            onPressed: _exitPlayer,
                          ),
                        if (!_locked)
                          Expanded(
                            child: Text(
                              _currentItem.name,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 15,
                                fontWeight: FontWeight.w500,
                              ),
                              overflow: TextOverflow.ellipsis,
                            ),
                          )
                        else
                          const Spacer(),
                        if (!_locked) ...[
                          IconButton(
                            icon: Icon(
                              Icons.analytics_outlined,
                              color: _showStats
                                  ? const Color(0xFF4F8EF7)
                                  : Colors.white,
                            ),
                            tooltip: context.l10n.playerStatsTooltip,
                            onPressed: () {
                              setState(() => _showStats = !_showStats);
                              if (_showStats) _refreshStats();
                              _resetHideTimer();
                            },
                          ),
                          IconButton(
                            icon: const Icon(Icons.subtitles_outlined,
                                color: Colors.white),
                            tooltip: context.l10n.tracksAndSubtitles,
                            onPressed: _showTracksSheet,
                          ),
                          IconButton(
                            icon: const Icon(Icons.aspect_ratio,
                                color: Colors.white),
                            tooltip: context.l10n.aspectRatio,
                            onPressed: _cycleBoxFit,
                          ),
                          TextButton(
                            onPressed: _toggleHardwareDecode,
                            style: TextButton.styleFrom(
                              padding: const EdgeInsets.symmetric(horizontal: 8),
                              minimumSize: const Size(0, 36),
                            ),
                            child: Text(
                              _useHardwareDecode ? '硬解' : '软解',
                              style: TextStyle(
                                color: _useHardwareDecode
                                    ? const Color(0xFF8AB4FF)
                                    : const Color(0xFFFFC857),
                                fontWeight: FontWeight.w600,
                                fontSize: 13,
                              ),
                            ),
                          ),
                          TextButton(
                            onPressed: _showSpeedSheet,
                            style: TextButton.styleFrom(
                              padding: const EdgeInsets.symmetric(horizontal: 8),
                              minimumSize: const Size(0, 36),
                            ),
                            child: Text(
                              formatPlaybackSpeed(_speed),
                              style: const TextStyle(color: Colors.white),
                            ),
                          ),
                        ],
                        IconButton(
                          icon: Icon(
                            _locked ? Icons.lock : Icons.lock_open,
                            color: Colors.white,
                          ),
                          onPressed: () {
                            setState(() => _locked = !_locked);
                            _resetHideTimer();
                          },
                        ),
                      ],
                    ),
                  ),

                  // Bottom bar
                  if (!_locked)
                    Container(
                      decoration: const BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.bottomCenter,
                          end: Alignment.topCenter,
                          colors: [Colors.black54, Colors.transparent],
                        ),
                      ),
                      padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            children: [
                              Text(
                                _fmt(_position),
                                style: const TextStyle(
                                    color: Colors.white, fontSize: 12),
                              ),
                              Expanded(
                                child: Slider(
                                  value: _duration.inMilliseconds > 0
                                      ? (_isSliderDragging
                                              ? _sliderValueMs
                                              : _position.inMilliseconds.toDouble())
                                          .clamp(0, _duration.inMilliseconds.toDouble())
                                      : 0,
                                  max: _duration.inMilliseconds > 0
                                      ? _duration.inMilliseconds.toDouble()
                                      : 1,
                                  onChangeStart: (v) {
                                    final enabled = _playbackSettings.seekPreviewLevel !=
                                        SeekPreviewLevel.off;
                                    SeekPreviewService.instance
                                        .setBufferingPaused(true);
                                    final initBytes = enabled && _currentItem.isVideo
                                        ? SeekPreviewService.instance
                                            .getFrameForPositionMs(v.round())
                                        : null;
                                    setState(() {
                                      _isSliderDragging = true;
                                      _sliderValueMs = v;
                                      _seekPreviewBytes = initBytes;
                                    });
                                    _resetHideTimer();
                                  },
                                  onChanged: (v) {
                                    final enabled = _playbackSettings.seekPreviewLevel !=
                                        SeekPreviewLevel.off;
                                    final memFrame = enabled && _currentItem.isVideo
                                        ? SeekPreviewService.instance
                                            .getFrameForPositionMs(v.round())
                                        : null;
                                    if (enabled && _currentItem.isVideo && memFrame == null) {
                                      _requestOnDemandSeekPreview(v.round());
                                    }
                                    setState(() {
                                      _sliderValueMs = v;
                                      if (memFrame != null) {
                                        _seekPreviewBytes = memFrame;
                                      }
                                    });
                                    _resetHideTimer();
                                  },
                                  onChangeEnd: (v) {
                                    final target = Duration(milliseconds: v.round());
                                    SeekPreviewService.instance
                                        .setBufferingPaused(false);
                                    setState(() {
                                      _isSliderDragging = false;
                                      _position = target;
                                      _seekPreviewBytes = null;
                                    });
                                    _player.seek(target);
                                    _resetHideTimer();
                                  },
                                ),
                              ),
                              Text(
                                _fmt(_duration),
                                style: const TextStyle(
                                    color: Colors.white, fontSize: 12),
                              ),
                            ],
                          ),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Row(
                                children: [
                                  IconButton(
                                    icon: Icon(
                                      Icons.skip_previous,
                                      color: _playlistCtrl.canGoPrev
                                          ? Colors.white
                                          : Colors.white38,
                                    ),
                                    onPressed: _playlistCtrl.canGoPrev ? _playPrevious : null,
                                  ),
                                  IconButton(
                                    icon: Icon(
                                      _isPlaying
                                          ? Icons.pause_rounded
                                          : Icons.play_arrow_rounded,
                                      color: Colors.white,
                                      size: 32,
                                    ),
                                    onPressed: () {
                                      _player.playOrPause();
                                      _resetHideTimer();
                                    },
                                  ),
                                  IconButton(
                                    icon: Icon(
                                      Icons.skip_next,
                                      color: _playlistCtrl.canGoNext
                                          ? Colors.white
                                          : Colors.white38,
                                    ),
                                    onPressed: _playlistCtrl.canGoNext ? () => _playNext() : null,
                                  ),
                                  IconButton(
                                    icon: Icon(
                                      _loopModeIcon(_playlistCtrl.loopMode),
                                      color: Colors.white,
                                      size: 22,
                                    ),
                                    tooltip: _playlistCtrl.loopMode.l10nLabel(context.l10n),
                                    onPressed: _cycleLoopMode,
                                  ),
                                  InkWell(
                                    borderRadius: BorderRadius.circular(6),
                                    onTap: _showEpisodePickerSheet,
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 6,
                                      ),
                                      child: Text(
                                        '${_currentIndex + 1}/${widget.playlist.length}',
                                        style: const TextStyle(
                                          color: Colors.white70,
                                          fontSize: 12.5,
                                          fontWeight: FontWeight.w500,
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              IconButton(
                                icon: const Icon(Icons.screen_rotation,
                                    color: Colors.white),
                                onPressed: _toggleOrientation,
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
        ],
      ),
      ),
    );
  }
}

/// 长按倍速时的极简下滑锁定/解除指示器（小尺寸、无数字）。
class _LongPressSpeedLockIndicator extends StatelessWidget {
  final String speedLabel;
  final double progress;
  final bool willUnlock;
  final bool triggered;

  const _LongPressSpeedLockIndicator({
    required this.speedLabel,
    required this.progress,
    required this.willUnlock,
    required this.triggered,
  });

  @override
  Widget build(BuildContext context) {
    final p = progress.clamp(0.0, 1.0);
    final accent = willUnlock
        ? const Color(0xFF34D399)
        : const Color(0xFF4F8EF7);
    const trackHeight = 28.0;
    const thumbSize = 7.0;
    final thumbTop = (trackHeight - thumbSize) * p;

    final targetIcon = triggered
        ? (willUnlock ? Icons.lock_open_rounded : Icons.lock_rounded)
        : (willUnlock ? Icons.lock_open_rounded : Icons.lock_outline_rounded);

    return AnimatedContainer(
      duration: const Duration(milliseconds: 120),
      curve: Curves.easeOut,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.62),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color: triggered
              ? accent.withValues(alpha: 0.85)
              : Colors.white.withValues(alpha: 0.14 + 0.28 * p),
          width: triggered ? 1.3 : 0.8,
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            triggered
                ? (willUnlock ? Icons.check_rounded : Icons.lock_rounded)
                : Icons.fast_forward_rounded,
            size: 15,
            color: triggered ? accent : Colors.white.withValues(alpha: 0.9),
          ),
          const SizedBox(height: 6),
          SizedBox(
            width: 14,
            height: trackHeight,
            child: Stack(
              alignment: Alignment.topCenter,
              children: [
                Container(
                  width: 2.5,
                  height: trackHeight,
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.2),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                Align(
                  alignment: Alignment.topCenter,
                  child: Container(
                    width: 2.5,
                    height: (trackHeight * p).clamp(2.5, trackHeight),
                    decoration: BoxDecoration(
                      color: accent,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                Positioned(
                  top: thumbTop,
                  child: Container(
                    width: thumbSize,
                    height: thumbSize,
                    decoration: BoxDecoration(
                      color: Colors.white,
                      shape: BoxShape.circle,
                      boxShadow: [
                        BoxShadow(
                          color: accent.withValues(alpha: 0.75),
                          blurRadius: 5,
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 6),
          AnimatedScale(
            scale: triggered ? 1.18 : (0.92 + 0.12 * p),
            duration: const Duration(milliseconds: 120),
            curve: Curves.easeOutBack,
            child: Icon(
              targetIcon,
              size: 15,
              color: triggered
                  ? accent
                  : Colors.white.withValues(alpha: 0.65 + 0.35 * p),
            ),
          ),
        ],
      ),
    );
  }
}
