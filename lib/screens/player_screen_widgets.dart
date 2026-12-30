part of 'player_screen.dart';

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

extension _PlayerScreenWidgets on _PlayerScreenState {
  Widget _buildControlsOverlay(BuildContext context, Size size) {
    return SafeArea(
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
                      _setState(() => _showStats = !_showStats);
                      if (_showStats) _refreshStats();
                      _resetHideTimer();
                    },
                  ),
                  IconButton(
                    icon: Icon(
                      Icons.av_timer_rounded,
                      color: _subtitleDelaySec.abs() > 0.01
                          ? const Color(0xFF4F8EF7)
                          : Colors.white,
                    ),
                    tooltip: context.l10n.subtitleDelayTitle,
                    onPressed: _openSubtitleDelaySheet,
                  ),
                  IconButton(
                    icon: const Icon(Icons.subtitles_outlined,
                        color: Colors.white),
                    tooltip: context.l10n.tracksAndSubtitles,
                    onPressed: _showTracksSheet,
                  ),
                  IconButton(
                    icon: const Icon(Icons.picture_in_picture_alt_rounded,
                        color: Colors.white),
                    tooltip: '画中画',
                    onPressed: _enterPipMode,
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
                    _setState(() => _locked = !_locked);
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
                            _setState(() {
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
                            _setState(() {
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
                            _setState(() {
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
    );
  }
}
