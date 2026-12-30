import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../services/lyrics_service.dart';
import '../services/playlist_controller.dart';

part 'audio_player_view_controls.dart';
part 'audio_player_view_components.dart';

/// Apple Music 风格音乐播放视图：
/// - 竖屏：封面态 / 歌词态一键切换（底部歌词图标），保留顶部返回与底部控制栏；
/// - 横屏 / 平板：左右分栏（左侧封面渐隐融入背景 + 控制，右侧大号动态歌词）；
/// - 性能优先：背景仅对超小图（cacheWidth: 32）做高斯模糊；歌词远近层次使用透明度与缩放，
///   避免对每行歌词施加实时 ImageFilter.blur。
class AudioPlayerView extends StatefulWidget {
  final String title;
  final String? artist;
  final Uint8List? coverBytes;
  final LyricsDocument? lyrics;
  final bool isPlaying;
  final Stream<Duration> positionStream;
  final Duration initialPosition;
  final Duration duration;
  final PlayLoopMode loopMode;
  final double volume;
  final bool canGoPrev;
  final bool canGoNext;
  final VoidCallback onTogglePlay;
  final ValueChanged<Duration> onSeek;
  final VoidCallback? onPrev;
  final VoidCallback? onNext;
  final VoidCallback onCycleMode;
  final ValueChanged<double> onVolumeChanged;
  final VoidCallback onOpenPlaylist;
  final VoidCallback? onPickLyrics;
  final VoidCallback? onOpenSettings;
  final VoidCallback? onOpenAudioInfo;
  final VoidCallback? onOpenEqualizer;
  final VoidCallback? onPickCover;
  final double lyricsFontSize;
  final double lyricsLineHeight;
  final double lyricsLetterSpacing;
  final double lyricsLineSpacing;
  final bool lyricsCenterAlign;
  final int lyricsOffsetMs;
  final bool lyricsAutoDownloading;
  final bool initialShowLyrics;
  final ValueChanged<bool>? onToggleLyrics;
  final VoidCallback onBack;

  const AudioPlayerView({
    super.key,
    required this.title,
    this.artist,
    this.coverBytes,
    this.lyrics,
    required this.isPlaying,
    required this.positionStream,
    required this.initialPosition,
    required this.duration,
    required this.loopMode,
    required this.volume,
    required this.canGoPrev,
    required this.canGoNext,
    required this.onTogglePlay,
    required this.onSeek,
    this.onPrev,
    this.onNext,
    required this.onCycleMode,
    required this.onVolumeChanged,
    required this.onOpenPlaylist,
    this.onPickLyrics,
    this.onOpenSettings,
    this.onOpenAudioInfo,
    this.onOpenEqualizer,
    this.onPickCover,
    this.lyricsFontSize = 25.0,
    this.lyricsLineHeight = 1.28,
    this.lyricsLetterSpacing = -0.2,
    this.lyricsLineSpacing = 10.0,
    this.lyricsCenterAlign = false,
    this.lyricsOffsetMs = 0,
    this.lyricsAutoDownloading = false,
    this.initialShowLyrics = true,
    this.onToggleLyrics,
    required this.onBack,
  });

  @override
  State<AudioPlayerView> createState() => _AudioPlayerViewState();
}

class _AudioPlayerViewState extends State<AudioPlayerView> {
  bool _showLyrics = true;
  bool _userDraggingSeek = false;
  double _dragSeekMs = 0;

  Duration _pos = Duration.zero;
  StreamSubscription<Duration>? _posSub;

  @override
  void initState() {
    super.initState();
    _showLyrics = widget.initialShowLyrics;
    _pos = widget.initialPosition;
    _posSub = widget.positionStream.listen((d) {
      if (!mounted || _userDraggingSeek) return;
      setState(() => _pos = d);
    });
  }

