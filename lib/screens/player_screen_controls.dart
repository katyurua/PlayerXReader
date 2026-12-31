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

  Future<void> _applySubtitleDelay(double delaySec, {bool persist = true}) async {
    final rounded = (delaySec * 10).round() / 10.0;
    if (mounted) {
      _setState(() => _subtitleDelaySec = rounded);
    } else {
      _subtitleDelaySec = rounded;
    }
    try {
      await (_player.platform as NativePlayer)
          .setProperty('sub-delay', rounded.toStringAsFixed(3));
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
    _setState(() {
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
    _setState(() => _useHardwareDecode = next);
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
                  serverId: item.requireServerId(),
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
      } catch (e) {
        AppLogger.instance.log('PLAYER', '捕获异常(L1056): $e');
      }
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


  /// 为指定夜间模式返回按优先级排列的候选 lavfi 滤镜列表。
  /// 实机日志证实 media_kit libmpv-android-video-build v1.1.7 未编入 acompressor，
  /// 因此依次尝试 dynaudnorm -> compand -> speechnorm -> alimiter。
  List<String> _nightAudioFilterCandidates(NightAudioMode mode) {
    switch (mode) {
      case NightAudioMode.mild:
        return const [
          '@nightmode:lavfi=[dynaudnorm=f=200:g=15:p=0.9:m=6.0:s=12]',
          '@nightmode:lavfi=[compand=attacks=0.02:decays=0.25:points=-80/-80|-30/-18|-10/-10|0/-3]',
          '@nightmode:lavfi=[speechnorm=p=0.9:e=4.0:c=2.0]',
        ];
      case NightAudioMode.strong:
        return const [
          '@nightmode:lavfi=[dynaudnorm=f=150:g=11:p=0.9:m=12.0:s=6]',
          '@nightmode:lavfi=[compand=attacks=0.01:decays=0.2:points=-80/-80|-40/-18|-15/-12|0/-6]',
          '@nightmode:lavfi=[speechnorm=p=0.9:e=12.0:c=4.0]',
        ];
      case NightAudioMode.test:
        return const [
          '@nightmode:lavfi=[dynaudnorm=f=75:g=5:p=0.95:m=30.0:s=0]',
          '@nightmode:lavfi=[compand=attacks=0.005:decays=0.08:points=-90/-90|-60/-12|-20/-10|0/-10]',
          '@nightmode:lavfi=[speechnorm=p=0.95:e=30.0:c=8.0]',
          '@nightmode:lavfi=[volume=volume=0.25]',
        ];
      case NightAudioMode.off:
        return const [];
    }
  }

  /// 按括号层级安全拆分 mpv `af` 滤镜链，移除旧的 `@nightmode` 项而不影响其它滤镜。
  String _stripNightModeFilter(String currentAf) {
    if (currentAf.trim().isEmpty) return '';
    final parts = <String>[];
    final buf = StringBuffer();
    var bracketDepth = 0;
    for (var i = 0; i < currentAf.length; i++) {
      final ch = currentAf[i];
      if (ch == '[') {
        bracketDepth++;
      } else if (ch == ']' && bracketDepth > 0) {
        bracketDepth--;
      }
      if (ch == ',' && bracketDepth == 0) {
        final item = buf.toString().trim();
        if (item.isNotEmpty && !item.startsWith('@nightmode:')) {
          parts.add(item);
        }
        buf.clear();
      } else {
        buf.write(ch);
      }
    }
    final tail = buf.toString().trim();
    if (tail.isNotEmpty && !tail.startsWith('@nightmode:')) {
      parts.add(tail);
    }
    return parts.join(',');
  }

  /// 实时应用或关闭夜间声音模式（动态范围压缩），失败时仅记录日志不中断播放。
  Future<void> _applyNightAudioMode(
    NightAudioMode mode, {
    bool persist = false,
  }) async {
    if (!_currentItem.isVideo) return;
    if (persist) {
      _playbackSettings = _playbackSettings.copyWith(nightAudioMode: mode);
      if (mounted) _setState(() {});
      unawaited(_playbackSettings.save());
    }
    if (_player.platform is! NativePlayer) {
      AppLogger.instance.log('PLAYER', '夜间声音模式跳过: 非 NativePlayer 平台 (mode=${mode.name})');
      return;
    }
    final native = _player.platform as NativePlayer;
    try {
      final prevAf = (await native.getProperty('af')).trim();
      final baseAf = _stripNightModeFilter(prevAf);
      final candidates = _nightAudioFilterCandidates(mode);
      if (candidates.isEmpty) {
        if (prevAf == baseAf) {
          AppLogger.instance.log(
            'PLAYER',
            '夜间声音模式无需变更: mode=${mode.name}, af="$baseAf"',
          );
          return;
        }
        await native.command(['af', 'set', baseAf]);
        final actualAf = (await native.getProperty('af')).trim();
        final ao = (await native.getProperty('current-ao')).trim();
        final aid = (await native.getProperty('aid')).trim();
        AppLogger.instance.log(
          'PLAYER',
          '夜间声音模式已关闭: prevAf="$prevAf", actualAf="$actualAf", ao=$ao, aid=$aid',
        );
        return;
      }

      var applied = false;
      for (final nightFilter in candidates) {
        final nextAf = [
          if (baseAf.isNotEmpty) baseAf,
          nightFilter,
        ].join(',');
        await native.command(['af', 'set', nextAf]);
        final actualAf = (await native.getProperty('af')).trim();
        final ao = (await native.getProperty('current-ao')).trim();
        final aid = (await native.getProperty('aid')).trim();
        final mute = (await native.getProperty('mute')).trim();
        final vol = (await native.getProperty('volume')).trim();
        final ok = actualAf.toLowerCase().contains('nightmode');
        AppLogger.instance.log(
          'PLAYER',
          '夜间声音模式尝试: mode=${mode.name}, ok=$ok, targetAf="$nightFilter", actualAf="$actualAf", ao=$ao, aid=$aid, mute=$mute, vol=$vol',
        );
        if (ok) {
          applied = true;
          break;
        }
      }
      if (!applied) {
        AppLogger.instance.log(
          'PLAYER',
          '夜间声音模式所有候选 lavfi 滤镜均不可用: mode=${mode.name}',
        );
      }
    } catch (e) {
      AppLogger.instance.log(
        'PLAYER',
        '夜间声音模式应用失败(已回退不中断播放): mode=${mode.name}, err=$e',
      );
    }
  }


  /// 起播音频管线（ao/aid）就绪后再挂载夜间声音模式滤镜。
  /// 实机日志证实：在 open() 前设置 lavfi=[acompressor=...] 会导致 libmpv 把 aid 置为 no 且 ao 为空；
  /// 在 ao=opensles、aid=1 就绪后动态挂载则工作正常。
  Future<void> _verifyNightAudioOrFallback(
    NativePlayer np, {
    required String itemName,
  }) async {
    var ao = (await np.getProperty('current-ao')).trim();
    var aid = (await np.getProperty('aid')).trim();
    var mute = (await np.getProperty('mute')).trim();
    var vol = (await np.getProperty('volume')).trim();
    var af = (await np.getProperty('af')).trim();
    final realTracks = _player.state.tracks.audio
        .where((a) => a.id != 'auto' && a.id != 'no')
        .toList();

    AppLogger.instance.log(
      'PLAYER',
      '起播音频状态: $itemName -> ao=$ao, aid=$aid, realAudioTracks=${realTracks.length}, mute=$mute, vol=$vol, af="$af"',
    );

    if (!_currentItem.isVideo ||
        _playbackSettings.nightAudioMode == NightAudioMode.off) {
      return;
    }

    // 最多等待 ~600ms 确认 ao 与有效 aid 已完全启动（如 opensles + aid=1）
    for (var attempt = 0; attempt < 6; attempt++) {
      if (ao.isNotEmpty && aid != 'no' && aid != 'auto' && aid.isNotEmpty) {
        break;
      }
      await Future.delayed(const Duration(milliseconds: 100));
      if (!mounted || _currentItem.name != itemName) return;
      ao = (await np.getProperty('current-ao')).trim();
      aid = (await np.getProperty('aid')).trim();
    }

    if (ao.isEmpty || aid == 'no') {
      AppLogger.instance.log(
        'PLAYER',
        '夜间声音模式延迟挂载跳过: 音频输出尚未就绪 (ao=$ao, aid=$aid)',
      );
      return;
    }

    await _applyNightAudioMode(_playbackSettings.nightAudioMode);

    // 挂载后复检一次：若 mpv 意外把 aid 置为 no，立即清除 @nightmode 并显式恢复音轨对象
    await Future.delayed(const Duration(milliseconds: 120));
    if (!mounted || _currentItem.name != itemName) return;
    final afterAid = (await np.getProperty('aid')).trim();
    final afterAo = (await np.getProperty('current-ao')).trim();
    final afterAf = (await np.getProperty('af')).trim();
    if (afterAid == 'no' && realTracks.isNotEmpty) {
      final cleanAf = _stripNightModeFilter(afterAf);
      AppLogger.instance.log(
        'PLAYER',
        '延迟挂载夜间声音模式后 aid=no，移除 @nightmode 并显式重选音轨 id=${realTracks.first.id}',
      );
      try {
        await np.setProperty('af', cleanAf);
        await _player.setAudioTrack(realTracks.first);
        await Future.delayed(const Duration(milliseconds: 120));
        final rAo = (await np.getProperty('current-ao')).trim();
        final rAid = (await np.getProperty('aid')).trim();
        final rAf = (await np.getProperty('af')).trim();
        AppLogger.instance.log(
          'PLAYER',
          '夜间声音模式回退完成: $itemName -> ao=$rAo, aid=$rAid, af="$rAf"',
        );
      } catch (e) {
        AppLogger.instance.log('PLAYER', '夜间声音模式回退异常: $e');
      }
    } else {
      AppLogger.instance.log(
        'PLAYER',
        '夜间声音模式延迟挂载复检正常: $itemName -> ao=$afterAo, aid=$afterAid, af="$afterAf"',
      );
    }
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
      nightAudioMode: _playbackSettings.nightAudioMode,
      onNightAudioModeChanged: item.isVideo
          ? (mode) => _applyNightAudioMode(mode, persist: true)
          : null,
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
        nightAudioMode: _playbackSettings.nightAudioMode,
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
