part of 'browser_screen.dart';

extension _BrowserScreenData on _BrowserScreenState {
  Future<void> _loadBrowserSettings() async {
    final s = await BrowserSettings.load();
    if (mounted) _setState(() => _browserSettings = s);
  }

  Future<void> _loadDirectory({bool isRefresh = false}) async {
    if (isRefresh) {
      await ThumbnailService.instance.cancelPendingAsync();
    } else {
      ThumbnailService.instance.cancelPending();
    }
    if (!isRefresh) {
      _setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      List<BrowserItem> loaded;
      if (widget.sourceType == MediaSourceType.local) {
        final targetPath = _currentPath;
        final rawEntries = await compute(_scanLocalDirEntries, targetPath);
        loaded = [];
        for (final e in rawEntries) {
          final item = BrowserItem(
            name: e.name,
            path: e.path,
            isDirectory: e.isDir,
            size: e.size,
            modified: DateTime.fromMillisecondsSinceEpoch(e.modMs),
            sourceType: MediaSourceType.local,
          );
          if (item.isVisibleInBrowser) {
            loaded.add(item);
          }
        }
      } else {
        loaded = await RemoteServerRepository.instance.listDirectory(
          _activeSmbServer!,
          _currentPath,
        );
      }
      BrowserItem? folderCover;
      for (final item in loaded) {
        if (item.isImage && item.baseNameWithoutExt.toLowerCase() == 'cover') {
          folderCover = item;
          break;
        }
      }
      if (folderCover != null) {
        loaded = loaded
            .map((e) => e.isAudio ? e.copyWith(folderCoverItem: folderCover) : e)
            .toList();
      }
      _browserSettings = await BrowserSettings.load();
      final (resolvedViewMode, _, _, latestKey, globalLatest) = await (
        _resolveDirViewMode(loaded),
        _loadDirSortConfig(),
        StreamingZipReader.preloadNonComicFlags(loaded),
        MediaHistoryService.instance.getLatestPlayedKey(
          loaded.where((e) => e.isPlayableMedia).map((e) => e.cacheKey),
        ),
        MediaHistoryService.instance.getGlobalLatestPlayed(),
      ).wait;
      _sortItems(loaded);
      if (isRefresh) {
        await ThumbnailService.instance.clearBrokenForItems(loaded);
        if (resolvedViewMode == _ViewMode.album) {
          unawaited(
            AlbumFolderCoverService.instance.refreshOnManualPull(
              dirKey: _dirScrollKey,
              items: loaded,
              isAlbumView: true,
            ),
          );
        }
      }
      if (mounted) {
        final targetKey = _dirScrollKey;
        final savedOffset = _BrowserScreenState._savedScrollOffsets[targetKey] ?? 0.0;
        final ctrlAtLoad = _scrollController;
        _setState(() {
          _items = loaded;
          _viewMode = resolvedViewMode;
          _latestPlayedKey = latestKey;
          _globalLatestPlayed = globalLatest;
          _loading = false;
          _loadedScrollKey = targetKey;
          _refreshNonce++;
        });
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted ||
              !identical(_scrollController, ctrlAtLoad) ||
              ctrlAtLoad.positions.length != 1) {
            return;
          }
          final maxOff = ctrlAtLoad.position.maxScrollExtent;
          final desired = savedOffset.clamp(0.0, maxOff);
          if ((ctrlAtLoad.offset - desired).abs() > 1.0) {
            ctrlAtLoad.jumpTo(desired);
          }
        });
      }
    } catch (e) {
      if (mounted) {
        _setState(() {
          _error = e.toString();
          _loading = false;
        });
      }
    }
  }

  Future<_ViewMode> _resolveDirViewMode(List<BrowserItem> loaded) async {
    final key = _dirScrollKey;
    final mem = _BrowserScreenState._savedViewModes[key];
    if (mem != null) return mem;
    try {
      final raw = await AppDatabase.instance.getKv('dir_view_$key');
      if (raw != null && raw.isNotEmpty) {
        for (final m in _ViewMode.values) {
          if (m.name == raw) {
            _BrowserScreenState._savedViewModes[key] = m;
            return m;
          }
        }
      }
    } catch (e) {
      // ignore: avoid_print
      print('[BROWSER_SCREEN_DATA] 捕获异常(L131): $e');
    }

    // 未有手动记忆时，按自动识别规则判断（优先模式 1，命中即止；否则判断模式 2）
    if (_browserSettings.autoAlbumKeywordEnabled) {
      final folderName = _currentPath.isEmpty
          ? (_activeSmbServer?.share.isNotEmpty == true
              ? _activeSmbServer!.share
              : widget.title)
          : _currentPath.split('/').last;
      if (_browserSettings.matchesAlbumKeyword(folderName)) {
        return _ViewMode.album;
      }
    }
    if (_browserSettings.autoAlbumByFilesEnabled) {
      final hasAudio = loaded.any((e) => e.isAudio);
      final hasVideo = loaded.any((e) => e.isVideo);
      final bool subDirBlocked;
      if (!_browserSettings.autoAlbumByFilesCheckSubDir) {
        subDirBlocked = false;
      } else {
        subDirBlocked = loaded.any(
          (e) =>
              e.isDirectory &&
              !_browserSettings.matchesAlbumSubDirWhitelist(e.name),
        );
      }
      if (!subDirBlocked && hasAudio && !hasVideo) {
        return _ViewMode.album;
      }
    }
    return _ViewMode.list;
  }

  Future<void> _loadDirSortConfig() async {
    final key = _dirScrollKey;
    final cached = _BrowserScreenState._savedSortConfigs[key];
    if (cached != null) {
      _sortConfig = cached;
      return;
    }
    try {
      final raw = await AppDatabase.instance.getKv('dir_sort_$key');
      if (raw != null && raw.isNotEmpty) {
        final cfg = _DirSortConfig.fromJson(jsonDecode(raw) as Map<String, dynamic>);
        _BrowserScreenState._savedSortConfigs[key] = cfg;
        _sortConfig = cfg;
        return;
      }
    } catch (e) {
      // ignore: avoid_print
      print('[BROWSER_SCREEN_DATA] 捕获异常(L179): $e');
    }
    _sortConfig = const _DirSortConfig();
  }

  Future<void> _updateDirSortConfig(_DirSortConfig next) async {
    final key = _dirScrollKey;
    _BrowserScreenState._savedSortConfigs[key] = next;
    _setState(() {
      _sortConfig = next;
      _sortItems(_items);
    });
    await AppDatabase.instance.setKv('dir_sort_$key', jsonEncode(next.toJson()));
  }

  void _sortItems(List<BrowserItem> list) {
    list.sort((a, b) {
      if (_sortConfig.foldersFirst && a.isDirectory != b.isDirectory) {
        return a.isDirectory ? -1 : 1;
      }
      int cmp;
      switch (_sortConfig.mode) {
        case _SortMode.name:
          cmp = a.name.toLowerCase().compareTo(b.name.toLowerCase());
          break;
        case _SortMode.size:
          cmp = a.size.compareTo(b.size);
          if (cmp == 0) {
            cmp = a.name.toLowerCase().compareTo(b.name.toLowerCase());
          }
          break;
        case _SortMode.date:
          final ad = a.modified ?? DateTime(1970);
          final bd = b.modified ?? DateTime(1970);
          cmp = ad.compareTo(bd);
          if (cmp == 0) {
            cmp = a.name.toLowerCase().compareTo(b.name.toLowerCase());
          }
          break;
      }
      return _sortConfig.ascending ? cmp : -cmp;
    });
  }

  Future<void> _recordCurrentDirVisit() async {
    try {
      if (widget.sourceType == MediaSourceType.webdav) {
        final srv = _activeSmbServer;
        if (srv == null) return;
        final dirName = _currentPath.isEmpty
            ? srv.name
            : _currentPath.split('/').last;
        await AppDatabase.instance.recordRecentVisit(
          RecentVisitRecord(
            visitKey: _dirScrollKey,
            title: dirName,
            sourceType: 'webdav',
            smbServerId: srv.id,
            smbShare: srv.share,
            dirPath: _currentPath,
            visitedAt: DateTime.now().millisecondsSinceEpoch,
          ),
        );
      } else if (widget.sourceType == MediaSourceType.smb) {
        final srv = _activeSmbServer;
        if (srv == null || srv.share.isEmpty) return;
        final dirName = _currentPath.isEmpty
            ? '${srv.name} (${srv.share})'
            : _currentPath.split('/').last;
        await AppDatabase.instance.recordRecentVisit(
          RecentVisitRecord(
            visitKey: _dirScrollKey,
            title: dirName,
            sourceType: 'smb',
            smbServerId: srv.id,
            smbShare: srv.share,
            dirPath: _currentPath,
            visitedAt: DateTime.now().millisecondsSinceEpoch,
          ),
        );
      } else {
        final dirName = _currentPath == '/storage/emulated/0'
            ? '本地存储'
            : _currentPath.split('/').last;
        await AppDatabase.instance.recordRecentVisit(
          RecentVisitRecord(
            visitKey: _dirScrollKey,
            title: dirName,
            sourceType: 'local',
            dirPath: _currentPath,
            visitedAt: DateTime.now().millisecondsSinceEpoch,
          ),
        );
      }
    } catch (e) {
      // ignore: avoid_print
      print('[BROWSER_SCREEN_DATA] 捕获异常(L272): $e');
    }
  }

  /// 判断列表项是否应高亮：
  /// 1. 文件：沿用当前目录最近播放的视频高亮（`_latestPlayedKey`），互不冲突。
  /// 2. 文件夹：仅高亮全局最近播放的那 1 个文件所在全路径祖先文件夹，且顶级目录不高亮。
  bool _isItemHighlighted(BrowserItem item) {
    if (!item.isDirectory) {
      return item.cacheKey == _latestPlayedKey;
    }
    final g = _globalLatestPlayed;
    if (g == null || g.itemPath.isEmpty) return false;
    if (g.sourceType != widget.sourceType.name) return false;

    if (widget.sourceType == MediaSourceType.webdav) {
      final srv = _activeSmbServer;
      if (srv == null || _currentPath.isEmpty) return false;
      if (g.smbServerId != srv.id) return false;
    } else if (widget.sourceType == MediaSourceType.smb) {
      final srv = _activeSmbServer;
      // 顶级目录（\ 共享列表）不高亮
      if (srv == null || srv.share.isEmpty) return false;
      if (g.smbShare != null && g.smbShare!.isNotEmpty && g.smbShare != srv.share) {
        return false;
      }
      final gSrv = g.smbServerId ?? '';
      final curSrv = srv.id;
      final sameServer = gSrv == curSrv ||
          gSrv.startsWith('${curSrv}_') ||
          curSrv.startsWith('${gSrv}_') ||
          (gSrv.split('_').first == curSrv.split('_').first);
      if (!sameServer) return false;
    } else {
      // 本地存储顶级根目录（/storage/emulated/0）不高亮
      if (_currentPath == '/storage/emulated/0') return false;
    }

    final gPath = g.itemPath.replaceAll('\\', '/');
    final dirPath = item.path.replaceAll('\\', '/').replaceAll(RegExp(r'/+$'), '');
    if (dirPath.isEmpty) return false;
    return gPath.startsWith('$dirPath/');
  }

  void _resetSearchFilter() {
    if (!_searchOpen && _searchQuery.isEmpty && _typeFilter == _TypeFilter.all) {
      return;
    }
    _searchCtrl.clear();
    _searchOpen = false;
    _searchQuery = '';
    _typeFilter = _TypeFilter.all;
  }
}
