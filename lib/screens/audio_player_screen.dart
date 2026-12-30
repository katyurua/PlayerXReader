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

part 'audio_player_screen_playback.dart';
part 'audio_player_screen_sheets.dart';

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

  void _setState(VoidCallback fn) => setState(fn);
}


