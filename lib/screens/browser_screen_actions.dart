part of 'browser_screen.dart';

extension _BrowserScreenActions on _BrowserScreenState {
  Future<void> _openItem(BrowserItem item) async {
    if (item.isDirectory) {
      _saveCurrentScroll();
      _navDir = 1;
      _history.add((path: _currentPath, server: _activeSmbServer));
      if (widget.sourceType == MediaSourceType.smb &&
          _activeSmbServer != null &&
          _activeSmbServer!.share.isEmpty) {
        final base = _activeSmbServer!;
        _activeSmbServer = SmbServerConfig(
          id: '${base.id}_${item.name}',
          name: base.name,
          host: base.host,
          port: base.port,
          share: item.name,
          username: base.username,
          password: base.password,
          domain: base.domain,
          requireEncryption: base.requireEncryption,
        );
        _currentPath = '';
      } else {
        _resetSearchFilter();
        _currentPath = item.path;
      }
      _rotateScrollControllerFor(_dirScrollKey);
      await _loadDirectory();
      return;
    }

    if (item.isComic) {
      final comics = _items.where((e) => e.isComic).toList();
      final idx = comics.indexWhere((e) => e.path == item.path);
      await Navigator.of(context, rootNavigator: true).push(
        MaterialPageRoute(
          builder: (_) => ComicReaderScreen(
            comics: comics,
            initialIndex: idx >= 0 ? idx : 0,
          ),
        ),
      );
      if (mounted) _setState(() => _refreshNonce++);
      return;
    }

    if (item.isImage) {
      final images = _items.where((e) => e.isImage).toList();
      final idx = images.indexWhere((e) => e.path == item.path);
      await Navigator.of(context, rootNavigator: true).push(
        MaterialPageRoute(
          builder: (_) => ComicReaderScreen(
            comics: images,
            initialIndex: idx >= 0 ? idx : 0,
            isImageGallery: true,
          ),
        ),
      );
      return;
    }

    if (!item.isPlayableMedia) {
      _showUnsupportedFileTip(item.name);
      return;
    }

    unawaited(_recordCurrentDirVisit());
    if ((item.isAudio || item.isCue) && Platform.isAndroid) {
      final miniState = MiniAudioPlayerService.instance.state.value;
      if (MiniAudioPlayerService.instance.hasActiveSession &&
          miniState != null &&
          !item.isCue &&
          (miniState.item.cacheKey == item.cacheKey ||
              miniState.item.physicalCacheKey == item.physicalCacheKey)) {
        final payload = MiniAudioPlayerService.instance.detachForResume();
        if (payload != null) {
          await Navigator.of(context, rootNavigator: true).push(
            MaterialPageRoute(
              builder: (_) => AudioPlayerScreen(
                playlist: payload.playlist,
                initialIndex: payload.currentIndex,
                directoryItems: payload.directoryItems,
                resumeAudio: payload,
              ),
            ),
          );
        }
      } else {
        final expanded = await CuePlaylistHelper.expandFolderCuePlaylist(
          tappedItem: item,
          directoryItems: _items,
          fallbackAlbumTitle: widget.title,
        );
        if (!mounted || expanded.playlist.isEmpty) return;
        await Navigator.of(context, rootNavigator: true).push(
          MaterialPageRoute(
            builder: (_) => AudioPlayerScreen(
              playlist: expanded.playlist,
              initialIndex: expanded.initialIndex,
              directoryItems: _items,
            ),
          ),
        );
      }
    } else {
      final playlist = _items.where((e) => e.isPlayableMedia).toList();
      final idx = playlist.indexWhere((e) => e.path == item.path);
      await Navigator.of(context, rootNavigator: true).push(
        PageRouteBuilder(
          transitionDuration: const Duration(milliseconds: 150),
          reverseTransitionDuration: Duration.zero,
          pageBuilder: (_, __, ___) => PlayerScreen(
            playlist: playlist,
            initialIndex: idx >= 0 ? idx : 0,
            directoryItems: _items,
            sourceType: widget.sourceType,
            dirPath: _currentPath,
            smbServer: _activeSmbServer,
          ),
          transitionsBuilder: (_, animation, __, child) =>
              FadeTransition(opacity: animation, child: child),
        ),
      );
    }
    if (mounted) {
      final latestKey = await MediaHistoryService.instance.getLatestPlayedKey(
        _items.where((e) => e.isPlayableMedia).map((e) => e.cacheKey),
      );
      final globalLatest = await MediaHistoryService.instance.getGlobalLatestPlayed();
      if (mounted) {
        _setState(() {
          _latestPlayedKey = latestKey;
          _globalLatestPlayed = globalLatest;
          _refreshNonce++;
        });
      }
    }
  }

