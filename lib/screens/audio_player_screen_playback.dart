part of 'audio_player_screen.dart';

extension _AudioPlayerScreenPlayback on _AudioPlayerScreenState {
  Future<void> _initVolume() async {
    try {
      VolumeController.instance.showSystemUI = false;
      final v = await VolumeController.instance.getVolume();
      if (mounted) _setState(() => _systemVolume = v);
    } catch (e) {
      AppLogger.instance.log('AUDIO_PLAYER_SCREEN_PLAYBACK', '捕获异常(L9): $e');
    }
  }

  Future<void> _initAndOpen() async {
    // 顺序等待旧的迷你会话释放（不杀共享代理与前台服务），杜绝与新曲目 open() 竞态
    if (MiniAudioPlayerService.instance.hasActiveSession) {
      await MiniAudioPlayerService.instance.stopAndDispose(
        cancelProxyStreams: false,
        stopForegroundService: false,
      );
    }
    if (_isExiting || !mounted) return;
    _bindBackgroundCommands();
    _bindStreams();
    final ps = await PlaybackSettings.load(forceRefresh: true);
    if (_isExiting || !mounted) return;
    final savedLoop = await AppDatabase.instance.getKv('player_loop_mode_v1');
    PlayLoopMode initLoop = PlayLoopMode.listLoop;
    if (savedLoop != null) {
      for (final m in PlayLoopMode.values) {
        if (m.name == savedLoop) {
          initLoop = m;
          break;
        }
      }
    }
    if (mounted) {
      _setState(() {
        _playbackSettings = ps;
        _playlistCtrl.loopMode = initLoop;
      });
    }
    await _openCurrent();
  }

  void _bindBackgroundCommands() {
    BackgroundPlaybackService.instance.setCommandHandler((cmd) {
      AppLogger.instance.log('MEDIA3', '收到通知栏控制指令: $cmd');
      if (!mounted || _isExiting) return;
      if (cmd.startsWith('seek:')) {
        final posMs = int.tryParse(cmd.substring(5));
        if (posMs != null) {
          final target = Duration(milliseconds: posMs);
          if (mounted) _setState(() => _position = target);
          unawaited(_audio.seek(target));
          _syncBackgroundNotification(progressOnly: true);
        }
        return;
      }
      switch (cmd) {
        case 'playPause':
        case 'play_pause':
          unawaited(_audio.togglePlayPause());
          break;
        case 'play':
          unawaited(_audio.play());
          break;
        case 'pause':
          unawaited(_audio.pause());
          break;
        case 'next':
          unawaited(_playNext());
          break;
        case 'previous':
        case 'prev':
          unawaited(_playPrevious());
          break;
        case 'stop':
          unawaited(_audio.pause());
          unawaited(BackgroundPlaybackService.instance.stop());
          break;
      }
    }, owner: this);
  }

