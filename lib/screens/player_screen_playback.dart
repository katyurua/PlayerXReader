part of 'player_screen.dart';

extension _PlayerScreenPlayback on _PlayerScreenState {
  void _bindBackgroundCommands() {
    BackgroundPlaybackService.instance.setCommandHandler((cmd) {
      AppLogger.instance.log('BG', '收到通知栏控制指令: $cmd');
      if (!mounted || _isExiting) return;
      if (cmd.startsWith('seek:')) {
        final posMs = int.tryParse(cmd.substring(5));
        if (posMs != null) {
          final target = Duration(milliseconds: posMs);
          if (mounted) _setState(() => _position = target);
          _player.seek(target);
          _syncBackgroundNotification(progressOnly: true);
        }
        return;
      }
      switch (cmd) {
        case 'playPause':
          _player.playOrPause();
          break;
        case 'play':
          _player.play();
          break;
        case 'pause':
          _player.pause();
          break;
        case 'next':
          _playNext();
          break;
        case 'previous':
          _playPrevious();
          break;
        case 'stop':
          _player.pause();
          BackgroundPlaybackService.instance.stop();
          break;
      }
    }, owner: this);
  }

  void _syncBackgroundNotification({
    bool includeArtwork = true,
    bool progressOnly = false,
  }) {
    if (_isExiting || !_bgPlaybackEnabled) return;
    if (!_isPlaying && !_isInBackground) return;
    _lastBgProgressSync = DateTime.now();
    if (progressOnly) {
      BackgroundPlaybackService.instance.updateProgress(
        isPlaying: _isPlaying,
        positionMs: _position.inMilliseconds,
        durationMs: _duration.inMilliseconds,
      );
      return;
    }
    final item = _currentItem;
    BackgroundPlaybackService.instance.startOrUpdate(
      title: item.name,
      subtitle: item.isAudio
          ? (_isPlaying ? '正在后台播放音频' : '音频已暂停')
          : (_isPlaying ? '正在后台播放视频' : '视频已暂停'),
      isPlaying: _isPlaying,
      positionMs: _position.inMilliseconds,
      durationMs: _duration.inMilliseconds,
      includeArtwork: includeArtwork,
    );
  }

  Future<void> _playNext({bool fromCompletion = false}) async {
    final target = _playlistCtrl.resolveNextIndex(fromCompletion: fromCompletion);
    if (target == null) return;
    if (target == -1) {
      await _player.seek(Duration.zero);
      await _player.play();
      _syncBackgroundNotification(progressOnly: true);
      return;
    }
    await _playIndex(target);
  }

  Future<void> _playPrevious() async {
    final target = _playlistCtrl.resolvePrevIndex();
    if (target == null) return;
    if (target == -1) {
      await _player.seek(Duration.zero);
      await _player.play();
      return;
    }
    await _playIndex(target);
  }

  void _cycleLoopMode() {
    final next = _playlistCtrl.cycleMode();
    _setState(() {});
    unawaited(AppDatabase.instance.setKv('player_loop_mode_v1', next.name));
    _showHintTemporarily(PlaylistController.modeLabel(next));
    _resetHideTimer();
  }

  IconData _loopModeIcon(PlayLoopMode mode) {
    switch (mode) {
      case PlayLoopMode.listLoop:
        return Icons.repeat_rounded;
      case PlayLoopMode.singleLoop:
        return Icons.repeat_one_rounded;
      case PlayLoopMode.sequential:
        return Icons.playlist_play_rounded;
      case PlayLoopMode.shuffle:
        return Icons.shuffle_rounded;
    }
  }