  void _showUnsupportedFileTip(String fileName) {
    _dismissUnsupportedTip?.call();
    if (!mounted) return;
    final overlay = Overlay.of(context);
    late OverlayEntry entry;
    Timer? timer;
    bool removed = false;

    void dismiss() {
      if (removed) return;
      removed = true;
      timer?.cancel();
      if (entry.mounted) {
        entry.remove();
      }
      if (_dismissUnsupportedTip == dismiss) {
        _dismissUnsupportedTip = null;
      }
    }

    entry = OverlayEntry(
      builder: (ctx) => Stack(
        children: [
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: dismiss,
              onPanDown: (_) => dismiss(),
            ),
          ),
          Positioned(
            left: 24,
            right: 24,
            bottom: MediaQuery.of(ctx).padding.bottom + 28,
            child: Center(
              child: Material(
                color: const Color(0xFF232938),
                elevation: 6,
                borderRadius: BorderRadius.circular(10),
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
                  child: Text(
                    context.l10n.unsupportedFormatMsg(fileName),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white, fontSize: 13.5),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );

    _dismissUnsupportedTip = dismiss;
    overlay.insert(entry);
    timer = Timer(const Duration(seconds: 2), dismiss);
  }

  Future<bool> _handleBack() async {
    if (_history.isNotEmpty) {
      if (!_loading) {
        unawaited(
          AlbumFolderCoverService.instance.maybeUpdateOnExit(
            dirKey: _dirScrollKey,
            items: _items,
            isAlbumView: _viewMode == _ViewMode.album,
          ),
        );
      }
      _saveCurrentScroll();
      _navDir = -1;
      final prev = _history.removeLast();
      _resetSearchFilter();
      _currentPath = prev.path;
      _activeSmbServer = prev.server;
      _rotateScrollControllerFor(_dirScrollKey);
      _loadBrowserSettings();
      _loadDirectory();
      return false;
    }
    return true;
  }

  QuickAccessRecord? _buildQuickAccessRecord(BrowserItem folder) {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (widget.sourceType == MediaSourceType.local) {
      final key = 'local:::${folder.path}';
      return QuickAccessRecord(
        accessKey: key,
        title: folder.name,
        sourceType: 'local',
        dirPath: folder.path,
        addedAt: now,
      );
    }
    final srv = _activeSmbServer;
    if (srv == null) return null;
    if (widget.sourceType == MediaSourceType.webdav) {
      final key = 'webdav:${srv.id}:${srv.share}:${folder.path}';
      return QuickAccessRecord(
        accessKey: key,
        title: folder.name,
        sourceType: 'webdav',
        smbServerId: srv.id,
        smbShare: srv.share,
        dirPath: folder.path,
        addedAt: now,
      );
    }
    // SMB：在服务器根目录时，folder 代表一个共享目录（share）
    if (srv.share.isEmpty) {
      final targetServerId = '${srv.id}_${folder.name}';
      final key = 'smb:$targetServerId:${folder.name}:';
      return QuickAccessRecord(
        accessKey: key,
        title: folder.name,
        sourceType: 'smb',
        smbServerId: targetServerId,
        smbShare: folder.name,
        dirPath: '',
        addedAt: now,
      );
    }
    final key = 'smb:${srv.id}:${srv.share}:${folder.path}';
    return QuickAccessRecord(
      accessKey: key,
      title: folder.name,
      sourceType: 'smb',
      smbServerId: srv.id,
      smbShare: srv.share,
      dirPath: folder.path,
      addedAt: now,
    );
  }

  Future<void> _showCacheMusicOptionsAndStart(BrowserItem folder) async {
    if (MusicCacheService.instance.taskState.value.running) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(context.l10n.cachedMusicTaskBusy),
          action: SnackBarAction(
            label: context.l10n.cachedMusicTitle,
            onPressed: () {
              if (!mounted) return;
              Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const CachedMusicScreen()),
              );
            },
          ),
        ),
      );
      return;
    }

    int bitrate = _browserSettings.expCachedMusicBitrateKbps.clamp(64, 256);
    int concurrency = _browserSettings.expCachedMusicConcurrency.clamp(1, 6);
    final confirmed = await showModalBottomSheet<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  context.l10n.cachedMusicConfirmTitle,
                  style: Theme.of(ctx).textTheme.titleMedium,
                ),
                const SizedBox(height: 4),
                Text(
                  folder.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 16),
                Text('Opus 码率：$bitrate kbps（最高 256）',
                    style: const TextStyle(fontSize: 13)),
                Slider(
                  value: bitrate.toDouble(),
                  min: 64,
                  max: 256,
                  divisions: 6,
                  label: '$bitrate kbps',
                  onChanged: (v) {
                    setSheetState(() {
                      bitrate = v.round();
                    });
                  },
                ),
                const SizedBox(height: 4),
                Text('并行任务数：$concurrency 路',
                    style: const TextStyle(fontSize: 13)),
                Slider(
                  value: concurrency.toDouble(),
                  min: 1,
                  max: 6,
                  divisions: 5,
                  label: '$concurrency',
                  onChanged: (v) {
                    setSheetState(() {
                      concurrency = v.round();
                    });
                  },
                ),
                const SizedBox(height: 12),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    icon: const Icon(Icons.download_for_offline_rounded),
                    label: Text(context.l10n.cachedMusicStartBtn),
                    onPressed: () => Navigator.pop(ctx, true),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    if (confirmed != true || !mounted) return;

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('已开始缓存：${folder.name}（Opus ${bitrate}k）'),
        action: SnackBarAction(
          label: '查看进度',
          onPressed: () {
            if (!mounted) return;
            Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const CachedMusicScreen()),
            );
          },
        ),
      ),
    );

    unawaited(() async {
      try {
        final info = await MusicCacheService.instance.cacheAlbumFolder(
          folder,
          server: _activeSmbServer,
          bitrateKbps: bitrate,
          concurrency: concurrency,
        );
        if (!mounted) return;
        if (info != null) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                '缓存完成：${info.title}（${info.trackCount} 首 · ${MusicCacheService.formatBytes(info.totalBytes)}）',
              ),
              action: SnackBarAction(
                label: '打开',
                onPressed: () {
                  if (!mounted) return;
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => const CachedMusicScreen(),
                    ),
                  );
                },
              ),
            ),
          );
        }
      } catch (e) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('缓存失败：$e')),
        );
      }
    }());
  }

  Future<void> _onItemLongPress(BrowserItem item) async {
    if (item.isDirectory) {
      final record = _buildQuickAccessRecord(item);
      if (record == null) return;
      final exists = await AppDatabase.instance.hasQuickAccess(record.accessKey);
      await MusicCacheService.instance.ensureRootInitialized();
      final canCheckMusicCache = _browserSettings.expCachedMusicEnabled &&
          !MusicCacheService.instance.isCachedMusicPath(item.path);
      final Future<bool>? mode2Future = canCheckMusicCache
          ? MusicCacheService.instance.checkFolderIsMusicAlbumMode2(
              item,
              server: _activeSmbServer,
            )
          : null;
      if (!mounted) return;
      final action = await showModalBottomSheet<String>(
        context: context,
        builder: (ctx) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: Icon(
                  exists
                      ? Icons.bookmark_remove_outlined
                      : Icons.bookmark_add_outlined,
                ),
                title: Text(exists ? '从快速访问移除' : '添加到快速访问'),
                subtitle: Text(
                  item.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12),
                ),
                onTap: () => Navigator.pop(ctx, exists ? 'remove' : 'add'),
              ),
              if (mode2Future != null)
                FutureBuilder<bool>(
                  future: mode2Future,
                  builder: (_, snap) {
                    if (snap.data != true) return const SizedBox.shrink();
                    return Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Divider(height: 1),
                        ListTile(
                          leading: const Icon(
                            Icons.download_for_offline_outlined,
                            color: Colors.amber,
                          ),
                          title: Text(context.l10n.cachedMusicFolderAction),
                          subtitle: Text(
                            'Opus ${_browserSettings.expCachedMusicBitrateKbps} kbps · 并发 ${_browserSettings.expCachedMusicConcurrency}',
                            style: const TextStyle(fontSize: 12),
                          ),
                          onTap: () => Navigator.pop(ctx, 'cache_music'),
                        ),
                      ],
                    );
                  },
                ),
            ],
          ),
        ),
      );
      if (action == null || !mounted) return;
      if (action == 'cache_music') {
        await _showCacheMusicOptionsAndStart(item);
        return;
      }
      if (action == 'add') {
        await AppDatabase.instance.addQuickAccess(record);
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('已添加到快速访问：${item.name}')),
          );
        }
      } else {
        await AppDatabase.instance.deleteQuickAccess(record.accessKey);
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('已从快速访问移除：${item.name}')),
          );
        }
      }
      return;
    }
    if (!item.isComic && !item.isVideo) return;
    final isComic = item.isComic;
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.delete_outline_rounded),
              title: Text(isComic ? context.l10n.clearThisComicHistory : context.l10n.clearThisVideoHistory),
              subtitle: Text(
                item.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12),
              ),
              onTap: () => Navigator.pop(ctx, 'single'),
            ),
            ListTile(
              leading: const Icon(Icons.cleaning_services_outlined),
              title: Text(isComic ? context.l10n.clearDirComicHistory : context.l10n.clearDirVideoHistory),
              subtitle: Text(
                context.l10n.onlyCurrentDirHint,
                style: TextStyle(fontSize: 12),
              ),
              onTap: () => Navigator.pop(ctx, 'dir'),
            ),
          ],
        ),
      ),
    );
    if (action == null || !mounted) return;

    if (action == 'single') {
      if (isComic) {
        await AppDatabase.instance.deleteComicProgress(item.cacheKey);
      } else {
        await MediaHistoryService.instance.deleteProgress(item.cacheKey);
      }
      if (mounted) {
        _setState(() => _refreshNonce++);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(isComic ? context.l10n.clearedSingleComic : context.l10n.clearedSingleVideo)),
        );
      }
      return;
    }

    if (action == 'dir') {
      final targetKeys = _items
          .where((e) => !e.isDirectory && (isComic ? e.isComic : e.isVideo))
          .map((e) => e.cacheKey)
          .toList();
      if (targetKeys.isEmpty) return;

      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(isComic ? context.l10n.confirmClearDirComic : context.l10n.confirmClearDirVideo),
          content: Text(
            context.l10n.confirmClearDirBody(targetKeys.length, isComic ? context.l10n.comicKind : context.l10n.videoKind),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(context.l10n.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(context.l10n.confirmClear),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
      if (isComic) {
        await AppDatabase.instance.deleteComicProgressBatch(targetKeys);
      } else {
        await MediaHistoryService.instance.deleteProgressBatch(targetKeys);
      }
      if (mounted) {
        _setState(() => _refreshNonce++);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('已清除当前目录 ${targetKeys.length} 个${isComic ? "漫画" : "视频"}记录'),
          ),
        );
      }
    }
  }
}
