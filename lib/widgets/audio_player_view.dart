import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../services/lyrics_service.dart';
import '../services/playlist_controller.dart';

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
    final localTitle = widget.title.trim();
    if (localTitle.isNotEmpty) return localTitle;
    final lTitle = widget.lyrics?.title?.trim();
    if (lTitle != null && lTitle.isNotEmpty) return lTitle;
    return widget.title;
  }

  String _displayArtist() {
    final lArtist = widget.lyrics?.artist?.trim();
    if (lArtist != null && lArtist.isNotEmpty) return lArtist;
    final a = widget.artist?.trim();
    if (a != null && a.isNotEmpty) return a;
    return '';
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

  Widget _buildTrackHeader(String title, String artist, {required bool centered}) {
    return Column(
      crossAxisAlignment:
          centered ? CrossAxisAlignment.center : CrossAxisAlignment.start,
      children: [
        Text(
          title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: centered ? TextAlign.center : TextAlign.start,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 20,
            fontWeight: FontWeight.w700,
            letterSpacing: -0.2,
          ),
        ),
        if (artist.isNotEmpty) ...[
          const SizedBox(height: 3),
          Text(
            artist,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: centered ? TextAlign.center : TextAlign.start,
            style: TextStyle(
              color: Colors.white.withValues(alpha: 0.72),
              fontSize: 15,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildSeekBar() {
    final totalMs = widget.duration.inMilliseconds.toDouble();
    final currentMs = (_userDraggingSeek ? _dragSeekMs : _pos.inMilliseconds.toDouble())
        .clamp(0.0, totalMs > 0 ? totalMs : 1.0);
    final shownPos = Duration(milliseconds: currentMs.round());
    final remaining = widget.duration > shownPos
        ? widget.duration - shownPos
        : Duration.zero;

    return Column(
      children: [
        SliderTheme(
          data: SliderThemeData(
            trackHeight: 4,
            activeTrackColor: Colors.white.withValues(alpha: 0.92),
            inactiveTrackColor: Colors.white.withValues(alpha: 0.24),
            thumbColor: Colors.white,
            thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
            overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
          ),
          child: Slider(
            value: currentMs,
            min: 0,
            max: totalMs > 0 ? totalMs : 1,
            onChangeStart: (v) {
              setState(() {
                _userDraggingSeek = true;
                _dragSeekMs = v;
              });
            },
            onChanged: (v) {
              setState(() => _dragSeekMs = v);
            },
            onChangeEnd: (v) {
              final target = Duration(milliseconds: v.round());
              setState(() {
                _userDraggingSeek = false;
                _pos = target;
              });
              widget.onSeek(target);
            },
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6),
          child: Row(
            children: [
              Text(
                _fmtDuration(shownPos),
                style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.65),
                  fontSize: 11,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              const Spacer(),
              Text(
                '-${_fmtDuration(remaining)}',
                style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.65),
                  fontSize: 11,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildTransportRow({required bool compact}) {
    final mainSize = compact ? 42.0 : 48.0;
    final skipSize = compact ? 34.0 : 38.0;
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
      children: [
        IconButton(
          onPressed: widget.onCycleMode,
          icon: Icon(
            _loopIcon(),
            color: widget.loopMode == PlayLoopMode.sequential
                ? Colors.white.withValues(alpha: 0.55)
                : Colors.white,
          ),
          iconSize: 22,
          tooltip: PlaylistController.modeLabel(widget.loopMode),
        ),
        IconButton(
          onPressed: widget.canGoPrev ? widget.onPrev : null,
          icon: Icon(
            Icons.fast_rewind_rounded,
            color: widget.canGoPrev
                ? Colors.white
                : Colors.white.withValues(alpha: 0.35),
          ),
          iconSize: skipSize,
        ),
        IconButton(
          onPressed: widget.onTogglePlay,
          icon: Icon(
            widget.isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
            color: Colors.white,
          ),
          iconSize: mainSize,
        ),
        IconButton(
          onPressed: widget.canGoNext ? widget.onNext : null,
          icon: Icon(
            Icons.fast_forward_rounded,
            color: widget.canGoNext
                ? Colors.white
                : Colors.white.withValues(alpha: 0.35),
          ),
          iconSize: skipSize,
        ),
        IconButton(
          onPressed: widget.onOpenPlaylist,
          icon: Icon(
            Icons.queue_music_rounded,
            color: Colors.white.withValues(alpha: 0.85),
          ),
          iconSize: 22,
          tooltip: '播放列表',
        ),
      ],
    );
  }

  Widget _buildVolumeRow() {
    return Row(
      children: [
        Icon(
          Icons.volume_mute_rounded,
          color: Colors.white.withValues(alpha: 0.65),
          size: 18,
        ),
        Expanded(
          child: SliderTheme(
            data: SliderThemeData(
              trackHeight: 4,
              activeTrackColor: Colors.white.withValues(alpha: 0.88),
              inactiveTrackColor: Colors.white.withValues(alpha: 0.24),
              thumbColor: Colors.white,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5),
              overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
            ),
            child: Slider(
              value: widget.volume.clamp(0.0, 1.0),
              min: 0.0,
              max: 1.0,
              onChanged: widget.onVolumeChanged,
            ),
          ),
        ),
        Icon(
          Icons.volume_up_rounded,
          color: Colors.white.withValues(alpha: 0.65),
          size: 18,
        ),
      ],
    );
  }

  Widget _buildBottomUtilityBar({required bool centered}) {
    final lyricsActive = _showLyrics;
    final hasLyrics = widget.lyrics != null && widget.lyrics!.lines.isNotEmpty;

    final toggleBtn = InkWell(
      borderRadius: BorderRadius.circular(20),
      onTap: () {
        final next = !_showLyrics;
        setState(() => _showLyrics = next);
        widget.onToggleLyrics?.call(next);
      },
      onLongPress: widget.onPickLyrics,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          color: lyricsActive
              ? Colors.white.withValues(alpha: 0.92)
              : Colors.white.withValues(alpha: 0.14),
          shape: BoxShape.circle,
        ),
        child: Icon(
          Icons.lyrics_rounded,
          size: 20,
          color: lyricsActive
              ? Colors.black87
              : (hasLyrics
                  ? Colors.white
                  : Colors.white.withValues(alpha: 0.55)),
        ),
      ),
    );

    final pickLyricsBtn = widget.onPickLyrics != null
        ? IconButton(
            onPressed: widget.onPickLyrics,
            icon: const Icon(Icons.subtitles_outlined, color: Colors.white),
            iconSize: 21,
            tooltip: '选择歌词',
          )
        : null;

    final eqBtn = widget.onOpenEqualizer != null
        ? IconButton(
            onPressed: widget.onOpenEqualizer,
            icon: const Icon(Icons.equalizer_rounded, color: Colors.white),
            iconSize: 21,
            tooltip: '均衡器 (EQ)',
          )
        : null;

    final audioInfoBtn = widget.onOpenAudioInfo != null
        ? IconButton(
            onPressed: widget.onOpenAudioInfo,
            icon: const Icon(Icons.graphic_eq_rounded, color: Colors.white),
            iconSize: 21,
            tooltip: '音频链路详情',
          )
        : null;

    final settingsBtn = widget.onOpenSettings != null
        ? IconButton(
            onPressed: widget.onOpenSettings,
            icon: const Icon(Icons.tune_rounded, color: Colors.white),
            iconSize: 21,
            tooltip: '歌词与排版设置',
          )
        : null;

    if (centered) {
      return Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          toggleBtn,
          if (pickLyricsBtn != null) pickLyricsBtn,
          if (eqBtn != null) eqBtn,
          if (audioInfoBtn != null) audioInfoBtn,
          if (settingsBtn != null) settingsBtn,
        ],
      );
    }
    return Row(
      mainAxisAlignment: MainAxisAlignment.end,
      children: [
        toggleBtn,
        if (pickLyricsBtn != null) ...[
          const SizedBox(width: 4),
          pickLyricsBtn,
        ],
        if (eqBtn != null) ...[
          const SizedBox(width: 4),
          eqBtn,
        ],
        if (audioInfoBtn != null) ...[
          const SizedBox(width: 4),
          audioInfoBtn,
        ],
        if (settingsBtn != null) ...[
          const SizedBox(width: 4),
          settingsBtn,
        ],
      ],
    );
  }
}

class _AmbientCoverBackground extends StatelessWidget {
  final Uint8List? coverBytes;

  const _AmbientCoverBackground({required this.coverBytes});

  @override
  Widget build(BuildContext context) {
    final bytes = coverBytes;
    if (bytes == null) {
      return const DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              Color(0xFF1E2235),
              Color(0xFF11131D),
              Color(0xFF0A0B10),
            ],
          ),
        ),
      );
    }
    return Stack(
      fit: StackFit.expand,
      children: [
        RepaintBoundary(
          child: ImageFiltered(
            imageFilter: ImageFilter.blur(sigmaX: 46, sigmaY: 46),
            child: Transform.scale(
              scale: 1.25,
              child: Image.memory(
                bytes,
                fit: BoxFit.cover,
                cacheWidth: 32,
                filterQuality: FilterQuality.low,
                gaplessPlayback: true,
              ),
            ),
          ),
        ),
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                Colors.black.withValues(alpha: 0.25),
                Colors.black.withValues(alpha: 0.42),
                Colors.black.withValues(alpha: 0.62),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _ArtworkFrame extends StatelessWidget {
  final Uint8List? coverBytes;
  final bool softBottomFade;
  final VoidCallback? onLongPress;

  const _ArtworkFrame({
    required this.coverBytes,
    required this.softBottomFade,
    this.onLongPress,
  });

  @override
  Widget build(BuildContext context) {
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final screenWidth = MediaQuery.sizeOf(context).width;
    final coverCacheWidth = (screenWidth * dpr).round().clamp(512, 1080);
    final placeholder = Container(
      color: Colors.white.withValues(alpha: 0.08),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.music_note_rounded, color: Colors.white70, size: 72),
            if (onLongPress != null) ...[
              const SizedBox(height: 10),
              Text(
                '长按选择封面',
                style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.48),
                  fontSize: 12.5,
                ),
              ),
            ],
          ],
        ),
      ),
    );
    final child = coverBytes != null
        ? Image.memory(
            coverBytes!,
            fit: BoxFit.cover,
            cacheWidth: coverCacheWidth,
            gaplessPlayback: true,
          )
        : (onLongPress != null
            ? GestureDetector(
                behavior: HitTestBehavior.opaque,
                onLongPress: onLongPress,
                child: placeholder,
              )
            : placeholder);

    final rounded = ClipRRect(
      borderRadius: BorderRadius.circular(18),
      child: AspectRatio(aspectRatio: 1, child: child),
    );

    if (softBottomFade) {
      return ShaderMask(
        shaderCallback: (rect) => const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Colors.white, Colors.white, Colors.transparent],
          stops: [0.0, 0.72, 1.0],
        ).createShader(rect),
        blendMode: BlendMode.dstIn,
        child: rounded,
      );
    }

    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(18),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.45),
            blurRadius: 36,
            offset: const Offset(0, 18),
          ),
        ],
      ),
      child: rounded,
    );
  }
}