  @override
  void didUpdateWidget(covariant AudioPlayerView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialShowLyrics != widget.initialShowLyrics) {
      _showLyrics = widget.initialShowLyrics;
    }
    if (oldWidget.positionStream != widget.positionStream) {
      _posSub?.cancel();
      _posSub = widget.positionStream.listen((d) {
        if (!mounted || _userDraggingSeek) return;
        setState(() => _pos = d);
      });
    }
  }

  @override
  void dispose() {
    _posSub?.cancel();
    super.dispose();
  }

  String _displayTitle() {
    return widget.title.trim();
  }

  String _displayArtist() {
    return widget.artist?.trim() ?? '';
  }

  String _fmtDuration(Duration d) {
    final total = d.inSeconds.clamp(0, 359999);
    final m = total ~/ 60;
    final s = total % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  IconData _loopIcon() {
    switch (widget.loopMode) {
      case PlayLoopMode.singleLoop:
        return Icons.repeat_one_rounded;
      case PlayLoopMode.shuffle:
        return Icons.shuffle_rounded;
      case PlayLoopMode.listLoop:
        return Icons.repeat_rounded;
      case PlayLoopMode.sequential:
        return Icons.arrow_forward_rounded;
    }
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: [
        _AmbientCoverBackground(coverBytes: widget.coverBytes),
        SafeArea(
          child: LayoutBuilder(
            builder: (context, constraints) {
              final isLandscapeSplit = constraints.maxWidth >= 680 &&
                  constraints.maxWidth > constraints.maxHeight;
              return isLandscapeSplit
                  ? _buildLandscapeLayout(constraints)
                  : _buildPortraitLayout(constraints);
            },
          ),
        ),
      ],
    );
  }

  Widget _buildLandscapeLayout(BoxConstraints constraints) {
    final showLyricsPane = _showLyrics;
    final title = _displayTitle();
    final artist = _displayArtist();
    final totalW = constraints.maxWidth;
    final targetRightW = totalW * 0.55;

    return TweenAnimationBuilder<double>(
      tween: Tween<double>(end: showLyricsPane ? 1.0 : 0.0),
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeInOutCubic,
      builder: (context, t, _) {
        final leftW = totalW - targetRightW * t;
        final rightW = targetRightW * t;
        final coverMaxW = lerpDouble(420.0, 360.0, t)!;
        final headerAlignment = Alignment.lerp(
          Alignment.center,
          Alignment.centerLeft,
          t,
        )!;
        final leftUtilityOpacity = (1.0 - t * 1.4).clamp(0.0, 1.0);
        final rightPaneOpacity = ((t - 0.12) / 0.88).clamp(0.0, 1.0);

        return Row(
          children: [
            SizedBox(
              width: leftW,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(28, 12, 24, 20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Align(
                      alignment: Alignment.centerLeft,
                      child: IconButton(
                        onPressed: widget.onBack,
                        icon: const Icon(Icons.keyboard_arrow_down_rounded, color: Colors.white),
                        iconSize: 30,
                        tooltip: '返回',
                      ),
                    ),
                    Expanded(
                      child: Center(
                        child: ConstrainedBox(
                          constraints: BoxConstraints(
                            maxWidth: coverMaxW,
                            maxHeight: constraints.maxHeight * 0.56,
                          ),
                          child: _ArtworkFrame(
                            coverBytes: widget.coverBytes,
                            softBottomFade: showLyricsPane,
                            onLongPress:
                                widget.coverBytes == null ? widget.onPickCover : null,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 14),
                    Align(
                      alignment: headerAlignment,
                      child: _buildTrackHeader(title, artist, centered: !showLyricsPane),
                    ),
                    const SizedBox(height: 10),
                    _buildSeekBar(),
                    const SizedBox(height: 12),
                    _buildTransportRow(compact: true),
                    const SizedBox(height: 12),
                    _buildVolumeRow(),
                    if (t < 0.999)
                      ClipRect(
                        child: Align(
                          alignment: Alignment.topCenter,
                          heightFactor: 1.0 - t,
                          child: Opacity(
                            opacity: leftUtilityOpacity,
                            child: Padding(
                              padding: const EdgeInsets.only(top: 8),
                              child: _buildBottomUtilityBar(centered: true),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            if (t > 0.001)
              SizedBox(
                width: rightW,
                child: ClipRect(
                  child: OverflowBox(
                    alignment: Alignment.centerLeft,
                    minWidth: targetRightW,
                    maxWidth: targetRightW,
                    child: Opacity(
                      opacity: rightPaneOpacity,
                      child: Transform.translate(
                        offset: Offset(20.0 * (1.0 - t), 0),
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(12, 20, 28, 16),
                          child: Column(
                            children: [
                              Expanded(
                                child: _LyricsScrollPane(
                                  lyrics: widget.lyrics,
                                  position: _pos + Duration(milliseconds: widget.lyricsOffsetMs),
                                  onSeek: (pos) {
                                    final adj = pos - Duration(milliseconds: widget.lyricsOffsetMs);
                                    widget.onSeek(adj.isNegative ? Duration.zero : adj);
                                  },
                                  fontSize: widget.lyricsFontSize + 3,
                                  lineHeight: widget.lyricsLineHeight,
                                  letterSpacing: widget.lyricsLetterSpacing,
                                  lineSpacing: widget.lyricsLineSpacing,
                                  centerAlign: widget.lyricsCenterAlign,
                                  isAutoDownloading: widget.lyricsAutoDownloading,
                                ),
                              ),
                              const SizedBox(height: 8),
                              _buildBottomUtilityBar(centered: false),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _buildPortraitLayout(BoxConstraints constraints) {
    final title = _displayTitle();
    final artist = _displayArtist();

    return Padding(
      padding: const EdgeInsets.fromLTRB(22, 6, 22, 16),
      child: Column(
        children: [
          Row(
            children: [
              IconButton(
                onPressed: widget.onBack,
                icon: const Icon(Icons.keyboard_arrow_down_rounded, color: Colors.white),
                iconSize: _showLyrics ? 28 : 30,
              ),
              Expanded(
                child: AnimatedSwitcher(
                  duration: const Duration(milliseconds: 160),
                  switchInCurve: Curves.easeOutCubic,
                  switchOutCurve: Curves.easeInCubic,
                  layoutBuilder: (currentChild, previousChildren) {
                    return Stack(
                      alignment: Alignment.centerLeft,
                      children: [
                        ...previousChildren,
                        if (currentChild != null) currentChild,
                      ],
                    );
                  },
                  transitionBuilder: (child, animation) {
                    return FadeTransition(
                      opacity: animation,
                      child: SlideTransition(
                        position: Tween<Offset>(
                          begin: const Offset(0, -0.18),
                          end: Offset.zero,
                        ).animate(animation),
                        child: child,
                      ),
                    );
                  },
                  child: _showLyrics
                      ? Row(
                          key: const ValueKey('top-mini-header'),
                          children: [
                            ClipRRect(
                              borderRadius: BorderRadius.circular(8),
                              child: SizedBox(
                                width: 44,
                                height: 44,
                                child: _ArtworkMini(coverBytes: widget.coverBytes),
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 16,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                  if (artist.isNotEmpty)
                                    Text(
                                      artist,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: Colors.white.withValues(alpha: 0.72),
                                        fontSize: 13,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ],
                        )
                      : const SizedBox.shrink(key: ValueKey('top-empty-header')),
                ),
              ),
            ],
          ),
          Expanded(
            child: AnimatedSwitcher(
              duration: const Duration(milliseconds: 180),
              switchInCurve: Curves.easeInOutCubic,
              switchOutCurve: Curves.easeInOutCubic,
              transitionBuilder: (child, animation) {
                return FadeTransition(
                  opacity: animation,
                  child: ScaleTransition(
                    scale: Tween<double>(begin: 0.96, end: 1.0).animate(animation),
                    child: child,
                  ),
                );
              },
              child: _showLyrics
                  ? Padding(
                      key: const ValueKey('lyrics'),
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      child: _LyricsScrollPane(
                        lyrics: widget.lyrics,
                        position: _pos + Duration(milliseconds: widget.lyricsOffsetMs),
                        onSeek: (t) {
                          final adj = t - Duration(milliseconds: widget.lyricsOffsetMs);
                          widget.onSeek(adj.isNegative ? Duration.zero : adj);
                        },
                        fontSize: widget.lyricsFontSize,
                        lineHeight: widget.lyricsLineHeight,
                        letterSpacing: widget.lyricsLetterSpacing,
                        lineSpacing: widget.lyricsLineSpacing,
                        centerAlign: widget.lyricsCenterAlign,
                        isAutoDownloading: widget.lyricsAutoDownloading,
                      ),
                    )
                  : Center(
                      key: const ValueKey('cover'),
                      child: ConstrainedBox(
                        constraints: BoxConstraints(
                          maxWidth: math.min(constraints.maxWidth - 28, 380),
                          maxHeight: constraints.maxHeight * 0.48,
                        ),
                        child: _ArtworkFrame(
                          coverBytes: widget.coverBytes,
                          softBottomFade: false,
                          onLongPress:
                              widget.coverBytes == null ? widget.onPickCover : null,
                        ),
                      ),
                    ),
            ),
          ),
          AnimatedSize(
            duration: const Duration(milliseconds: 160),
            curve: Curves.easeInOutCubic,
            alignment: Alignment.topCenter,
            child: AnimatedSwitcher(
              duration: const Duration(milliseconds: 150),
              switchInCurve: Curves.easeOutCubic,
              switchOutCurve: Curves.easeInCubic,
              transitionBuilder: (child, animation) {
                return FadeTransition(
                  opacity: animation,
                  child: SlideTransition(
                    position: Tween<Offset>(
                      begin: const Offset(0, 0.16),
                      end: Offset.zero,
                    ).animate(animation),
                    child: child,
                  ),
                );
              },
              child: !_showLyrics
                  ? Column(
                      key: const ValueKey('bottom-track-header'),
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _buildTrackHeader(title, artist, centered: false),
                        const SizedBox(height: 12),
                      ],
                    )
                  : const SizedBox.shrink(key: ValueKey('bottom-track-header-hidden')),
            ),
          ),
          _buildSeekBar(),
          const SizedBox(height: 14),
          _buildTransportRow(compact: false),
          const SizedBox(height: 14),
          _buildVolumeRow(),
          const SizedBox(height: 8),
          _buildBottomUtilityBar(centered: true),
        ],
      ),
    );
  }



  void _setState(VoidCallback fn) => setState(fn);
}