  void _bindStreams() {
    _subs.add(_audio.positionStream.listen((p) {
      if (!mounted) return;
      final item = _currentItem;
      if (item.isCueTrack) {
        final startMs = item.cueStartMs ?? 0;
        final endMs = item.cueEndMs;
        final relMs = (p.inMilliseconds - startMs).clamp(0, 360000000);
        _position = Duration(milliseconds: relMs);
        _trackPosCtrl.add(_position);
        if (endMs != null &&
            endMs > startMs &&
            p.inMilliseconds >= endMs &&
            !_opening &&
            !_cueAdvancing &&
            !_isExiting) {
          _cueAdvancing = true;
          unawaited(_playNext(fromCompletion: true).whenComplete(() {
            _cueAdvancing = false;
          }));
        }
      } else {
        _position = p;
        _trackPosCtrl.add(p);
      }
      if (_isInBackground) {
        if (_isPlaying &&
            _playbackSettings.audioBackgroundPlayback &&
            DateTime.now().difference(_lastBgProgressSync).inSeconds >= 2) {
          _syncBackgroundNotification(progressOnly: true);
        }
      }
    }));

    _subs.add(_audio.durationStream.listen((d) {
      if (!mounted) return;
      final item = _currentItem;
      Duration effectiveDur = d;
      if (item.isCueTrack) {
        final startMs = item.cueStartMs ?? 0;
        final endMs = item.cueEndMs;
        if (endMs != null && endMs > startMs) {
          effectiveDur = Duration(milliseconds: endMs - startMs);
        } else if (d.inMilliseconds > startMs) {
          effectiveDur = Duration(milliseconds: d.inMilliseconds - startMs);
        }
      }
      _setState(() => _duration = effectiveDur);
      if (_isPlaying && _playbackSettings.audioBackgroundPlayback) {
        _syncBackgroundNotification(progressOnly: true);
      }
    }));

    _subs.add(_audio.playingStream.listen((playing) {
      if (!mounted) return;
      _setState(() => _isPlaying = playing);
      _syncBackgroundNotification(includeArtwork: false);
    }));

    _subs.add(_audio.mediaItemTransitionStream.listen((evt) {
      if (!mounted || _isExiting) return;
      final mediaId = evt.mediaId;
      if (mediaId == null || mediaId.isEmpty) return;
      final nextIdx = _playlistCtrl.playlist.indexWhere((e) => e.cacheKey == mediaId);
      if (nextIdx < 0 || nextIdx == _playlistCtrl.currentIndex) return;
      unawaited(_onNativeAutoTransition(nextIdx, evt.reason));
    }));

    _subs.add(_audio.completedStream.listen((done) {
      if (done && !_opening) {
        _position = Duration.zero;
        unawaited(_playNext(fromCompletion: true));
      }
    }));

    _subs.add(_audio.errorStream.listen((err) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('音频播放失败：$err')),
      );
    }));

    _saveTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      unawaited(_saveProgress());
    });
  }

  String _resolveUri(BrowserItem item) {
    if (item.sourceType == MediaSourceType.local) {
      return item.path;
    }
    return SmbStreamProxy.instance.buildUrl(
      serverId: item.requireServerId(),
      smbPath: item.path,
      size: item.size,
      isWebDav: item.sourceType == MediaSourceType.webdav,
    );
  }

  Future<void> _openCurrent() async {
    _opening = true;
    final item = _currentItem;
    if (mounted) {
      _setState(() {
        _coverBytes = null;
        _audioTag = null;
        _lyrics = null;
        _lyricsAutoDownloading = false;
        _position = Duration.zero;
        _duration = Duration.zero;
      });
    }
    try {
      // CUE 虚拟分轨切换：若底层物理音频文件未变，直接 seek 到新曲目起点实现零延迟瞬切！
      if (item.isCueTrack) {
        final cueStart = Duration(milliseconds: item.cueStartMs ?? 0);
        final cueDur = (item.cueEndMs != null && item.cueEndMs! > (item.cueStartMs ?? 0))
            ? Duration(milliseconds: item.cueEndMs! - (item.cueStartMs ?? 0))
            : Duration.zero;
        if (mounted && cueDur > Duration.zero) {
          _setState(() => _duration = cueDur);
        }
        if (_activePhysicalSourceKey == item.physicalCacheKey) {
          AppLogger.instance.log(
            'CUE_PLAY',
            '同整轨瞬切: "${item.name}" -> ${cueStart.inMilliseconds}ms',
          );
          await _audio.seek(cueStart);
          await _audio.play();
          if (_isExiting || !mounted || _currentItem.cacheKey != item.cacheKey) return;
          unawaited(_loadCover(item));
          unawaited(_loadLyrics(item));
          unawaited(_prepareNextTrack());
          _syncBackgroundNotification(includeArtwork: true);
          return;
        }
      }

      final saved = (!item.isCueTrack && _playbackSettings.rememberAudioPosition)
          ? await MediaHistoryService.instance.getProgress(item.cacheKey)
          : null;
      if (_isExiting || !mounted || _currentItem.cacheKey != item.cacheKey) return;
      final startPos = item.isCueTrack
          ? Duration(milliseconds: item.cueStartMs ?? 0)
          : ((_playbackSettings.rememberAudioPosition &&
                  saved != null &&
                  saved.durationMs > 0 &&
                  saved.positionMs > 1500 &&
                  saved.positionMs < saved.durationMs - 5000)
              ? Duration(milliseconds: saved.positionMs)
              : Duration.zero);

      final loudnessInfo = await AudioLoudnessService.instance.resolveForMedia3(
        item,
        _playbackSettings,
      );
      if (_isExiting || !mounted || _currentItem.cacheKey != item.cacheKey) return;

      final uri = _resolveUri(item);
      final allowGapless = _playbackSettings.audioGaplessEnabled && !item.isCueTrack;
      final allowCrossfade = item.isCueTrack ? 0 : _playbackSettings.audioCrossfadeMs;
      await _audio.open(
        uri,
        mediaId: item.cacheKey,
        startPosition: startPos,
        playWhenReady: true,
        gainDb: loudnessInfo.appliedGainDb,
        gaplessEnabled: allowGapless,
        crossfadeMs: allowCrossfade,
        fadeOnPlayPauseMs: _playbackSettings.audioFadeOnPlayPauseMs,
      );
      _activePhysicalSourceKey = item.physicalCacheKey;
      if (_isExiting || !mounted || _currentItem.cacheKey != item.cacheKey) return;
      unawaited(_loadCover(item));
      unawaited(_loadLyrics(item));
      unawaited(_prepareNextTrack());
      _syncBackgroundNotification(includeArtwork: true);
    } catch (e, st) {
      AppLogger.instance.log('MEDIA3', '打开音频异常(${item.name}): $e\n$st');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('音频加载失败：$e')),
        );
      }
    } finally {
      _opening = false;
    }
  }

  Future<void> _onNativeAutoTransition(int nextIdx, String reason) async {
    await _saveProgress();
    _playlistCtrl.currentIndex = nextIdx;
    final item = _currentItem;
    if (mounted) {
      _setState(() {
        _coverBytes = null;
        _audioTag = null;
        _lyrics = null;
        _lyricsAutoDownloading = false;
        _position = Duration.zero;
        _duration = Duration.zero;
      });
    }
    AppLogger.instance.log(
      'MEDIA3',
      '同步原生无缝切换($reason): idx=$nextIdx ${item.name}',
    );
    final info = await AudioLoudnessService.instance.resolveForMedia3(
      item,
      _playbackSettings,
    );
    // 确保原生端收到最新响度增益（跨模式/专辑均值或后台补扫更新时也能准确生效）
    unawaited(_audio.setLoudnessGain(info.appliedGainDb));
    unawaited(_loadCover(item));
    unawaited(_loadLyrics(item));
    unawaited(_prepareNextTrack());
    _syncBackgroundNotification(includeArtwork: true);
  }

  Future<void> _prepareNextTrack() async {
    if (_isExiting || !mounted) return;
    final needPreQueue = _playbackSettings.audioGaplessEnabled ||
        _playbackSettings.audioCrossfadeMs > 0;
    if (!needPreQueue) {
      await _audio.setNextMediaItem();
      return;
    }
    final target = _playlistCtrl.resolveNextIndex(fromCompletion: true);
    if (target == null || target == -1 || target == _playlistCtrl.currentIndex) {
      await _audio.setNextMediaItem();
      return;
    }
    final nextItem = _playlistCtrl.playlist[target];
    if (_currentItem.isCueTrack || nextItem.isCueTrack) {
      await _audio.setNextMediaItem();
      return;
    }
    final nextGain = await AudioLoudnessService.instance.resolveForMedia3(
      nextItem,
      _playbackSettings,
      triggerAutoScan: false,
      updateCurrent: false,
    );
    if (_isExiting || !mounted) return;
    final nextUri = _resolveUri(nextItem);
    await _audio.setNextMediaItem(
      uri: nextUri,
      mediaId: nextItem.cacheKey,
      gainDb: nextGain.appliedGainDb,
    );
  }

  Future<void> _loadCover(BrowserItem item) async {
    final bytes = await ThumbnailService.instance.getAudioCoverForPlayer(item);
    if (mounted && _currentItem.cacheKey == item.cacheKey) {
      _setState(() => _coverBytes = bytes);
      _syncBackgroundNotification(includeArtwork: true);
    }
  }

  Future<void> _loadLyrics(BrowserItem item, {bool forceReload = false}) async {
    final results = await Future.wait([
      LyricsService.instance.loadFor(
        item,
        siblingItems: widget.directoryItems,
        forceReload: forceReload,
      ),
      LyricsService.instance.getOffsetMs(item),
      AudioTagService.instance.readFor(item),
    ]);
    if (mounted && _currentItem.cacheKey == item.cacheKey) {
      final doc = results[0] as LyricsDocument?;
      final tag = results[2] as AudioTagInfo?;
      _setState(() {
        _lyrics = doc;
        _lyricsOffsetMs = results[1] as int;
        _audioTag = tag;
      });
      if ((doc == null || doc.isEmpty) && _playbackSettings.audioShowLyrics) {
        unawaited(_maybeAutoDownloadLyrics(item));
      }
    }
  }

  Future<void> _maybeAutoDownloadLyrics(BrowserItem item) async {
    if (!item.isAudio || _isExiting) return;
    final key = item.cacheKey;
    if (_autoLyricAttemptedKeys.contains(key)) return;
    final browser = await BrowserSettings.load();
    if (!browser.expNeteaseLyricDownload) return;
    if (!_playbackSettings.audioShowLyrics) return;
    if (_lyrics != null && !_lyrics!.isEmpty) return;

    final override = await LyricsService.instance.getOverride(item);
    if (override == LyricsService.overrideOff || override == '__none__') return;
    if (_isExiting || !mounted || _currentItem.cacheKey != key) return;

    // 若本地已存在缓存 LRC（例如刚由上一轮下载完成），直接加载避免重复请求
    final existingLrc = await NeteaseLyricService.instance.readCachedLrc(item);
    if (existingLrc != null && existingLrc.trim().isNotEmpty) {
      final doc = LyricsService.parseLrc(existingLrc, source: 'netease:lrc');
      if (doc != null && doc.lines.isNotEmpty) {
        LyricsService.instance.putCache(key, doc);
        if (mounted && _currentItem.cacheKey == key) {
          _setState(() {
            _lyrics = doc;
            _lyricsAutoDownloading = false;
          });
          AppLogger.instance.log(
            'LYRICS',
            '命中本地已缓存网易云歌词并直接显示: ${item.name} (${doc.lines.length} 行)',
          );
        }
        return;
      }
    }

    _autoLyricAttemptedKeys.add(key);
    final seq = ++_autoLyricSeq;
    _setState(() => _lyricsAutoDownloading = true);
    AppLogger.instance.log('LYRICS', '开始后台自动下载歌词(seq=$seq): ${item.name}');

    // 兜底看门狗：避免异常网络状况下永远卡在“正在后台搜索并下载歌词…”
    final watchdog = Timer(const Duration(seconds: 25), () {
      if (mounted && seq == _autoLyricSeq && _lyricsAutoDownloading) {
        AppLogger.instance.log('LYRICS', '后台下载歌词超时复位状态(seq=$seq): ${item.name}');
        _setState(() => _lyricsAutoDownloading = false);
      }
    });

    try {
      final saved = await NeteaseLyricService.instance.autoMatchAndDownload(
        item,
        playerDurationMs: _duration.inMilliseconds > 0
            ? _duration.inMilliseconds
            : null,
      );
      AppLogger.instance.log(
        'LYRICS',
        'autoMatchAndDownload 返回(seq=$seq): saved=${saved != null}, mounted=$mounted, isExiting=$_isExiting, keyMatch=${_currentItem.cacheKey == key}',
      );
      if (saved != null && !_isExiting && mounted && _currentItem.cacheKey == key) {
        final rawText = saved.rawLrc ??
            await NeteaseLyricService.instance.readCachedLrc(item);
        LyricsDocument? doc;
        if (rawText != null && rawText.trim().isNotEmpty) {
          doc = LyricsService.parseLrc(rawText, source: 'netease:lrc');
          if (doc != null && doc.lines.isNotEmpty) {
            LyricsService.instance.putCache(key, doc);
          }
        }
        if (mounted && _currentItem.cacheKey == key) {
          _setState(() {
            if (doc != null && doc.lines.isNotEmpty) {
              _lyrics = doc;
            }
            _lyricsAutoDownloading = false;
          });
          AppLogger.instance.log(
            'LYRICS',
            '自动下载完成并即时刷新界面(seq=$seq): ${item.name} (${doc?.lines.length ?? 0} 行)',
          );
          return;
        }
      }
    } catch (e) {
      AppLogger.instance.log('LYRICS', '自动下载歌词流程异常(seq=$seq, ${item.name}): $e');
    } finally {
      watchdog.cancel();
      if (mounted && seq == _autoLyricSeq && _lyricsAutoDownloading) {
        _setState(() => _lyricsAutoDownloading = false);
        AppLogger.instance.log('LYRICS', '结束后台自动下载并复位加载态(seq=$seq): ${item.name}');
      }
    }
  }

  void _syncBackgroundNotification({
    bool includeArtwork = true,
    bool progressOnly = false,
  }) {
    if (_isExiting || !_playbackSettings.audioBackgroundPlayback) return;
    if (!_isPlaying && !_isInBackground) return;
    _lastBgProgressSync = DateTime.now();
    if (progressOnly) {
      unawaited(
        BackgroundPlaybackService.instance.updateProgress(
          isPlaying: _isPlaying,
          positionMs: _position.inMilliseconds,
          durationMs: _duration.inMilliseconds,
        ),
      );
      return;
    }
    final item = _currentItem;
    final cueTitle = item.isCueTrack ? item.cueTitle?.trim() : null;
    final tagTitle = _audioTag?.title?.trim();
    final title = (cueTitle != null && cueTitle.isNotEmpty)
        ? cueTitle
        : (tagTitle != null && tagTitle.isNotEmpty)
            ? tagTitle
            : AudioTagService.stripExtension(item.name);
    final cueArtist = item.isCueTrack ? item.cuePerformer?.trim() : null;
    final tagArtist = _audioTag?.artist?.trim();
    final subtitle = (cueArtist != null && cueArtist.isNotEmpty)
        ? cueArtist
        : (tagArtist != null && tagArtist.isNotEmpty)
            ? tagArtist
            : (_isPlaying ? '正在后台播放音频 (Media3)' : '音频已暂停');
    unawaited(
      BackgroundPlaybackService.instance.startOrUpdate(
        title: title,
        subtitle: subtitle,
        isPlaying: _isPlaying,
        positionMs: _position.inMilliseconds,
        durationMs: _duration.inMilliseconds,
        artwork: _coverBytes,
        includeArtwork: includeArtwork,
        manageAudioFocus: false,
      ),
    );
  }

  Future<void> _saveProgress() async {
    final item = _currentItem;
    final posMs = _position.inMilliseconds;
    final durMs = _duration.inMilliseconds;
    if (posMs <= 0 && durMs <= 0) return;
    await MediaHistoryService.instance.savePosition(
      item.cacheKey,
      posMs,
      itemName: item.name,
      sourceType: item.sourceType.name,
      smbServerId: item.smbServerId,
      itemPath: item.path,
      fileSize: item.size,
    );
    if (durMs > 0) {
      await MediaHistoryService.instance.saveDuration(item.cacheKey, durMs);
    }
  }

  Future<void> _playNext({bool fromCompletion = false}) async {
    final target = _playlistCtrl.resolveNextIndex(fromCompletion: fromCompletion);
    if (target == null) return;
    if (target == -1) {
      await _audio.seek(Duration.zero);
      await _audio.play();
      _syncBackgroundNotification(progressOnly: true);
      return;
    }
    await _saveProgress();
    _playlistCtrl.currentIndex = target;
    await _openCurrent();
  }

  Future<void> _playPrevious() async {
    final target = _playlistCtrl.resolvePrevIndex();
    if (target == null) return;
    if (target == -1) {
      await _audio.seek(Duration.zero);
      await _audio.play();
      return;
    }
    await _saveProgress();
    _playlistCtrl.currentIndex = target;
    await _openCurrent();
  }

  void _cycleLoopMode() {
    final next = _playlistCtrl.cycleMode();
    _setState(() {});
    unawaited(AppDatabase.instance.setKv('player_loop_mode_v1', next.name));
    unawaited(_prepareNextTrack());
  }

  Future<void> _exitToMini() async {
    if (_isExiting) return;
    _isExiting = true;
    _handedOffToMini = true;
    _saveTimer?.cancel();
    await _saveProgress();

    MiniAudioPlayerService.instance.attach(
      item: _currentItem,
      playlist: _playlistCtrl.playlist,
      directoryItems: widget.directoryItems,
      currentIndex: _playlistCtrl.currentIndex,
      loopMode: _playlistCtrl.loopMode,
      audioTag: _audioTag,
      coverBytes: _coverBytes,
      lyrics: _lyrics,
      position: _position,
      duration: _duration,
      isPlaying: _isPlaying,
    );

    if (mounted) {
      Navigator.of(context).pop(true);
    }
  }
}