  Future<void> _initAndOpen() async {
    if (MiniAudioPlayerService.instance.hasActiveSession) {
      await MiniAudioPlayerService.instance.stopAndDispose();
    }
    if (_isExiting || !mounted) return;
    ThumbnailService.instance.setPlaybackPaused(true);
    final initLoads = await Future.wait<dynamic>([
      GestureSettings.load(),
      PlaybackSettings.load(),
      AppDatabase.instance.getKv('player_hwdec_v1'),
      AppDatabase.instance.getKv('player_loop_mode_v1'),
      MediaHistoryService.instance.getProgress(_currentItem.cacheKey),
    ]);
    final gs = initLoads[0] as GestureSettings;
    final ps = initLoads[1] as PlaybackSettings;
    final savedHwdec = initLoads[2] as String?;
    final savedLoop = initLoads[3] as String?;
    final initialProgress = initLoads[4] as MediaProgress;
    PlayLoopMode initLoop = PlayLoopMode.listLoop;
    if (savedLoop != null) {
      for (final m in PlayLoopMode.values) {
        if (m.name == savedLoop) {
          initLoop = m;
          break;
        }
      }
    }
    final useHw = savedHwdec != 'false';
    if (mounted) {
      _setState(() {
        _gestures = gs;
        _playbackSettings = ps;
        _useHardwareDecode = useHw;
        _playlistCtrl.loopMode = initLoop;
      });
    }
    try {
      await _player.initialize(
        hwdec: useHw ? _kHwdecZeroCopyOrder : 'no',
        demuxerMaxBytes: ps.bufferSizeMb == 0 ? 0 : ps.bufferSizeMb * 1024 * 1024,
      );
    } catch (e) {
      AppLogger.instance.log('PLAYER', '捕获异常(L379): $e');
    }
    // Batch all initial mpv properties into a single round-trip and lock acquisition.
    final initProps = <String, String>{
      'hr-seek': 'no',
      'hwdec': useHw ? _kHwdecZeroCopyOrder : 'no',
      'audio-buffer': '0.05',
      'audio-stream-silence': 'yes',
      'audio-wait-open': '0',
      'demuxer-seekable-cache': 'yes',
      'cache-pause-wait': '0.1',
      ...ps.buildMpvSubtitleProps(isLandscape: _isLandscape),
      'af': PlaybackSettings.afWithScaletempo(ps.nightAudioMode),
      if (ps.fastRenderMode) ...{
        'scale': 'bilinear',
        'dither-depth': 'no',
      },
      if (ps.bufferSizeMb == 0) ...{
        'cache': 'no',
        'demuxer-max-bytes': '0',
      } else ...{
        'cache-secs': '${ps.cacheSeconds}',
        'demuxer-max-bytes': '${ps.bufferSizeMb * 1024 * 1024}',
      },
    };
    await _player.setProperties(initProps);
    AppLogger.instance.log(
      'PLAYER',
      '批量初始化 mpv 参数 (${initProps.length} 项, fastRender=${ps.fastRenderMode}, nightAudio=${ps.nightAudioMode.name})',
    );
    await _openCurrent(prefetchedProgress: initialProgress);
  }

