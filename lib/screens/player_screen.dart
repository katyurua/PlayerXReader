import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:screen_brightness/screen_brightness.dart';
import 'package:volume_controller/volume_controller.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/browser_item.dart';
import '../models/comic_settings.dart';
import '../models/gesture_settings.dart';
import '../models/playback_settings.dart';
import '../services/media_history_service.dart';
import '../services/app_logger.dart';
import 'package:flutter/services.dart';
import '../services/app_logger.dart';
import '../services/streaming_zip_reader.dart';
import '../services/thumbnail_service.dart';
import '../services/smb_stream_proxy.dart';

class PlayerScreen extends StatefulWidget {
  final List<BrowserItem> playlist;
  final int initialIndex;

  const PlayerScreen({
    super.key,
    required this.playlist,
    required this.initialIndex,
  });

  @override
  State<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends State<PlayerScreen> {
  late final Player _player;
  late final VideoController _controller;
  late int _currentIndex;

  bool _showControls = true;
  bool _locked = false;
  bool _isLandscape = true;
  BoxFit _boxFit = BoxFit.contain;
  double _speed = 1.0;
  bool _isLongPress2x = false;
  bool _isExiting = false;
  bool _isSpeedLocked = false;
  bool _longPressHandledToggle = false;
  Timer? _hintClearTimer;
  GestureSettings _gestures = const GestureSettings();
  PlaybackSettings _playbackSettings = const PlaybackSettings();
  bool _isSliderDragging = false;
  double _sliderValueMs = 0;
  bool _showStats = false;
  String _statsText = '';
  Timer? _statsTimer;

  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  bool _isPlaying = false;
  bool _isBuffering = true;
  double _systemVolume = 0.5;
  double _brightness = 0.5;
  String? _gestureHint;

  // Horizontal drag seek state
  static const double _seekDragThresholdPx = 28.0;
  static const double _longPressLockSlidePx = 56.0;
  bool _isDraggingSeek = false;
  bool _seekDragActive = false;
  bool _wasPlayingBeforeSeekDrag = false;
  double _dragAccumulatedDx = 0.0;
  Duration _dragStartPosition = Duration.zero;
  Duration _dragTargetPosition = Duration.zero;
  DateTime _lastDragTime = DateTime.now();
  Timer? _seekDebounceTimer;

  Timer? _hideTimer;
  Timer? _saveTimer;
  final List<StreamSubscription> _subs = [];

  BrowserItem get _currentItem => widget.playlist[_currentIndex];

  @override
  void initState() {
    super.initState();
    ThumbnailService.instance.setPlaybackPaused(true);
    _currentIndex = widget.initialIndex;
    _player = Player(
      configuration: const PlayerConfiguration(
        bufferSize: 32 * 1024 * 1024,
      ),
    );
    _controller = VideoController(_player);

    _enterFullscreenLandscape();
    _initBrightness();
    _bindStreams();
    _initAndOpen();
    _resetHideTimer();
  }

  Future<void> _enterFullscreenLandscape() async {
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    await SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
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
    ThumbnailService.instance.setPlaybackPaused(true);
    final gs = await GestureSettings.load();
    final ps = await PlaybackSettings.load();
    if (mounted) {
      setState(() {
        _gestures = gs;
        _playbackSettings = ps;
      });
    }
    if (_player.platform is NativePlayer) {
      final native = _player.platform as NativePlayer;
      // Fast keyframe seek (<0.5s) instead of decoding intermediate frames.
      await native.setProperty('hr-seek', 'no');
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
        final sec = action == GestureAction.seekForward10 ? 10 : -10;
        final target = _position + Duration(seconds: sec);
        final maxMs =
            _duration.inMilliseconds > 0 ? _duration.inMilliseconds : 0;
        _player.seek(Duration(milliseconds: target.inMilliseconds.clamp(0, maxMs)));
        _showHintTemporarily(sec > 0 ? '快进 10 秒' : '快退 10 秒');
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
      if (mounted && !_isDraggingSeek) setState(() => _position = p);
    }));
    _subs.add(_player.stream.duration.listen((d) {
      if (mounted) setState(() => _duration = d);
    }));
    _subs.add(_player.stream.playing.listen((p) {
      if (mounted) setState(() => _isPlaying = p);
    }));
    _subs.add(_player.stream.buffering.listen((b) {
      if (mounted) setState(() => _isBuffering = b);
    }));

