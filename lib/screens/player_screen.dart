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
  bool _isDraggingSeek = false;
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
    final String uri = item.sourceType == MediaSourceType.local
        ? item.path
        : SmbStreamProxy.instance.buildUrl(
            serverId: item.smbServerId!,
            smbPath: item.path,
            size: item.size,
          );

    AppLogger.instance.log('PLAYER', '开始播放: ${item.name}');
    await _player.open(Media(uri));
    await _player.setRate(_speed);

    final prefs = await SharedPreferences.getInstance();
    final savedMs = prefs.getInt('pos_${item.cacheKey}') ?? 0;
    if (savedMs > 3000) {
      await _player.seek(Duration(milliseconds: savedMs));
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
    if (updateThumb && _currentItem.isVideo && _position.inSeconds >= 3) {
      unawaited(
        ThumbnailService.instance.updateThumbnailAtPosition(
          _currentItem,
          _position.inMilliseconds,
        ),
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

  void _showSpeedSheet() {
    _resetHideTimer();
    const speeds = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0];
    showModalBottomSheet(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: speeds
              .map(
                (s) => ListTile(
                  title: Text('${s}x'),
                  trailing: _speed == s ? const Icon(Icons.check) : null,
                  onTap: () {
                    setState(() => _speed = s);
                    _player.setRate(s);
                    Navigator.pop(ctx);
                  },
                ),
              )
              .toList(),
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

  @override
  void dispose() {
    _hideTimer?.cancel();
    _saveTimer?.cancel();
    _statsTimer?.cancel();
    _seekDebounceTimer?.cancel();
    ThumbnailService.instance.setPlaybackPaused(false);
    _saveProgress(updateThumb: true);
    for (final s in _subs) {
      s.cancel();
    }
    if (_playbackSettings.stopBufferOnExit) {
      _player.stop().whenComplete(() => _player.dispose());
    } else {
      _player.dispose();
    }
    _restoreOrientation();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.of(context).size;
    return Scaffold(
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
                      final rate = action == GestureAction.speed2x ? 2.0 : 1.5;
                      _isLongPress2x = true;
                      _player.setRate(rate);
                      setState(() => _gestureHint = '${rate}x 倍速播放 >>');
                    }
                  },
                  onLongPressEnd: (_) {
                    if (_isLongPress2x) {
                      _isLongPress2x = false;
                      _player.setRate(_speed);
                      setState(() => _gestureHint = null);
                    }
                  },
                  onLongPressCancel: () {
                    if (_isLongPress2x) {
                      _isLongPress2x = false;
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
                    _dragStartPosition = _position;
                    _dragTargetPosition = _position;
                    _lastDragTime = DateTime.now();
                  },
                  onHorizontalDragUpdate: (details) {
                    if (!_isDraggingSeek || _duration.inMilliseconds <= 0) {
                      return;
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
                      _isDraggingSeek = false;
                      final target = _dragTargetPosition;
                      _seekDebounceTimer?.cancel();
                      _seekDebounceTimer = Timer(
                        const Duration(milliseconds: 50),
                        () {
                          if (mounted) _player.seek(target);
                        },
                      );
                    }
                    setState(() => _gestureHint = null);
                  },
                  onHorizontalDragCancel: () {
                    _isDraggingSeek = false;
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
                            onPressed: () => Navigator.pop(context),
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
    );
  }
}