  void _bindStreams() {
    _subs.add(_player.stream.position.listen((p) {
      if (mounted && !_isDraggingSeek) {
        if (_isInBackground) {
          _position = p;
          if (_isPlaying &&
              _bgPlaybackEnabled &&
              DateTime.now().difference(_lastBgProgressSync).inSeconds >= 2) {
            _syncBackgroundNotification(progressOnly: true);
          }
        } else if (_showControls || _selfTestRunning) {
          _setState(() => _position = p);
        } else {
          _position = p;
        }
      }
    }));
    _subs.add(_player.stream.duration.listen((d) {
      if (mounted) {
        _setState(() => _duration = d);
        if (_isPlaying && _bgPlaybackEnabled) {
          _syncBackgroundNotification(progressOnly: true);
        }
      }
    }));
    _subs.add(_player.stream.playing.listen((p) {
      if (mounted) {
        _setState(() => _isPlaying = p);
        _syncBackgroundNotification();
      }
    }));
    _subs.add(_player.stream.buffering.listen((b) {
      SeekPreviewService.instance.setBufferingPaused(b || _isSliderDragging || (_isDraggingSeek && _seekDragActive));
      if (!mounted) return;
      _bufferingShowTimer?.cancel();
      if (!b) {
        if (_isBuffering || _showBufferingSpinner) {
          _setState(() {
            _isBuffering = false;
            _showBufferingSpinner = false;
          });
        }
      } else {
        _isBuffering = true;
        _bufferingShowTimer = Timer(const Duration(milliseconds: 250), () {
          if (mounted && _isBuffering && !_isExiting) {
            _setState(() => _showBufferingSpinner = true);
          }
        });
      }
    }));

    _subs.add(_player.stream.completed.listen((done) {
      if (done && !_openingMedia && !_selfTestRunning) {
        // 播放自然结束时重置当前条目进度为 0，避免下次点击直接秒播结束跳下一首
        _position = Duration.zero;
        _playNext(fromCompletion: true);
      }
    }));

    _saveTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      _saveProgress();
    });
    _statsTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_showStats) _refreshStats();
    });
  }

  Future<void> _openCurrent({MediaProgress? prefetchedProgress}) async {
    _openingMedia = true;
    final item = _currentItem;
    final matchedExtSubs = item.isVideo
        ? widget.directoryItems
            .where((e) => e.matchesVideoSubtitle(item.name))
            .toList()
        : <BrowserItem>[];
    if (mounted) {
      _setState(() {
        _externalSubtitles = matchedExtSubs;
        _activeExternalSubKey = null;
      });
    }
    try {
      _onDemandPreviewTimer?.cancel();
    unawaited(Smb2AvioService.instance.releaseSession(_currentItem));
    unawaited(SeekPreviewService.instance.stopAndClear());
      SmbStreamProxy.instance.cancelPlaybackStreams();
      final String uri = item.sourceType == MediaSourceType.local
          ? item.path
          : SmbStreamProxy.instance.buildUrl(
              serverId: item.requireServerId(),
              smbPath: item.path,
              size: item.size,
              isWebDav: item.sourceType == MediaSourceType.webdav,
            );

      final progress = prefetchedProgress ?? await MediaHistoryService.instance.getProgress(item.cacheKey);
      final isNearEnd = progress.durationMs > 5000 &&
          progress.positionMs >= progress.durationMs - 3000;
      final savedMs = (item.isAudio && !_playbackSettings.rememberAudioPosition) ||
              isNearEnd
          ? 0
          : progress.positionMs;
      AppLogger.instance.log(
        'PLAYER',
        '开始播放: ${item.name} (历史进度=${savedMs}ms / 总时长=${progress.durationMs}ms)',
      );

      final media = MpvMedia(
        uri,
        start: savedMs > 3000 ? Duration(milliseconds: savedMs) : null,
      );
      await _player.open(media);
      await _applyPlaybackRate(_speed);
      unawaited(_restoreSubtitleDelay(item));

      final savedAudio = await MediaHistoryService.instance.getAudioTrack(item.cacheKey);
      final savedSub = await MediaHistoryService.instance.getSubtitleTrack(item.cacheKey);

      if (savedMs > 3000 ||
          savedAudio != null ||
          savedSub != null ||
          _externalSubtitles.isNotEmpty ||
          _playbackSettings.preferredAudioLangs.isNotEmpty ||
          _playbackSettings.preferredSubtitleLangs.isNotEmpty) {
        try {
          await _player.stream.duration
              .firstWhere((d) => d > Duration.zero)
              .timeout(const Duration(seconds: 6));
          if (!mounted || _currentItem.cacheKey != item.cacheKey) return;
          if (savedMs > 3000) {
            await Future.delayed(const Duration(milliseconds: 120));
            if (mounted && _player.state.position.inMilliseconds < 2000) {
              AppLogger.instance.log('PLAYER', '触发续播校准跳转: ${item.name} -> ${savedMs}ms');
              await _player.seek(Duration(milliseconds: savedMs));
            }
          }
          await _restoreSavedTracks(item, savedAudio, savedSub);
        } catch (e) {
          AppLogger.instance.log('PLAYER', '等待视频轨道/时长就绪超时: ${item.name} ($e)');
        }
      }
      if (mounted &&
          _currentItem.cacheKey == item.cacheKey &&
          item.isVideo &&
          _playbackSettings.seekPreviewLevel != SeekPreviewLevel.off) {
        final dur = _player.state.duration;
        final durMs = dur.inMilliseconds > 0
            ? dur.inMilliseconds
            : progress.durationMs;
        if (durMs > 2000) {
          unawaited(
            SeekPreviewService.instance.startForVideo(
              item: item,
              durationMs: durMs,
              level: _playbackSettings.seekPreviewLevel,
              quality: _playbackSettings.seekPreviewQuality,
              maxCacheMb: _playbackSettings.seekPreviewCacheMb,
            ),
          );
        }
      }
    } finally {
      _openingMedia = false;
    }
    if (mounted &&
        !_selfTestTriggered &&
        item.isVideo &&
        item.sourceType == MediaSourceType.smb &&
        await PlayerSelfTest.isEnabled()) {
      _selfTestTriggered = true;
      unawaited(_runSelfTestForCurrentItem(item));
    }
  }

  Future<void> _runSelfTestForCurrentItem(BrowserItem item) async {
    if (!mounted || _isExiting || _selfTestRunning) return;
    _setState(() {
      _selfTestRunning = true;
      _selfTestStatusText = '准备中';
    });
    try {
      final report = await PlayerSelfTest.run(
        player: _player,
        item: item,
        initialLandscape: _isLandscape,
        initialBoxFit: _boxFit,
        initialSpeed: _speed,
        isActive: () => mounted && !_isExiting,
        onProgress: (step) {
          if (mounted) _setState(() => _selfTestStatusText = step);
        },
        applyOrientation: (land) async {
          if (!mounted || _isExiting) return;
          _isLandscape = land;
          if (land) {
            await SystemChrome.setPreferredOrientations([
              DeviceOrientation.landscapeLeft,
              DeviceOrientation.landscapeRight,
            ]);
          } else {
            await SystemChrome.setPreferredOrientations([
              DeviceOrientation.portraitUp,
            ]);
          }
        },
        applyBoxFit: (fit) {
          if (!mounted || _isExiting) return;
          _setState(() => _boxFit = fit);
          if (fit == BoxFit.contain) {
            unawaited(_player.setProperty('keepaspect', 'yes'));
            unawaited(_player.setProperty('panscan', '0.0'));
          } else if (fit == BoxFit.cover) {
            unawaited(_player.setProperty('keepaspect', 'yes'));
            unawaited(_player.setProperty('panscan', '1.0'));
          } else {
            unawaited(_player.setProperty('keepaspect', 'no'));
            unawaited(_player.setProperty('panscan', '0.0'));
          }
        },
        applySpeed: (rate) async {
          if (!mounted || _isExiting) return;
          _speed = rate;
          await _applyPlaybackRate(rate);
        },
      );
      if (mounted && !_isExiting) {
        _setState(() {
          _selfTestRunning = false;
          _selfTestStatusText = null;
        });
        await PlayerSelfTest.showReportDialog(context, report);
      }
    } finally {
      if (mounted) {
        _setState(() {
          _selfTestRunning = false;
          _selfTestStatusText = null;
        });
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
    } else if (_playbackSettings.preferredAudioLangs.isNotEmpty) {
      final prefs =
          PlaybackSettings.parseLanguageCodes(_playbackSettings.preferredAudioLangs);
      AudioTrack? matchedAudio;
      String matchedCode = '';
      for (final code in prefs) {
        for (final a in tracks.audio) {
          if (a.id == 'auto' || a.id == 'no') continue;
          if (PlaybackSettings.matchesLanguage(a.language, a.title, code)) {
            matchedAudio = a;
            matchedCode = code;
            break;
          }
        }
        if (matchedAudio != null) break;
      }
      if (matchedAudio != null && _player.state.track.audio != matchedAudio) {
        await _player.setAudioTrack(matchedAudio);
        AppLogger.instance.log(
          'PLAYER',
          '按偏好语言($matchedCode)自动选择音轨: ${item.name} -> id=${matchedAudio.id}, lang=${matchedAudio.language}, title=${matchedAudio.title ?? ""}',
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
    } else {
      BrowserItem? selectedExt;
      if (_externalSubtitles.isNotEmpty &&
          _playbackSettings.preferredSubtitleLangs.isNotEmpty) {
        final prefs = PlaybackSettings.parseLanguageCodes(
            _playbackSettings.preferredSubtitleLangs);
        for (final code in prefs) {
          for (final ext in _externalSubtitles) {
            final tag = ext.extractSubtitleTag(item.name);
            if (PlaybackSettings.matchesLanguage(tag, ext.name, code)) {
              selectedExt = ext;
              break;
            }
          }
          if (selectedExt != null) break;
        }
      }
      if (selectedExt != null) {
        await _loadExternalSubtitle(selectedExt);
      } else if (_playbackSettings.preferredSubtitleLangs.isNotEmpty) {
        final prefs = PlaybackSettings.parseLanguageCodes(
            _playbackSettings.preferredSubtitleLangs);
        SubtitleTrack? matchedSub;
        String matchedCode = '';
        for (final code in prefs) {
          for (final s in tracks.subtitle) {
            if (s.id == 'auto' || s.id == 'no') continue;
            if (PlaybackSettings.matchesLanguage(s.language, s.title, code)) {
              matchedSub = s;
              matchedCode = code;
              break;
            }
          }
          if (matchedSub != null) break;
        }
        if (matchedSub != null && _player.state.track.subtitle != matchedSub) {
          await _player.setSubtitleTrack(matchedSub);
          AppLogger.instance.log(
            'PLAYER',
            '按偏好语言($matchedCode)自动选择字幕: ${item.name} -> id=${matchedSub.id}, lang=${matchedSub.language}, title=${matchedSub.title ?? ""}',
          );
        } else if (_externalSubtitles.isNotEmpty) {
          await _loadExternalSubtitle(_externalSubtitles.first);
        }
      } else if (_externalSubtitles.isNotEmpty) {
        await _loadExternalSubtitle(_externalSubtitles.first);
      }
    }
  }

  Future<void> _saveProgress({bool updateThumb = false}) async {
    if (_openingMedia && !updateThumb) return;
    if (_duration.inMilliseconds > 0) {
      await MediaHistoryService.instance.saveDuration(
        _currentItem.cacheKey,
        _duration.inMilliseconds,
      );
    }
    if (_duration.inSeconds < 5) return;
    final smbShare = RemoteServerRepository.instance.getShareOrBasePath(
      _currentItem.sourceType,
      _currentItem.smbServerId,
    );
    final posToSave =
        (_currentItem.isAudio && !_playbackSettings.rememberAudioPosition)
            ? 0
            : _position.inMilliseconds;
    await MediaHistoryService.instance.savePosition(
      _currentItem.cacheKey,
      posToSave,
      itemName: _currentItem.name,
      sourceType: _currentItem.sourceType.name,
      smbServerId: _currentItem.smbServerId,
      smbShare: smbShare,
      itemPath: _currentItem.path,
      fileSize: _currentItem.size,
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
    _setState(() {
      _currentIndex = index;
      _playlistCtrl.currentIndex = index;
      _position = Duration.zero;
      _duration = Duration.zero;
    });
    await _openCurrent();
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
    _bufferingShowTimer?.cancel();

    await _saveProgress(updateThumb: true);
    unawaited(SeekPreviewService.instance.stopAndClear());

    if (!_handedOffToMini) {
      BackgroundPlaybackService.instance.clearCommandHandler(this);
      unawaited(BackgroundPlaybackService.instance.stop());
    }
    SmbStreamProxy.instance.cancelPlaybackStreams();
    try {
      if (_playbackSettings.stopBufferOnExit) {
        await _player.stop().timeout(const Duration(seconds: 2), onTimeout: () {});
      }
    } catch (e) {
      AppLogger.instance.log('PLAYER', '捕获异常(L1218): $e');
    }

    ThumbnailService.instance.setPlaybackPaused(false);
    if (exitItem.isVideo && exitPosMs >= 3000) {
      unawaited(
        ThumbnailService.instance.updateThumbnailAtPosition(exitItem, exitPosMs),
      );
    }

    await _restoreBrightness();
    await _restoreOrientation();
    // Hide native SurfaceView immediately before an instant (zero-duration) pop
    // so there is neither a black pause before exit nor a last-frame flash.
    await _player.hideSurface();
    if (mounted) {
      Navigator.of(context).pop(true);
    }
  }
}