    _subs.add(_player.stream.completed.listen((done) {
      if (done && _currentIndex < widget.playlist.length - 1) {
        _playIndex(_currentIndex + 1);
      }
    }));

    _saveTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      _saveProgress();
    });
    _statsTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_showStats) _refreshStats();
    });
  }

  Future<void> _openCurrent() async {
    final item = _currentItem;
    SmbStreamProxy.instance.cancelPlaybackStreams();
    final String uri = item.sourceType == MediaSourceType.local
        ? item.path
        : SmbStreamProxy.instance.buildUrl(
            serverId: item.smbServerId!,
            smbPath: item.path,
            size: item.size,
          );

    final progress = await MediaHistoryService.instance.getProgress(item.cacheKey);
    final savedMs = progress.positionMs;
    AppLogger.instance.log(
      'PLAYER',
      '开始播放: ${item.name} (历史进度=${savedMs}ms / 总时长=${progress.durationMs}ms)',
    );

    if (_player.platform is NativePlayer) {
      final native = _player.platform as NativePlayer;
      if (savedMs > 3000) {
        await native.setProperty('start', (savedMs / 1000.0).toStringAsFixed(2));
      } else {
        await native.setProperty('start', 'none');
      }
    }

    await _player.open(Media(uri));
    if (_player.platform is NativePlayer) {
      await (_player.platform as NativePlayer).setProperty('start', 'none');
    }
    await _player.setRate(_speed);

    final savedAudio = await MediaHistoryService.instance.getAudioTrack(item.cacheKey);
    final savedSub = await MediaHistoryService.instance.getSubtitleTrack(item.cacheKey);

    if (savedMs > 3000 || savedAudio != null || savedSub != null) {
      try {
        await _player.stream.duration
            .firstWhere((d) => d > Duration.zero)
            .timeout(const Duration(seconds: 6));
        if (!mounted) return;
        if (savedMs > 3000 && _player.state.position.inMilliseconds < 2000) {
          AppLogger.instance.log('PLAYER', '触发续播二次跳转校准: ${item.name} -> ${savedMs}ms');
          await _player.seek(Duration(milliseconds: savedMs));
        }
        await _restoreSavedTracks(item, savedAudio, savedSub);
      } catch (e) {
        AppLogger.instance.log('PLAYER', '等待视频轨道/时长就绪超时: ${item.name} ($e)');
      }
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
    }
  }

  Future<void> _saveProgress({bool updateThumb = false}) async {
    if (_duration.inMilliseconds > 0) {
      await MediaHistoryService.instance.saveDuration(
        _currentItem.cacheKey,
        _duration.inMilliseconds,
      );
    }
    if (_duration.inSeconds < 5) return;
    await MediaHistoryService.instance.savePosition(
      _currentItem.cacheKey,
      _position.inMilliseconds,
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

  String _fmtSpeed(double s) {
    if (s == s.roundToDouble()) return '${s.toInt()}x';
    return '${s}x';
  }

  void _showSpeedSheet() {
    _resetHideTimer();
    const speeds = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 2.5, 3.0, 4.0, 6.0, 8.0];
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF141923),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(14)),
      ),
      constraints: const BoxConstraints(maxWidth: 520),
      builder: (ctx) => SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 10, 14, 14),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Text(
                    '播放速度',
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: Colors.white,
                    ),
                  ),
                  const Spacer(),
                  IconButton(
                    onPressed: () => Navigator.pop(ctx),
                    icon: const Icon(Icons.close_rounded, size: 18, color: Colors.white70),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints.tightFor(width: 28, height: 28),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: speeds.map((s) {
                  final selected = (_speed - s).abs() < 0.01;
                  return InkWell(
                    borderRadius: BorderRadius.circular(8),
                    onTap: () {
                      setState(() {
                        _speed = s;
                        _isSpeedLocked = (s - 1.0).abs() >= 0.01;
                      });
                      _player.setRate(s);
                      Navigator.pop(ctx);
                    },
                    child: Container(
                      width: 72,
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: selected
                            ? const Color(0xFF4F8EF7).withValues(alpha: 0.22)
                            : Colors.white.withValues(alpha: 0.06),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                          color: selected
                              ? const Color(0xFF4F8EF7)
                              : Colors.white12,
                        ),
                      ),
                      child: Text(
                        _fmtSpeed(s),
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                          color: selected ? const Color(0xFF8AB4FF) : Colors.white,
                        ),
                      ),
                    ),
                  );
                }).toList(),
              ),
            ],
          ),
        ),
      ),
    );
  }

  String _formatTrackLabel(String? title, String? language, String id) {
    final t = title?.trim();
    final l = language?.trim();
    if ((t == null || t.isEmpty) && (l == null || l.isEmpty)) {
      if (id == 'auto') return '自动';
      if (id == 'no') return '关闭 / 无';
      return id.isEmpty ? '未知轨道' : '轨道 #$id';
    }
    final parts = <String>[];
    if (t != null && t.isNotEmpty) parts.add(t);
    if (l != null && l.isNotEmpty && l != t) parts.add(l);
    if (id.isNotEmpty && id != 'auto' && id != 'no') {
      return '${parts.join(' · ')} (#$id)';
    }
    return parts.join(' · ');
  }

  Widget _buildTrackRow({
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        decoration: BoxDecoration(
          color: selected
              ? const Color(0xFF4F8EF7).withValues(alpha: 0.16)
              : Colors.transparent,
          border: const Border(
            bottom: BorderSide(color: Colors.white10, width: 0.5),
          ),
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12.5,
                  height: 1.2,
                  color: selected ? const Color(0xFF8AB4FF) : Colors.white.withValues(alpha: 0.9),
                  fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
                ),
              ),
            ),
            if (selected)
              const Padding(
                padding: EdgeInsets.only(left: 6),
                child: Icon(Icons.check_rounded, size: 16, color: Color(0xFF4F8EF7)),
              ),
          ],
        ),
      ),
    );
  }

  void _showTracksSheet() {
    _resetHideTimer();
    final tracks = _player.state.tracks;
    final screenSize = MediaQuery.of(context).size;
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF141923),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(14)),
      ),
      constraints: BoxConstraints(
        maxHeight: screenSize.height * 0.86,
        maxWidth: 780,
      ),
      builder: (ctx) {
        var currentAudio = _player.state.track.audio;
        var currentSub = _player.state.track.subtitle;
        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            return SafeArea(
              top: false,
              child: SizedBox(
                height: screenSize.height * 0.82,
                child: Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 6, 8, 6),
                      child: Row(
                        children: [
                          const Text(
                            '音轨与字幕',
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                              color: Colors.white,
                            ),
                          ),
                          const Spacer(),
                          IconButton(
                            onPressed: () => Navigator.pop(ctx),
                            icon: const Icon(Icons.close_rounded, size: 18, color: Colors.white70),
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints.tightFor(width: 30, height: 30),
                            tooltip: '关闭',
                          ),
                        ],
                      ),
                    ),
                    const Divider(height: 1, color: Colors.white12),
                    Expanded(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Expanded(
                            child: Column(
                              children: [
                                Container(
                                  width: double.infinity,
                                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                                  color: Colors.white.withValues(alpha: 0.04),
                                  child: Row(
                                    children: [
                                      const Icon(Icons.audiotrack_rounded, size: 14, color: Color(0xFF4F8EF7)),
                                      const SizedBox(width: 5),
                                      Text(
                                        '音轨 (${tracks.audio.length})',
                                        style: const TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w600,
                                          color: Colors.white70,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                const Divider(height: 1, color: Colors.white12),
                                Expanded(
                                  child: ListView.builder(
                                    padding: EdgeInsets.zero,
                                    itemCount: tracks.audio.length,
                                    itemBuilder: (_, i) {
                                      final a = tracks.audio[i];
                                      return _buildTrackRow(
                                        label: _formatTrackLabel(a.title, a.language, a.id),
                                        selected: currentAudio == a,
                                        onTap: () {
                                          _player.setAudioTrack(a);
                                          setSheetState(() => currentAudio = a);
                                          MediaHistoryService.instance.saveAudioTrack(
                                            _currentItem.cacheKey,
                                            id: a.id,
                                            language: a.language,
                                            title: a.title,
                                          );
                                          AppLogger.instance.log(
                                            'PLAYER',
                                            '记住音轨选择: ${_currentItem.name} -> id=${a.id}, lang=${a.language}, title=${a.title}',
                                          );
                                        },
                                      );
                                    },
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const VerticalDivider(width: 1, color: Colors.white12),
                          Expanded(
                            child: Column(
                              children: [
                                Container(
                                  width: double.infinity,
                                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                                  color: Colors.white.withValues(alpha: 0.04),
                                  child: Row(
                                    children: [
                                      const Icon(Icons.subtitles_rounded, size: 14, color: Color(0xFF4F8EF7)),
                                      const SizedBox(width: 5),
                                      Text(
                                        '字幕 (${tracks.subtitle.length})',
                                        style: const TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w600,
                                          color: Colors.white70,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                const Divider(height: 1, color: Colors.white12),
                                Expanded(
                                  child: ListView.builder(
                                    padding: EdgeInsets.zero,
                                    itemCount: tracks.subtitle.length,
                                    itemBuilder: (_, i) {
                                      final s = tracks.subtitle[i];
                                      return _buildTrackRow(
                                        label: _formatTrackLabel(s.title, s.language, s.id),
                                        selected: currentSub == s,
                                        onTap: () {
                                          _player.setSubtitleTrack(s);
                                          setSheetState(() => currentSub = s);
                                          MediaHistoryService.instance.saveSubtitleTrack(
                                            _currentItem.cacheKey,
                                            id: s.id,
                                            language: s.language,
                                            title: s.title,
                                          );
                                          AppLogger.instance.log(
                                            'PLAYER',
                                            '记住字幕选择: ${_currentItem.name} -> id=${s.id}, lang=${s.language}, title=${s.title}',
                                          );
                                        },
                                      );
                                    },
                                  ),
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
          },
        );
      },
    );
  }

  Future<void> _refreshStats() async {
    if (!mounted) return;
    final st = _player.state;
    String vCodec = '-';
    String aCodec = '-';
    String hwdec = '-';
    String fps = '-';
    String vBitrate = '-';
    String aBitrate = '-';
    String cacheDur = '-';
    String drops = '-';

    if (_player.platform is NativePlayer) {
      final np = _player.platform as NativePlayer;
      Future<String> prop(String k) async {
        try {
          final v = await np.getProperty(k);
          return v.isEmpty ? '-' : v;
        } catch (_) {
          return '-';
        }
      }
      vCodec = await prop('video-codec');
      aCodec = await prop('audio-codec-name');
      hwdec = await prop('hwdec-current');
      fps = await prop('estimated-vf-fps');
      vBitrate = await prop('video-bitrate');
      aBitrate = await prop('audio-bitrate');
      cacheDur = await prop('demuxer-cache-duration');
      drops = await prop('frame-drop-count');
    }

    final res = (st.width != null && st.height != null)
        ? '${st.width}x${st.height}'
        : '-';
    final vKbps = (double.tryParse(vBitrate) ?? 0) > 0
        ? '${((double.parse(vBitrate)) / 1000).round()} kbps'
        : '-';
    final aKbps = (double.tryParse(aBitrate) ?? 0) > 0
        ? '${((double.parse(aBitrate)) / 1000).round()} kbps'
        : '-';
    final fpsFmt = (double.tryParse(fps) ?? 0) > 0
        ? double.parse(fps).toStringAsFixed(2)
        : '-';
    final cacheFmt = (double.tryParse(cacheDur) ?? 0) > 0
        ? '${double.parse(cacheDur).toStringAsFixed(1)}s'
        : '-';

    if (mounted) {
      setState(() {
        _statsText = [
          '分辨率: $res   FPS: $fpsFmt',
          '视频编码: $vCodec ($vKbps)',
          '硬解状态: $hwdec   丢帧: $drops',
          '音频编码: $aCodec ($aKbps)',
          '缓冲时长: $cacheFmt   倍速: ${_speed}x',
          '缓存进度: ${_fmt(st.buffer)}',
        ].join('\n');
      });
    }
  }

  String _fmt(Duration d) {
    final h = d.inHours;
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return h > 0 ? '$h:$m:$s' : '$m:$s';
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

    await _restoreOrientation();
    if (mounted) {
      Navigator.of(context).pop(true);
    }
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _saveTimer?.cancel();
    _statsTimer?.cancel();
    _seekDebounceTimer?.cancel();
    _hintClearTimer?.cancel();
    if (!_isExiting) {
      SmbStreamProxy.instance.cancelPlaybackStreams();
      ThumbnailService.instance.setPlaybackPaused(false);
      _saveProgress(updateThumb: false);
      _restoreOrientation();
    }
    for (final s in _subs) {
      s.cancel();
    }
    _player.dispose();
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
      body: Stack(
        fit: StackFit.expand,
        children: [
          if (_currentItem.isAudio)
            Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.music_note_rounded, size: 96, color: Color(0xFF4F8EF7)),
                  const SizedBox(height: 16),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 32),
                    child: Text(
                      _currentItem.name,
                      style: const TextStyle(color: Colors.white, fontSize: 18),
                      textAlign: TextAlign.center,
                    ),
                  ),
                ],
              ),
            )
          else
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
                Offset? doubleTapPos;
                return GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => _runTapAction(_gestures.singleTap),
                  onDoubleTapDown: (d) => doubleTapPos = d.localPosition,
                  onDoubleTap: () {
                    final isLeft = (doubleTapPos?.dx ?? 0) < size.width / 2;
                    _runTapAction(isLeft
                        ? _gestures.doubleTapLeft
                        : _gestures.doubleTapRight);
                  },
                  onLongPressStart: (_) {
                    final action = _gestures.longPress;
                    if (action == GestureAction.speed2x ||
                        action == GestureAction.speed1_5x) {
                      _hintClearTimer?.cancel();
                      final rate = action == GestureAction.speed2x ? 2.0 : 1.5;
                      _isLongPress2x = true;
                      _longPressHandledToggle = false;
                      if (_isSpeedLocked || (_speed - 1.0).abs() >= 0.01) {
                        setState(() => _gestureHint = '${_fmtSpeed(_speed)} 倍速中 (下滑解除)');
                      } else {
                        _player.setRate(rate);
                        setState(() => _gestureHint = '${_fmtSpeed(rate)} 倍速播放 >> (下滑锁定)');
                      }
                    }
                  },
                  onLongPressMoveUpdate: (details) {
                    if (!_isLongPress2x || _longPressHandledToggle) return;
                    if (details.offsetFromOrigin.dy >= _longPressLockSlidePx) {
                      _longPressHandledToggle = true;
                      HapticFeedback.mediumImpact();
                      final action = _gestures.longPress;
                      final rate = action == GestureAction.speed2x ? 2.0 : 1.5;
                      if (_isSpeedLocked || (_speed - 1.0).abs() >= 0.01) {
                        _isSpeedLocked = false;
                        _speed = 1.0;
                        _player.setRate(1.0);
                        setState(() => _gestureHint = '已解除倍速，恢复 1x');
                      } else {
                        _isSpeedLocked = true;
                        _speed = rate;
                        _player.setRate(rate);
                        setState(() => _gestureHint = '已锁定 ${_fmtSpeed(rate)} 倍速');
                      }
                    }
                  },
                  onLongPressEnd: (_) {
                    if (_isLongPress2x) {
                      _isLongPress2x = false;
                      _player.setRate(_speed);
                      if (_longPressHandledToggle) {
                        _hintClearTimer?.cancel();
                        _hintClearTimer = Timer(const Duration(milliseconds: 900), () {
                          if (mounted && !_isLongPress2x) {
                            setState(() => _gestureHint = null);
                          }
                        });
                      } else {
                        setState(() => _gestureHint = null);
                      }
                      _longPressHandledToggle = false;
                    }
                  },
                  onLongPressCancel: () {
                    if (_isLongPress2x) {
                      _isLongPress2x = false;
                      _longPressHandledToggle = false;
                      _player.setRate(_speed);
                      setState(() => _gestureHint = null);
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
                    _wasPlayingBeforeSeekDrag = false;
                    _dragStartPosition = _position;
                    _dragTargetPosition = _position;
                    _lastDragTime = DateTime.now();
                  },
                  onHorizontalDragUpdate: (details) {
                    if (!_isDraggingSeek || _duration.inMilliseconds <= 0) {
                      return;
                    }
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
                      _dragStartPosition = _position;
                      _dragTargetPosition = _position;
                      _lastDragTime = DateTime.now();
                    }

                    final now = DateTime.now();
                    final dtMs = now.difference(_lastDragTime).inMilliseconds.clamp(1, 500);
                    _lastDragTime = now;

                    final fracDx = details.delta.dx / size.width;
                    final speedScreenPerSec = fracDx.abs() / (dtMs / 1000.0);

                    // Instantaneous adaptive granularity:
                    // - Slow (<0.25 screen/s): fine-grained ~25s per screen width
                    // - Medium (0.25..0.9 screen/s): smooth ramp
                    // - Fast (>=0.9 screen/s): up to 50% of total duration per screen width
                    final totalSec = _duration.inSeconds.toDouble();
                    final double spanPerScreen;
                    if (speedScreenPerSec < 0.25) {
                      spanPerScreen = 25.0;
                    } else if (speedScreenPerSec < 0.9) {
                      final t = (speedScreenPerSec - 0.25) / 0.65;
                      final fastSpan = (totalSec * 0.45).clamp(60.0, 1800.0);
                      spanPerScreen = 25.0 + t * (fastSpan - 25.0);
                    } else {
                      spanPerScreen = (totalSec * 0.50).clamp(90.0, 2400.0);
                    }

                    final deltaMs = (fracDx * spanPerScreen * 1000).round();
                    final nextMs = (_dragTargetPosition.inMilliseconds + deltaMs)
                        .clamp(0, _duration.inMilliseconds);
                    _dragTargetPosition = Duration(milliseconds: nextMs);
                    final diffSec =
                        (_dragTargetPosition - _dragStartPosition).inSeconds;
                    final sign = diffSec >= 0 ? '+' : '';
                    setState(() {
                      _position = _dragTargetPosition;
                      _gestureHint =
                          '${_fmt(_dragTargetPosition)} / ${_fmt(_duration)} ($sign${diffSec}s)';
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
                      _wasPlayingBeforeSeekDrag = false;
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
                    setState(() => _gestureHint = null);
                  },
                  onHorizontalDragCancel: () {
                    final shouldResume = _seekDragActive && _wasPlayingBeforeSeekDrag;
                    _isDraggingSeek = false;
                    _seekDragActive = false;
                    _dragAccumulatedDx = 0.0;
                    _wasPlayingBeforeSeekDrag = false;
                    if (shouldResume) {
                      _player.play();
                    }
                    setState(() => _gestureHint = null);
                  },
                  onVerticalDragUpdate: (details) async {
                    final delta = -details.delta.dy / size.height;
                    final isLeft = details.localPosition.dx < size.width / 2;
                    final action = isLeft
                        ? _gestures.leftVerticalDrag
                        : _gestures.rightVerticalDrag;
                    if (action == GestureAction.brightness) {
                      _brightness = (_brightness + delta).clamp(0.0, 1.0);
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

          if (_showStats && _statsText.isNotEmpty)
            Positioned(
              left: 16,
              top: 64,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: size.width * 0.65,
                  maxHeight: size.height * 0.58,
                ),
                child: Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.72),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: Colors.white24),
                  ),
                  child: SingleChildScrollView(
                    child: Text(
                      _statsText,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 11,
                        fontFamily: 'monospace',
                        height: 1.35,
                      ),
                    ),
                  ),
                ),
              ),
            ),

          if (_isBuffering)
            const IgnorePointer(
              child: Center(
                child: CircularProgressIndicator(color: Colors.white),
              ),
            ),

          if (_gestureHint != null)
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
                            tooltip: '播放统计信息',
                            onPressed: () {
                              setState(() => _showStats = !_showStats);
                              if (_showStats) _refreshStats();
                              _resetHideTimer();
                            },
                          ),
                          IconButton(
                            icon: const Icon(Icons.subtitles_outlined,
                                color: Colors.white),
                            tooltip: '音轨与字幕',
                            onPressed: _showTracksSheet,
                          ),
                          IconButton(
                            icon: const Icon(Icons.aspect_ratio,
                                color: Colors.white),
                            tooltip: '画面比例',
                            onPressed: _cycleBoxFit,
                          ),
                          TextButton(
                            onPressed: _showSpeedSheet,
                            child: Text(
                              '${_speed}x',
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
                                    setState(() {
                                      _isSliderDragging = true;
                                      _sliderValueMs = v;
                                    });
                                    _resetHideTimer();
                                  },
                                  onChanged: (v) {
                                    setState(() => _sliderValueMs = v);
                                    _resetHideTimer();
                                  },
                                  onChangeEnd: (v) {
                                    setState(() {
                                      _isSliderDragging = false;
                                      _position = Duration(milliseconds: v.round());
                                    });
                                    _player.seek(Duration(milliseconds: v.round()));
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
                                    icon: const Icon(Icons.skip_previous,
                                        color: Colors.white),
                                    onPressed: _currentIndex > 0
                                        ? () => _playIndex(_currentIndex - 1)
                                        : null,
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
                                    icon: const Icon(Icons.skip_next,
                                        color: Colors.white),
                                    onPressed: _currentIndex <
                                            widget.playlist.length - 1
                                        ? () => _playIndex(_currentIndex + 1)
                                        : null,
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