class _ArtworkMini extends StatelessWidget {
  final Uint8List? coverBytes;

  const _ArtworkMini({required this.coverBytes});

  @override
  Widget build(BuildContext context) {
    if (coverBytes == null) {
      return Container(
        color: Colors.white.withValues(alpha: 0.12),
        child: const Icon(Icons.music_note_rounded, color: Colors.white70, size: 22),
      );
    }
    return Image.memory(coverBytes!, fit: BoxFit.cover, cacheWidth: 128, gaplessPlayback: true);
  }
}

class _LyricsScrollPane extends StatefulWidget {
  final LyricsDocument? lyrics;
  final Duration position;
  final ValueChanged<Duration> onSeek;
  final double fontSize;
  final double lineHeight;
  final double letterSpacing;
  final double lineSpacing;
  final bool centerAlign;
  final bool isAutoDownloading;

  const _LyricsScrollPane({
    required this.lyrics,
    required this.position,
    required this.onSeek,
    required this.fontSize,
    required this.lineHeight,
    required this.letterSpacing,
    required this.lineSpacing,
    required this.centerAlign,
    this.isAutoDownloading = false,
  });

  @override
  State<_LyricsScrollPane> createState() => _LyricsScrollPaneState();
}

class _LyricsScrollPaneState extends State<_LyricsScrollPane> {
  final ScrollController _scrollController = ScrollController();
  final Map<int, GlobalKey> _lineKeys = {};
  int _lastActiveIndex = -1;
  bool _userScrolling = false;
  Timer? _resumeTimer;

