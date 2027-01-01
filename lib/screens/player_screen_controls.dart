part of 'player_screen.dart';

extension _PlayerScreenControls on _PlayerScreenState {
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
    _setState(() => _gestureHint = msg);
    Future.delayed(const Duration(milliseconds: 700), () {
      if (mounted && !_isDraggingSeek && !_isLongPress2x) {
        _setState(() => _gestureHint = null);
      }
    });
  }

  Future<void> _restoreBrightness() async {
    if (!_brightnessModified) return;
    _brightnessModified = false;
    try {
      await ScreenBrightness().resetApplicationScreenBrightness();
    } catch (e) {
      AppLogger.instance.log('PLAYER', '捕获异常(L440): $e');
    }
  }

  Future<void> _initBrightness() async {
    try {
      _brightness = await ScreenBrightness().application;
    } catch (e) {
      AppLogger.instance.log('PLAYER', '捕获异常(L446): $e');
    }
    try {
      VolumeController.instance.showSystemUI = false;
      _systemVolume = await VolumeController.instance.getVolume();
    } catch (e) {
      AppLogger.instance.log('PLAYER', '捕获异常(L450): $e');
    }
  }

  Future<void> _applySubtitleAppearance({bool? isLandscape}) async {
    final landscape = isLandscape ?? _isLandscape;
    final props = _playbackSettings.buildMpvSubtitleProps(isLandscape: landscape);
    try {
      await _player.setProperties(props);
      AppLogger.instance.log(
        'PLAYER',
        '应用字幕设置 (${landscape ? "横屏" : "竖屏"}): $props',
      );
    } catch (e) {
      AppLogger.instance.log('PLAYER', '应用字幕设置失败: $e');
    }
  }

  Future<void> _applyNightAudioMode(NightAudioMode mode) async {
    final af = PlaybackSettings.afWithScaletempo(mode);
    try {
      await _player.setProperty('af', af);
      AppLogger.instance.log(
        'PLAYER',
        '应用夜间音频模式: ${mode.name} (af=${af.isEmpty ? "empty" : af})',
      );
    } catch (e) {
      AppLogger.instance.log('PLAYER', '应用夜间音频模式失败: $e');
    }
  }

  Future<void> _applySubtitleDelay(double delaySec, {bool persist = true}) async {
    final rounded = (delaySec * 10).round() / 10.0;
    if (mounted) {
      _setState(() => _subtitleDelaySec = rounded);
    } else {
      _subtitleDelaySec = rounded;
    }
    try {
      await _player.setProperty('sub-delay', rounded.toStringAsFixed(3));
      AppLogger.instance.log(
        'PLAYER',
        '设置字幕时间轴偏移: ${_currentItem.name} -> ${rounded.toStringAsFixed(1)}s',
      );
    } catch (e) {
      AppLogger.instance.log('PLAYER', '设置字幕时间轴偏移失败: $e');
    }
    if (persist) {
      unawaited(
        AppDatabase.instance.setKv(
          'sub_delay_${_currentItem.cacheKey}',
          rounded.toStringAsFixed(1),
        ),
      );
    }
  }

  Future<void> _restoreSubtitleDelay(BrowserItem item) async {
    double delay = 0.0;
    try {
      final raw = await AppDatabase.instance.getKv('sub_delay_${item.cacheKey}');
      if (raw != null && raw.isNotEmpty) {
        delay = double.tryParse(raw) ?? 0.0;
      }
    } catch (e) {
      AppLogger.instance.log('PLAYER', '捕获异常(L537): $e');
    }
    await _applySubtitleDelay(delay, persist: false);
  }

  Future<void> _enterPipMode() async {
    _hideTimer?.cancel();
    _setState(() => _showControls = false);
    final w = _player.state.width ?? 16;
    final h = _player.state.height ?? 9;
    try {
      final ok = await _PlayerScreenState._pipChannel.invokeMethod<bool>(
        'enterPip',
        {'width': w > 0 ? w : 16, 'height': h > 0 ? h : 9},
      );
      AppLogger.instance.log('PLAYER', '请求进入画中画模式: ok=$ok (${w}x$h)');
      if (ok != true && mounted) {
        _setState(() => _showControls = true);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('当前设备或状态不支持画中画')),
        );
      }
    } catch (e) {
      AppLogger.instance.log('PLAYER', '进入画中画失败: $e');
      if (mounted) _setState(() => _showControls = true);
    }
  }

  void _openSubtitleDelaySheet() {
    _hideTimer?.cancel();
    SubtitleDelaySheet.show(
      context,
      initialDelaySec: _subtitleDelaySec,
      onChanged: (sec) => unawaited(_applySubtitleDelay(sec)),
    ).whenComplete(() {
      if (mounted && _showControls) _resetHideTimer();
    });
  }

  void _showEpisodePickerSheet() {
    _hideTimer?.cancel();
    EpisodePickerSheet.show(
      context,
      playlist: widget.playlist,
      currentIndex: _currentIndex,
    ).then((picked) {
      if (picked != null && mounted) {
        unawaited(_playIndex(picked));
      }
    }).whenComplete(() {
      if (mounted && _showControls) _resetHideTimer();
    });
  }

  void _resetHideTimer() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 4), () {
      if (mounted && _isPlaying) {
        _setState(() => _showControls = false);
      }
    });
  }

  void _toggleControls() {
    _setState(() {
      _showControls = !_showControls;
    });
    if (_showControls && !_isInPipMode) {
      _resetHideTimer();
    } else {
      _hideTimer?.cancel();
    }
  }

  Future<void> _toggleOrientation() async {
    _isLandscape = !_isLandscape;
    unawaited(AppDatabase.instance.setKv('player_landscape_v1', _isLandscape.toString()));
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
    final subScale = _isLandscape
        ? _playbackSettings.subtitleScaleLandscape
        : _playbackSettings.subtitleScalePortrait;
    unawaited(_player.setProperty('sub-scale', subScale.toStringAsFixed(2)));
    AppLogger.instance.log(
      'PLAYER',
      '切换屏幕方向: ${_isLandscape ? "横屏" : "竖屏"} (sub-scale=${subScale.toStringAsFixed(2)})',
    );
    _resetHideTimer();
  }

  String _boxFitLabel(BoxFit fit) {
    switch (fit) {
      case BoxFit.contain:
        return '适应';
      case BoxFit.cover:
        return '裁剪铺满';
      case BoxFit.fill:
        return '拉伸填满';
      case BoxFit.none:
        return '100% 原始像素';
      default:
        return '适应';
    }
  }

  void _applyBoxFitProps(BoxFit fit) {
    if (fit == BoxFit.contain) {
      unawaited(_player.setProperty('video-unscaled', 'no'));
      unawaited(_player.setProperty('keepaspect', 'yes'));
      unawaited(_player.setProperty('panscan', '0.0'));
    } else if (fit == BoxFit.cover) {
      unawaited(_player.setProperty('video-unscaled', 'no'));
      unawaited(_player.setProperty('keepaspect', 'yes'));
      unawaited(_player.setProperty('panscan', '1.0'));
    } else if (fit == BoxFit.fill) {
      unawaited(_player.setProperty('video-unscaled', 'no'));
      unawaited(_player.setProperty('keepaspect', 'no'));
      unawaited(_player.setProperty('panscan', '0.0'));
    } else {
      unawaited(_player.setProperty('keepaspect', 'yes'));
      unawaited(_player.setProperty('panscan', '0.0'));
      unawaited(_player.setProperty('video-unscaled', 'yes'));
    }
  }

  void _cycleBoxFit() {
    _setState(() {
      if (_boxFit == BoxFit.contain) {
        _boxFit = BoxFit.cover;
      } else if (_boxFit == BoxFit.cover) {
        _boxFit = BoxFit.fill;
      } else if (_boxFit == BoxFit.fill) {
        _boxFit = BoxFit.none;
      } else {
        _boxFit = BoxFit.contain;
      }
    });
    _applyBoxFitProps(_boxFit);
    _showHintTemporarily(_boxFitLabel(_boxFit));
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

    try {
      // Immediately send setRate first to eliminate latency/hitch when long-pressing
      // into 1.5x/2.0x. Only send decoder skipframe/framedrop properties when they
      // actually change, avoiding redundant synchronous JNI/workerExecutor stalls.
      await _player.setRate(rate);
      if (skipFrame != _lastSkipFrame) {
        _lastSkipFrame = skipFrame;
        await _player.setProperty('vd-lavc-skipframe', skipFrame);
      }
      if (frameDrop != _lastFrameDrop) {
        _lastFrameDrop = frameDrop;
        await _player.setProperty('framedrop', frameDrop);
      }

      // 从高倍速（如 8x 开启非关键帧跳过）或低倍速切回 1x 时，
      // 冲刷解码器/音频输出缓冲并重置 A/V 时钟同步，防止残留高倍速队列导致无法恢复 1x。
      String actualStr = rate.toString();
      if (needPipelineFlush && mounted) {
        final wasPlaying = _isPlaying;
        final curPos = _player.state.position;
        if (wasPlaying) {
          await _player.pause();
        }
        _lastSkipFrame = 'default';
        _lastFrameDrop = 'vo';
        await _player.setProperty('vd-lavc-skipframe', 'default');
        await _player.setProperty('framedrop', 'vo');
        await _player.setRate(1.0);
        if (curPos > Duration.zero) {
          await _player.seek(curPos);
        }
        if (wasPlaying && mounted) {
          await _player.play();
        }
        actualStr = await _player.getProperty('speed');
        final actual = double.tryParse(actualStr.trim());
        if (actual == null || (actual - rate).abs() > 0.02) {
          await _player.setRate(rate);
        }
      }

      AppLogger.instance.log(
        'PLAYER',
        '设置倍速 ${formatPlaybackSpeed(rate)} (prev=${formatPlaybackSpeed(prevRate)}, actual=$actualStr, flush=$needPipelineFlush) -> 跳帧策略: $skipFrame ($frameDrop)',
      );
    } catch (e) {
      await _player.setRate(rate);
      AppLogger.instance.log('PLAYER', '设置倍速异常回退 setRate($rate): $e');
    }
  }

  Future<void> _toggleHardwareDecode() async {
    _resetHideTimer();
    final next = !_useHardwareDecode;
    final targetHwdec = next ? _kHwdecZeroCopyOrder : 'no';
    _setState(() => _useHardwareDecode = next);
    await AppDatabase.instance.setKv('player_hwdec_v1', next.toString());

    String actualHwdec = '-';
    try {
      await _player.setProperty('hwdec', targetHwdec);
      await Future.delayed(const Duration(milliseconds: 200));
      actualHwdec = await _player.getProperty('hwdec-current');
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
                serverId: item.requireServerId(),
                smbPath: item.path,
                size: item.size,
                isWebDav: item.sourceType == MediaSourceType.webdav,
              );
        AppLogger.instance.log(
          'PLAYER',
          '解码器未热切换(hwdec-current=$actualHwdec)，从 ${resumePos.inMilliseconds}ms 重载以应用 $targetHwdec',
        );
        await _player.open(MpvMedia(uri, start: resumePos));
        await _applyPlaybackRate(_speed);
        await Future.delayed(const Duration(milliseconds: 350));
        actualHwdec = await _player.getProperty('hwdec-current');
      }
    } catch (e) {
      AppLogger.instance.log('PLAYER', '捕获异常(L1056): $e');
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
        _setState(() {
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
            serverId: sub.requireServerId(),
            smbPath: sub.path,
            size: sub.size,
            isWebDav: sub.sourceType == MediaSourceType.webdav,
          );
    final langTag = sub.extractSubtitleTag(_currentItem.name);
    await _player.setSubtitleTrack(
      SubtitleTrack.uri(uri, title: sub.name, language: langTag),
    );
    if (mounted) {
      _setState(() {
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
        _setState(() => _statsSnapshot = snap);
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
        _setState(() => _seekPreviewBytes = bytes);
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
}
