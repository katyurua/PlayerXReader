part of 'audio_player_view.dart';

extension _AudioPlayerViewControls on _AudioPlayerViewState {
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
              _setState(() {
                _userDraggingSeek = true;
                _dragSeekMs = v;
              });
            },
            onChanged: (v) {
              _setState(() => _dragSeekMs = v);
            },
            onChangeEnd: (v) {
              final target = Duration(milliseconds: v.round());
              _setState(() {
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
        _setState(() => _showLyrics = next);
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
