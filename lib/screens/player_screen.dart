import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../services/mpv_player.dart';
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
import '../services/mini_audio_player_service.dart';
import '../services/background_playback_service.dart';
import '../services/media_history_service.dart';
import '../services/player_self_test.dart';
import '../services/playlist_controller.dart';
import '../services/remote_server_repository.dart';
import '../services/seek_preview_service.dart';
import '../services/smb2_avio_service.dart';
import '../services/smb_stream_proxy.dart';
import '../services/thumbnail_service.dart';
import '../widgets/episode_picker_sheet.dart';
import '../widgets/player_sheets.dart';
import '../widgets/subtitle_delay_sheet.dart';
import '../widgets/player_stats_overlay.dart';
import '../widgets/seek_preview_debug_overlay.dart';
import '../widgets/seek_preview_overlay.dart';

part 'player_screen_playback.dart';
part 'player_screen_controls.dart';
part 'player_screen_widgets.dart';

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
  });


  @override
  State<PlayerScreen> createState() => _PlayerScreenState();
}

const String _kHwdecZeroCopyOrder = 'mediacodec,mediacodec-copy,auto-safe';

class _PlayerScreenState extends State<PlayerScreen> with WidgetsBindingObserver {
  late final MpvPlayer _player;
  late int _currentIndex;

  bool _showControls = true;
  bool _locked = false;
  bool _isLandscape = true;
  BoxFit _boxFit = BoxFit.contain;
  double _speed = 1.0;
  double _lastAppliedRate = 1.0;
  String _lastSkipFrame = 'default';
  String _lastFrameDrop = 'vo';
  bool _isLongPress2x = false;
  bool _isExiting = false;
  bool _handedOffToMini = false;
  bool _openingMedia = false;
  bool _isInBackground = false;
  bool _wasPlayingBeforeBackground = false;
  late final PlaylistController _playlistCtrl;
  DateTime _lastBgProgressSync = DateTime.fromMillisecondsSinceEpoch(0);
  double _subtitleDelaySec = 0.0;
  static const MethodChannel _pipChannel = MethodChannel('com.katyurua.playerxreader/pip');
  bool _isInPipMode = false;
  List<BrowserItem> _externalSubtitles = [];
  String? _activeExternalSubKey;
  bool _isSpeedLocked = false;
  bool _longPressHandledToggle = false;
  bool _longPressShowFeedback = false;
  bool _longPressWillUnlock = false;
  double _longPressSlideProgress = 0.0;
  double _longPressActiveRate = 2.0;
  Timer? _hintClearTimer;
  bool _isVerticalDragging = false;
  int _verticalDragGen = 0;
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
  bool _showBufferingSpinner = false;
  Timer? _bufferingShowTimer;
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
  double _dragAccumulatedDx = 0.0;
  Duration _dragStartPosition = Duration.zero;
  Duration _dragTargetPosition = Duration.zero;
  double _dragSignedDeltaMs = 0.0;
  double _dragSmoothedSpeed = 0.45;
  DateTime _lastDragTime = DateTime.now();
  Timer? _seekDebounceTimer;

  bool _selfTestTriggered = false;
  bool _selfTestRunning = false;
  String? _selfTestStatusText;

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
    _currentIndex = widget.initialIndex;
    _playlistCtrl = PlaylistController(
      playlist: widget.playlist,
      currentIndex: _currentIndex,
      loopMode: PlayLoopMode.listLoop,
    );
    _player = MpvPlayer();