  GlobalKey _keyFor(int index) =>
      _lineKeys.putIfAbsent(index, () => GlobalKey());

  @override
  void initState() {
    super.initState();
    final active = widget.lyrics?.activeLineIndexAt(widget.position) ?? -1;
    if (active >= 0) {
      _lastActiveIndex = active;
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _scrollToLine(active, animated: false),
      );
    }
  }

  @override
  void didUpdateWidget(covariant _LyricsScrollPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.lyrics != widget.lyrics) {
      _lineKeys.clear();
      _userScrolling = false;
      _resumeTimer?.cancel();
      final active = widget.lyrics?.activeLineIndexAt(widget.position) ?? -1;
      _lastActiveIndex = active;
      if (active >= 0) {
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => _scrollToLine(active, animated: false),
        );
      } else if (_scrollController.hasClients) {
        _scrollController.jumpTo(0);
      }
      return;
    }
    final active = widget.lyrics?.activeLineIndexAt(widget.position) ?? -1;
    if (active != _lastActiveIndex && active >= 0) {
      _lastActiveIndex = active;
      if (!_userScrolling) {
        WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToLine(active));
      }
    }
  }

  void _scrollToLine(
    int index, {
    bool animated = true,
    int attempts = 0,
  }) {
    if (!mounted || !_scrollController.hasClients) return;
    final doc = widget.lyrics;
    if (doc == null || index < 0 || index >= doc.lines.length) return;

    final ctx = _lineKeys[index]?.currentContext;
    if (ctx != null) {
      Scrollable.ensureVisible(
        ctx,
        alignment: 0.28,
        duration: animated ? const Duration(milliseconds: 360) : Duration.zero,
        curve: Curves.easeOutCubic,
      );
      return;
    }

    // 目标歌词行尚未被 ListView.builder 挂载到视口时，先按比例估算偏移 jumpTo 促使其挂载，
    // 再于下一帧通过 ensureVisible 精确对齐到视口目标位置。
    if (attempts >= 3) return;
    final pos = _scrollController.position;
    if (pos.maxScrollExtent <= 0) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _scrollToLine(index, animated: animated, attempts: attempts + 1),
      );
      return;
    }
    final total = doc.lines.length;
    final ratio = total <= 1 ? 0.0 : index / (total - 1);
    final viewportOffset = pos.viewportDimension * 0.28;
    final approxItemOffset = pos.maxScrollExtent * ratio;
    final target = (approxItemOffset - (attempts == 0 ? 0.0 : viewportOffset * 0.2))
        .clamp(0.0, pos.maxScrollExtent);
    _scrollController.jumpTo(target);
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _scrollToLine(index, animated: animated, attempts: attempts + 1),
    );
  }

  @override
  void dispose() {
    _resumeTimer?.cancel();
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final doc = widget.lyrics;
    if (doc == null || doc.lines.isEmpty) {
      if (widget.isAutoDownloading) {
        return Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(
                  strokeWidth: 2.2,
                  color: Colors.white70,
                ),
              ),
              const SizedBox(height: 12),
              Text(
                '正在后台搜索并下载歌词…',
                style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.65),
                  fontSize: 15,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          ),
        );
      }
      return Center(
        child: Text(
          '暂无歌词',
          style: TextStyle(
            color: Colors.white.withValues(alpha: 0.45),
            fontSize: 18,
            fontWeight: FontWeight.w500,
          ),
        ),
      );
    }

    final isSynced = doc.isSynced;
    final activeIdx = isSynced ? doc.activeLineIndexAt(widget.position) : -1;
    final baseFontSize = widget.fontSize;

    return NotificationListener<UserScrollNotification>(
      onNotification: (n) {
        if (!isSynced) return false;
        if (n.direction != ScrollDirection.idle) {
          _userScrolling = true;
          _resumeTimer?.cancel();
        } else {
          _resumeTimer?.cancel();
          _resumeTimer = Timer(const Duration(seconds: 3), () {
            if (!mounted) return;
            _userScrolling = false;
            if (_lastActiveIndex >= 0) {
              _scrollToLine(_lastActiveIndex);
            }
          });
        }
        return false;
      },
      child: ShaderMask(
        shaderCallback: (rect) => const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            Colors.transparent,
            Colors.white,
            Colors.white,
            Colors.transparent,
          ],
          stops: [0.0, 0.1, 0.85, 1.0],
        ).createShader(rect),
        blendMode: BlendMode.dstIn,
        child: ListView.builder(
          controller: _scrollController,
          padding: const EdgeInsets.symmetric(vertical: 84, horizontal: 6),
          itemCount: isSynced ? doc.lines.length : doc.lines.length + 1,
          itemBuilder: (context, rawIndex) {
            if (!isSynced && rawIndex == 0) {
              return Padding(
                padding: const EdgeInsets.only(bottom: 16),
                child: Align(
                  alignment: widget.centerAlign
                      ? Alignment.center
                      : Alignment.centerLeft,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.10),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Text(
                      '纯文本歌词（无时间轴 · 可自由滚动）',
                      style: TextStyle(
                        color: Colors.white.withValues(alpha: 0.62),
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ),
              );
            }
            final index = isSynced ? rawIndex : rawIndex - 1;
            final line = doc.lines[index];
            final isActive = isSynced && index == activeIdx;
            final distance = activeIdx < 0 ? index : (index - activeIdx).abs();
            final double opacity = !isSynced
                ? 0.88
                : isActive
                    ? 1.0
                    : distance == 1
                        ? 0.46
                        : distance == 2
                            ? 0.30
                            : 0.18;
            final double scale = (!isSynced || isActive) ? 1.0 : 0.96;

            return GestureDetector(
              key: _keyFor(index),
              behavior: HitTestBehavior.opaque,
              onTap: isSynced
                  ? () {
                      _userScrolling = false;
                      _resumeTimer?.cancel();
                      widget.onSeek(line.time);
                    }
                  : null,
              child: Padding(
                padding: EdgeInsets.symmetric(vertical: widget.lineSpacing),
                child: AnimatedScale(
                  scale: scale,
                  alignment: widget.centerAlign ? Alignment.center : Alignment.centerLeft,
                  duration: const Duration(milliseconds: 240),
                  curve: Curves.easeOutCubic,
                  child: AnimatedOpacity(
                    opacity: opacity,
                    duration: const Duration(milliseconds: 220),
                    child: _buildLineText(
                      line: line,
                      isActive: isActive,
                      fontSize: baseFontSize,
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _buildLineText({
    required LyricLine line,
    required bool isActive,
    required double fontSize,
  }) {
    if (line.text.isEmpty) {
      return const SizedBox(height: 18);
    }

    if (isActive && line.hasWordTiming) {
      return RichText(
        textAlign: widget.centerAlign ? TextAlign.center : TextAlign.start,
        text: TextSpan(
          style: TextStyle(
            fontSize: fontSize,
            fontWeight: FontWeight.w700,
            height: widget.lineHeight,
            letterSpacing: widget.letterSpacing,
          ),
          children: line.words.map((w) {
            final reached = widget.position >= w.start;
            return TextSpan(
              text: w.text,
              style: TextStyle(
                color: reached
                    ? Colors.white
                    : Colors.white.withValues(alpha: 0.42),
              ),
            );
          }).toList(),
        ),
      );
    }

    return Text(
      line.text,
      textAlign: widget.centerAlign ? TextAlign.center : TextAlign.start,
      style: TextStyle(
        color: Colors.white,
        fontSize: fontSize,
        fontWeight: isActive ? FontWeight.w700 : FontWeight.w600,
        height: widget.lineHeight,
        letterSpacing: widget.letterSpacing,
      ),
    );
  }
}