    WidgetsBinding.instance.addObserver(this);
    _bindBackgroundCommands();
    _pipChannel.setMethodCallHandler((call) async {
      if (call.method == 'onPipModeChanged' && mounted) {
        final inPip = call.arguments == true;
        setState(() {
          _isInPipMode = inPip;
          if (inPip) _showControls = false;
        });
      }
    });
    _enterSavedFullscreenOrientation();
    _initBrightness();
    _bindStreams();
    _bufferingShowTimer = Timer(const Duration(milliseconds: 250), () {
      if (mounted && _isBuffering && !_isExiting) {
        setState(() => _showBufferingSpinner = true);
      }
    });
    _initAndOpen();
    _resetHideTimer();
  }


  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_isExiting) return;
    if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) {
      _isInBackground = true;
      _syncKeepScreenOn();
      if (_bgPlaybackEnabled) {
        if (_currentItem.isVideo) {
          _player.setProperty('vid', 'no');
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
      _syncKeepScreenOn();
      if (_bgPlaybackEnabled) {
        if (_currentItem.isVideo) {
          _player.setProperty('vid', 'auto');
        }
      } else if (_wasPlayingBeforeBackground) {
        _wasPlayingBeforeBackground = false;
        _player.play();
      }
      if (mounted) setState(() {});
    }
  }


  @override
  void dispose() {
    _pipChannel.setMethodCallHandler(null);
    unawaited(BackgroundPlaybackService.instance.setKeepScreenOn(false));
    WidgetsBinding.instance.removeObserver(this);
    unawaited(SeekPreviewService.instance.stopAndClear());
    if (!_handedOffToMini) {
      BackgroundPlaybackService.instance.clearCommandHandler(this);
      // 若已由 _exitPlayer() 主动停止，避免路由销毁时二次调用 stop() 与快速重进的新播放器竞态
      if (!_isExiting) {
        unawaited(BackgroundPlaybackService.instance.stop());
      }
    }
    _hideTimer?.cancel();
    _saveTimer?.cancel();
    _statsTimer?.cancel();
    _seekDebounceTimer?.cancel();
    _hintClearTimer?.cancel();
    _bufferingShowTimer?.cancel();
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
      body: Stack(
        fit: StackFit.expand,
        children: [
          Center(
              child: MpvVideoView(
                fit: _boxFit,
              ),
            ),

          if (_selfTestRunning && _selfTestStatusText != null)
            Positioned(
              top: MediaQuery.of(context).padding.top + 12,
              left: 0,
              right: 0,
              child: IgnorePointer(
                child: Center(
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.72),
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(color: Colors.amberAccent.withValues(alpha: 0.7)),
                    ),
                    child: Text(
                      '自检中: $_selfTestStatusText',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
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
                      if ((_speed - _lastAppliedRate).abs() >= 0.001) {
                        _applyPlaybackRate(_speed);
                      }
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
                      if ((_speed - _lastAppliedRate).abs() >= 0.001) {
                        _applyPlaybackRate(_speed);
                      }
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
                      final target = _dragTargetPosition;
                      _isDraggingSeek = false;
                      _seekDragActive = false;
                      _dragAccumulatedDx = 0.0;
                      _dragSignedDeltaMs = 0.0;
                      SeekPreviewService.instance.setBufferingPaused(false);
                      if (wasActive) {
                        _seekDebounceTimer?.cancel();
                        _position = target;
                        unawaited(_player.seek(target));
                      }
                    }
                    setState(() {
                      _gestureHint = null;
                      _seekPreviewBytes = null;
                    });
                  },
                  onHorizontalDragCancel: () {
                    _isDraggingSeek = false;
                    _seekDragActive = false;
                    _dragAccumulatedDx = 0.0;
                    _dragSignedDeltaMs = 0.0;
                    SeekPreviewService.instance.setBufferingPaused(false);
                    setState(() {
                      _gestureHint = null;
                      _seekPreviewBytes = null;
                    });
                  },
                  onVerticalDragStart: (_) {
                    _isVerticalDragging = true;
                    _verticalDragGen++;
                    _hintClearTimer?.cancel();
                  },
                  onVerticalDragUpdate: (details) {
                    if (!_isVerticalDragging) {
                      _isVerticalDragging = true;
                      _verticalDragGen++;
                    }
                    final myGen = _verticalDragGen;
                    final delta = -details.delta.dy / size.height;
                    final isLeft = details.localPosition.dx < size.width / 2;
                    final action = isLeft
                        ? _gestures.leftVerticalDrag
                        : _gestures.rightVerticalDrag;
                    if (action == GestureAction.brightness) {
                      _brightness = (_brightness + delta).clamp(0.0, 1.0);
                      _brightnessModified = true;
                      final target = _brightness;
                      if (mounted) {
                        _hintClearTimer?.cancel();
                        setState(() => _gestureHint =
                            '亮度 ${(target * 100).round()}%');
                        _hintClearTimer = Timer(const Duration(milliseconds: 1200), () {
                          if (mounted && !_isVerticalDragging && _verticalDragGen == myGen) {
                            setState(() => _gestureHint = null);
                          }
                        });
                      }
                      unawaited(
                        ScreenBrightness()
                            .setApplicationScreenBrightness(target)
                            .catchError((Object e) {
                          AppLogger.instance.log('PLAYER', '捕获异常(L1534): $e');
                        }),
                      );
                    } else if (action == GestureAction.volume) {
                      _systemVolume = (_systemVolume + delta).clamp(0.0, 1.0);
                      final target = _systemVolume;
                      if (mounted) {
                        _hintClearTimer?.cancel();
                        setState(() => _gestureHint =
                            '系统音量 ${(target * 100).round()}%');
                        _hintClearTimer = Timer(const Duration(milliseconds: 1200), () {
                          if (mounted && !_isVerticalDragging && _verticalDragGen == myGen) {
                            setState(() => _gestureHint = null);
                          }
                        });
                      }
                      unawaited(
                        VolumeController.instance
                            .setVolume(target)
                            .catchError((Object e) {
                          AppLogger.instance.log('PLAYER', '捕获异常(L1543): $e');
                        }),
                      );
                    }
                  },
                  onVerticalDragEnd: (_) {
                    _isVerticalDragging = false;
                    _verticalDragGen++;
                    _hintClearTimer?.cancel();
                    if (mounted) setState(() => _gestureHint = null);
                  },
                  onVerticalDragCancel: () {
                    _isVerticalDragging = false;
                    _verticalDragGen++;
                    _hintClearTimer?.cancel();
                    if (mounted) setState(() => _gestureHint = null);
                  },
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

          if (_showBufferingSpinner)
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
          if (_showControls && !_isInPipMode)
            _buildControlsOverlay(context, size),
        ],
      ),
      ),
    );
  }

  void _setState(VoidCallback fn) => setState(fn);
}

