import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../l10n/l10n_ext.dart';
import '../models/browser_item.dart';
import '../models/browser_settings.dart';
import '../models/playback_settings.dart';
import '../models/smb_server.dart';
import '../services/album_folder_cover_service.dart';
import '../services/app_database.dart';
import '../services/cue_playlist_helper.dart';
import '../services/audio_loudness_service.dart';
import '../services/media_history_service.dart';
import '../services/mini_audio_player_service.dart';
import '../services/music_cache_service.dart';
import '../services/remote_server_repository.dart';
import '../services/streaming_zip_reader.dart';
import '../services/thumbnail_service.dart';
import '../widgets/browser_item_cards.dart';
import '../widgets/thumbnail_debug_overlay.dart';
import 'audio_player_screen.dart';
import 'cached_music_screen.dart';
import 'comic_reader_screen.dart';
import 'player_screen.dart';

List<({String name, String path, bool isDir, int size, int modMs})> _scanLocalDirEntries(String targetPath) {
  final dir = Directory(targetPath);
  final out = <({String name, String path, bool isDir, int size, int modMs})>[];
  if (!dir.existsSync()) return out;
  for (final entity in dir.listSync(followLinks: false)) {
    final path = entity.path;
    final slash = path.lastIndexOf('/');
    final name = slash >= 0 ? path.substring(slash + 1) : path;
    if (name.startsWith('.')) continue;
    try {
      final stat = entity.statSync();
      final isDir = stat.type == FileSystemEntityType.directory;
      out.add((
        name: name,
        path: path,
        isDir: isDir,
        size: isDir ? 0 : stat.size,
        modMs: stat.modified.millisecondsSinceEpoch,
      ));
    } catch (_) {}
  }
  return out;
}

enum _SortMode { name, size, date }

class _DirSortConfig {
  final _SortMode mode;
  final bool ascending;
  final bool foldersFirst;

  const _DirSortConfig({
    this.mode = _SortMode.name,
    this.ascending = true,
    this.foldersFirst = true,
  });

  _DirSortConfig copyWith({
    _SortMode? mode,
    bool? ascending,
    bool? foldersFirst,
  }) {
    return _DirSortConfig(
      mode: mode ?? this.mode,
      ascending: ascending ?? this.ascending,
      foldersFirst: foldersFirst ?? this.foldersFirst,
    );
  }

  Map<String, dynamic> toJson() => {
        'mode': mode.name,
        'ascending': ascending,
        'foldersFirst': foldersFirst,
      };

  factory _DirSortConfig.fromJson(Map<String, dynamic> json) {
    final modeStr = json['mode'] as String?;
    final mode = _SortMode.values.firstWhere(
      (e) => e.name == modeStr,
      orElse: () => _SortMode.name,
    );
    return _DirSortConfig(
      mode: mode,
      ascending: json['ascending'] as bool? ?? (mode == _SortMode.name),
      foldersFirst: json['foldersFirst'] as bool? ?? true,
    );
  }
}

enum _ViewMode { list, grid, bookshelf, album }
enum _TypeFilter { all, folder, video, audio, comic, image }

class BrowserScreen extends StatefulWidget {
  final String title;
  final MediaSourceType sourceType;
  final String initialPath;
  final SmbServerConfig? smbServer;

  const BrowserScreen({
    super.key,
    required this.title,
    required this.sourceType,
    required this.initialPath,
    this.smbServer,
  });

  @override
  State<BrowserScreen> createState() => _BrowserScreenState();
}

class _BrowserScreenState extends State<BrowserScreen> {
  late String _currentPath;
  final List<({String path, SmbServerConfig? server})> _history = [];
  SmbServerConfig? _activeSmbServer;
  List<BrowserItem> _items = [];
  bool _loading = true;
  /// 目录切换方向：1 表示进入子目录（右→左微移），-1 表示返回上级（左→右微移）。
  int _navDir = 1;
  String? _error;
  _ViewMode _viewMode = _ViewMode.list;
  bool _searchOpen = false;
  String _searchQuery = '';
  _TypeFilter _typeFilter = _TypeFilter.all;
  final TextEditingController _searchCtrl = TextEditingController();
  BrowserSettings _browserSettings = const BrowserSettings();
  _DirSortConfig _sortConfig = const _DirSortConfig();
  static final Map<String, _DirSortConfig> _savedSortConfigs = {};
  static final Map<String, _ViewMode> _savedViewModes = {};
  int _refreshNonce = 0;
  String? _latestPlayedKey;
  RecentPlayRecord? _globalLatestPlayed;
  ScrollController _scrollController = ScrollController();
  final List<ScrollController> _retiredControllers = [];
  static final Map<String, double> _savedScrollOffsets = {};
  String _loadedScrollKey = '';
  VoidCallback? _dismissUnsupportedTip;

  String get _dirScrollKey =>
      AlbumFolderCoverService.buildDirKey(
        sourceType: widget.sourceType,
        smbServerId: _activeSmbServer?.id,
        smbShare: _activeSmbServer?.share,
        path: _currentPath,
      );

  String? _folderKeyForItem(BrowserItem item) {
    if (!item.isDirectory) return null;
    return AlbumFolderCoverService.buildDirKey(
      sourceType: item.sourceType,
      smbServerId: item.smbServerId ?? _activeSmbServer?.id,
      smbShare: _activeSmbServer?.share,
      path: item.path,
    );
  }

  void _saveCurrentScroll({String? keyOverride}) {
    final key = keyOverride ?? _dirScrollKey;
    if (_loading || _items.isEmpty || _scrollController.positions.length != 1) {
      return;
    }
    _savedScrollOffsets[key] = _scrollController.offset;
  }

  void _rotateScrollControllerFor(String nextKey) {
    final oldCtrl = _scrollController;
    _retiredControllers.add(oldCtrl);
    Future<void>.delayed(const Duration(milliseconds: 320), () {
      if (_retiredControllers.remove(oldCtrl)) {
        oldCtrl.dispose();
      }
    });
    final targetOffset = _savedScrollOffsets[nextKey] ?? 0.0;
    final nextCtrl = ScrollController(initialScrollOffset: targetOffset);
    nextCtrl.addListener(() {
      if (identical(_scrollController, nextCtrl) &&
          !_loading &&
          _items.isNotEmpty &&
          nextCtrl.positions.length == 1 &&
          _loadedScrollKey == _dirScrollKey) {
        _savedScrollOffsets[_dirScrollKey] = nextCtrl.offset;
      }
    });
    _scrollController = nextCtrl;
  }

  @override
  void initState() {
    super.initState();
    _currentPath = widget.initialPath;
    _activeSmbServer = widget.smbServer;
    _scrollController = ScrollController(
      initialScrollOffset: _savedScrollOffsets[_dirScrollKey] ?? 0.0,
    );
    final initCtrl = _scrollController;
    initCtrl.addListener(() {
      if (identical(_scrollController, initCtrl) &&
          !_loading &&
          _items.isNotEmpty &&
          initCtrl.positions.length == 1 &&
          _loadedScrollKey == _dirScrollKey) {
        _savedScrollOffsets[_dirScrollKey] = initCtrl.offset;
      }
    });
    unawaited(AlbumFolderCoverService.instance.ensureInitialized());
    _loadBrowserSettings();
    _loadDirectory();
  }

  @override
  void dispose() {
    _dismissUnsupportedTip?.call();
    _saveCurrentScroll();
    _searchCtrl.dispose();
    _scrollController.dispose();
    for (final c in _retiredControllers) {
      c.dispose();
    }
    _retiredControllers.clear();
    ThumbnailService.instance.cancelPending();
    super.dispose();
  }

  Future<void> _loadBrowserSettings() async {
    final s = await BrowserSettings.load();
    if (mounted) setState(() => _browserSettings = s);
  }

  Future<void> _loadDirectory({bool isRefresh = false}) async {
    if (isRefresh) {
      await ThumbnailService.instance.cancelPendingAsync();
    } else {
      ThumbnailService.instance.cancelPending();
    }
    if (!isRefresh) {
      setState(() {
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
        final savedOffset = _savedScrollOffsets[targetKey] ?? 0.0;
        final ctrlAtLoad = _scrollController;
        setState(() {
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
        setState(() {
          _error = e.toString();
          _loading = false;
        });
      }
    }
  }

  Future<_ViewMode> _resolveDirViewMode(List<BrowserItem> loaded) async {
    final key = _dirScrollKey;
    final mem = _savedViewModes[key];
    if (mem != null) return mem;
    try {
      final raw = await AppDatabase.instance.getKv('dir_view_$key');
      if (raw != null && raw.isNotEmpty) {
        for (final m in _ViewMode.values) {
          if (m.name == raw) {
            _savedViewModes[key] = m;
            return m;
          }
        }
      }
    } catch (_) {}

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
    final cached = _savedSortConfigs[key];
    if (cached != null) {
      _sortConfig = cached;
      return;
    }
    try {
      final raw = await AppDatabase.instance.getKv('dir_sort_$key');
      if (raw != null && raw.isNotEmpty) {
        final cfg = _DirSortConfig.fromJson(jsonDecode(raw) as Map<String, dynamic>);
        _savedSortConfigs[key] = cfg;
        _sortConfig = cfg;
        return;
      }
    } catch (_) {}
    _sortConfig = const _DirSortConfig();
  }

  Future<void> _updateDirSortConfig(_DirSortConfig next) async {
    final key = _dirScrollKey;
    _savedSortConfigs[key] = next;
    setState(() {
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
      if (mounted) setState(() => _refreshNonce++);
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
        MaterialPageRoute(
          builder: (_) => PlayerScreen(
            playlist: playlist,
            initialIndex: idx >= 0 ? idx : 0,
            directoryItems: _items,
            sourceType: widget.sourceType,
            dirPath: _currentPath,
            smbServer: _activeSmbServer,
          ),
        ),
      );
    }
    if (mounted) {
      final latestKey = await MediaHistoryService.instance.getLatestPlayedKey(
        _items.where((e) => e.isPlayableMedia).map((e) => e.cacheKey),
      );
      final globalLatest = await MediaHistoryService.instance.getGlobalLatestPlayed();
      if (mounted) {
        setState(() {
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
    } catch (_) {}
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

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: _history.isEmpty,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          _handleBack();
        } else if (!_loading) {
          unawaited(
            AlbumFolderCoverService.instance.maybeUpdateOnExit(
              dirKey: _dirScrollKey,
              items: _items,
              isAlbumView: _viewMode == _ViewMode.album,
            ),
          );
        }
      },
      child: Scaffold(
        appBar: AppBar(
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(widget.title, style: const TextStyle(fontSize: 16)),
              Text(
                widget.sourceType == MediaSourceType.smb && widget.smbServer?.share.isEmpty == true
                    ? (_activeSmbServer == null || _activeSmbServer!.share.isEmpty
                        ? '/'
                        : '/${_activeSmbServer!.share}${_currentPath.isEmpty ? '' : '/$_currentPath'}')
                    : (_currentPath.isEmpty ? '/' : _currentPath),
                style: Theme.of(context).textTheme.bodySmall,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
          actions: [
            IconButton(
              icon: Icon(
                _searchOpen || _searchQuery.isNotEmpty || _typeFilter != _TypeFilter.all
                    ? Icons.search_off_rounded
                    : Icons.search_rounded,
              ),
              tooltip: '筛选当前目录',
              onPressed: () {
                setState(() {
                  if (_searchOpen) {
                    _resetSearchFilter();
                  } else {
                    _searchOpen = true;
                  }
                });
              },
            ),
            IconButton(
              icon: Icon(
                _viewMode == _ViewMode.list
                    ? Icons.view_list_rounded
                    : _viewMode == _ViewMode.grid
                        ? Icons.grid_view_rounded
                        : _viewMode == _ViewMode.bookshelf
                            ? Icons.auto_stories_rounded
                            : Icons.album_rounded,
              ),
              tooltip: _viewMode == _ViewMode.list
                  ? '列表视图（点击切换网格）'
                  : _viewMode == _ViewMode.grid
                      ? '网格视图（点击切换书架）'
                      : _viewMode == _ViewMode.bookshelf
                          ? '书架视图（点击切换专辑）'
                          : '专辑视图（点击切换列表）',
              onPressed: () {
                final next = _ViewMode
                    .values[(_viewMode.index + 1) % _ViewMode.values.length];
                final key = _dirScrollKey;
                _savedViewModes[key] = next;
                setState(() => _viewMode = next);
                unawaited(AppDatabase.instance.setKv('dir_view_$key', next.name));
                unawaited(
                  AlbumFolderCoverService.instance.setFolderCoverEnabled(
                    key,
                    enabled: next == _ViewMode.album,
                  ),
                );
              },
            ),
            PopupMenuButton<String>(
              icon: const Icon(Icons.sort_rounded),
              tooltip: '排序设置（当前目录独立）',
              onSelected: (val) {
                if (val == 'scan_loudness') {
                  if (AudioLoudnessService.instance.progress.value.running) {
                    AudioLoudnessService.instance.cancelScan();
                    return;
                  }
                  final audioFiles = _items.where((e) => e.isAudio).toList();
                  if (audioFiles.isEmpty) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('当前目录没有可扫描的音频文件')),
                    );
                    return;
                  }
                  unawaited(AudioLoudnessService.instance.scanItems(audioFiles));
                  return;
                }
                if (val == 'folders_first') {
                  _updateDirSortConfig(
                    _sortConfig.copyWith(foldersFirst: !_sortConfig.foldersFirst),
                  );
                  return;
                }
                final targetMode = _SortMode.values.firstWhere((m) => m.name == val);
                if (_sortConfig.mode == targetMode) {
                  _updateDirSortConfig(
                    _sortConfig.copyWith(ascending: !_sortConfig.ascending),
                  );
                } else {
                  _updateDirSortConfig(
                    _sortConfig.copyWith(
                      mode: targetMode,
                      ascending: targetMode == _SortMode.name,
                    ),
                  );
                }
              },
              itemBuilder: (_) {
                Widget buildSortRow(String label, _SortMode mode) {
                  final active = _sortConfig.mode == mode;
                  return Row(
                    children: [
                      Expanded(
                        child: Text(
                          label,
                          style: TextStyle(
                            fontWeight: active ? FontWeight.w600 : FontWeight.normal,
                          ),
                        ),
                      ),
                      if (active) ...[
                        const SizedBox(width: 8),
                        Icon(
                          _sortConfig.ascending
                              ? Icons.arrow_upward_rounded
                              : Icons.arrow_downward_rounded,
                          size: 16,
                          color: const Color(0xFF4F8EF7),
                        ),
                        const SizedBox(width: 2),
                        Text(
                          _sortConfig.ascending ? '升序' : '降序',
                          style: const TextStyle(
                            fontSize: 12,
                            color: Color(0xFF4F8EF7),
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ],
                  );
                }

                return [
                  PopupMenuItem(value: 'name', child: buildSortRow(context.l10n.sortNameShort, _SortMode.name)),
                  PopupMenuItem(value: 'size', child: buildSortRow(context.l10n.sortSizeShort, _SortMode.size)),
                  PopupMenuItem(value: 'date', child: buildSortRow(context.l10n.sortDateShort, _SortMode.date)),
                  const PopupMenuDivider(),
                  CheckedPopupMenuItem<String>(
                    value: 'folders_first',
                    checked: _sortConfig.foldersFirst,
                    child: Text(context.l10n.foldersAlwaysFirst),
                  ),
                  if (_items.any((e) => e.isAudio) ||
                      AudioLoudnessService.instance.progress.value.running) ...[
                    const PopupMenuDivider(),
                    PopupMenuItem<String>(
                      value: 'scan_loudness',
                      child: Row(
                        children: [
                          Icon(
                            AudioLoudnessService.instance.progress.value.running
                                ? Icons.stop_circle_outlined
                                : Icons.graphic_eq_rounded,
                            size: 18,
                          ),
                          const SizedBox(width: 8),
                          Text(
                            AudioLoudnessService.instance.progress.value.running
                                ? '取消响度扫描'
                                : '扫描当前目录响度',
                          ),
                        ],
                      ),
                    ),
                  ],
                ];
              },
            ),
          ],
        ),
        body: Column(
          children: [
            _buildFilterBar(),
            Expanded(
              child: Stack(
        children: [
          ClipRect(
            child: AnimatedSwitcher(
              duration: const Duration(milliseconds: 170),
              switchInCurve: Curves.easeOutCubic,
              switchOutCurve: Curves.easeInCubic,
              layoutBuilder: (currentChild, previousChildren) => Stack(
                fit: StackFit.expand,
                children: [
                  ...previousChildren,
                  if (currentChild != null) currentChild,
                ],
              ),
              transitionBuilder: (child, animation) {
                final keyStr =
                    '${_activeSmbServer?.share ?? ""}:$_currentPath';
                final isIncoming =
                    child.key == ValueKey<String>('dir_$keyStr');
                final beginX = isIncoming ? (0.06 * _navDir) : (-0.04 * _navDir);
                return FadeTransition(
                  opacity: animation,
                  child: SlideTransition(
                    position: Tween<Offset>(
                      begin: Offset(beginX, 0.0),
                      end: Offset.zero,
                    ).animate(animation),
                    child: child,
                  ),
                );
              },
              child: KeyedSubtree(
                key: ValueKey<String>(
                  'dir_${_activeSmbServer?.share ?? ""}:$_currentPath',
                ),
                child: _buildBody(),
              ),
            ),
          ),
          ValueListenableBuilder<AudioLoudnessScanProgress>(
            valueListenable: AudioLoudnessService.instance.progress,
            builder: (context, p, _) {
              if (!p.running) return const SizedBox.shrink();
              final ratio = p.total > 0 ? p.completed / p.total : 0.0;
              return Positioned(
                left: 12,
                right: 12,
                bottom: 12,
                child: Material(
                  elevation: 4,
                  borderRadius: BorderRadius.circular(12),
                  color: Theme.of(context).colorScheme.surfaceContainerHigh,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          children: [
                            const Icon(Icons.graphic_eq_rounded, size: 18),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                '响度扫描 ${p.completed}/${p.total} · ${p.currentName}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 13),
                              ),
                            ),
                            TextButton(
                              onPressed: AudioLoudnessService.instance.cancelScan,
                              child: const Text('取消'),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        LinearProgressIndicator(value: ratio),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
          ValueListenableBuilder<bool>(
            valueListenable: ThumbnailService.instance.debugOverlayEnabled,
            builder: (_, enabled, __) =>
                enabled ? const ThumbnailDebugOverlay() : const SizedBox.shrink(),
          ),
        ],
      ),
            ),
          ],
        ),
      ),
    );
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
        setState(() => _refreshNonce++);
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
        setState(() => _refreshNonce++);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('已清除当前目录 ${targetKeys.length} 个${isComic ? "漫画" : "视频"}记录'),
          ),
        );
      }
    }
  }

  List<BrowserItem> get _displayItems {
    final q = _searchQuery.trim().toLowerCase();
    if (q.isEmpty && _typeFilter == _TypeFilter.all) return _items;
    return _items.where((item) {
      if (q.isNotEmpty && !item.name.toLowerCase().contains(q)) {
        return false;
      }
      switch (_typeFilter) {
        case _TypeFilter.all:
          return true;
        case _TypeFilter.folder:
          return item.isDirectory;
        case _TypeFilter.video:
          return item.isVideo;
        case _TypeFilter.audio:
          return item.isAudio;
        case _TypeFilter.comic:
          return item.isComic;
        case _TypeFilter.image:
          return item.isImage;
      }
    }).toList(growable: false);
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

  Widget _buildFilterBar() {
    if (!_searchOpen && _typeFilter == _TypeFilter.all && _searchQuery.isEmpty) {
      return const SizedBox.shrink();
    }
    const labels = [
      (_TypeFilter.all, '全部'),
      (_TypeFilter.folder, '文件夹'),
      (_TypeFilter.video, '视频'),
      (_TypeFilter.audio, '音频'),
      (_TypeFilter.comic, '漫画'),
      (_TypeFilter.image, '图片'),
    ];
    return Material(
      color: Theme.of(context).colorScheme.surfaceContainerHighest.withValues(alpha: 0.35),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_searchOpen)
              TextField(
                controller: _searchCtrl,
                autofocus: true,
                onChanged: (v) => setState(() => _searchQuery = v),
                decoration: InputDecoration(
                  hintText: '筛选当前目录文件名…',
                  isDense: true,
                  prefixIcon: const Icon(Icons.search_rounded, size: 18),
                  suffixIcon: _searchQuery.isEmpty
                      ? null
                      : IconButton(
                          icon: const Icon(Icons.close_rounded, size: 18),
                          onPressed: () {
                            _searchCtrl.clear();
                            setState(() => _searchQuery = '');
                          },
                        ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
              ),
            const SizedBox(height: 6),
            SizedBox(
              height: 32,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: labels.length,
                separatorBuilder: (_, __) => const SizedBox(width: 6),
                itemBuilder: (_, i) {
                  final entry = labels[i];
                  final selected = _typeFilter == entry.$1;
                  return ChoiceChip(
                    label: Text(entry.$2, style: const TextStyle(fontSize: 12)),
                    selected: selected,
                    visualDensity: VisualDensity.compact,
                    onSelected: (_) => setState(() => _typeFilter = entry.$1),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBody() {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.error_outline, size: 48, color: Colors.redAccent),
              const SizedBox(height: 12),
              Text(_error!, textAlign: TextAlign.center),
              const SizedBox(height: 12),
              FilledButton(
                onPressed: () => _loadDirectory(),
                child: const Text('重试'),
              ),
            ],
          ),
        ),
      );
    }
    if (_items.isEmpty) {
      return RefreshIndicator(
        onRefresh: () => _loadDirectory(isRefresh: true),
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          children: const [
            SizedBox(height: 160),
            Center(child: Text('当前目录为空')),
          ],
        ),
      );
    }

    final activeCtrl = _scrollController;
    final displayItems = _displayItems;
    if (displayItems.isEmpty) {
      return Center(
        child: Text('当前筛选条件下没有匹配项'),
      );
    }

    return RefreshIndicator(
      onRefresh: () => _loadDirectory(isRefresh: true),
      child: Scrollbar(
        controller: activeCtrl,
        thumbVisibility: false,
        trackVisibility: false,
        interactive: true,
        thickness: 6,
        radius: const Radius.circular(6),
        child: _viewMode == _ViewMode.album
          ? ListView.separated(
              controller: activeCtrl,
              physics: const AlwaysScrollableScrollPhysics(),
              itemCount: displayItems.length,
              separatorBuilder: (_, __) => const Divider(height: 1),
              itemBuilder: (_, i) => BrowserListItemTile(
                item: displayItems[i],
                refreshNonce: _refreshNonce,
                isHighlighted: _isItemHighlighted(displayItems[i]),
                browserSettings: _browserSettings,
                albumMode: true,
                folderKey: _folderKeyForItem(displayItems[i]),
                onTap: () => _openItem(displayItems[i]),
                onLongPress: () => _onItemLongPress(displayItems[i]),
              ),
            )
          : _viewMode == _ViewMode.bookshelf
              ? GridView.builder(
              controller: activeCtrl,
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.all(8),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 3,
                crossAxisSpacing: 8,
                mainAxisSpacing: 8,
                childAspectRatio: 0.54,
              ),
              itemCount: displayItems.length,
              itemBuilder: (_, i) => BrowserGridItemCard(
                item: displayItems[i],
                refreshNonce: _refreshNonce,
                isHighlighted: _isItemHighlighted(displayItems[i]),
                isBookshelf: true,
                folderKey: _folderKeyForItem(displayItems[i]),
                onTap: () => _openItem(displayItems[i]),
                onLongPress: () => _onItemLongPress(displayItems[i]),
              ),
            )
          : _viewMode == _ViewMode.grid
              ? GridView.builder(
                  controller: activeCtrl,
                  physics: const AlwaysScrollableScrollPhysics(),
                  padding: const EdgeInsets.all(8),
                  gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 2,
                    crossAxisSpacing: 8,
                    mainAxisSpacing: 8,
                    childAspectRatio: 1.02,
                  ),
                  itemCount: displayItems.length,
                  itemBuilder: (_, i) => BrowserGridItemCard(
                    item: displayItems[i],
                    refreshNonce: _refreshNonce,
                    isHighlighted: _isItemHighlighted(displayItems[i]),
                    isBookshelf: false,
                    folderKey: _folderKeyForItem(displayItems[i]),
                    onTap: () => _openItem(displayItems[i]),
                    onLongPress: () => _onItemLongPress(displayItems[i]),
                  ),
                )
              : ListView.separated(
                  controller: activeCtrl,
                  physics: const AlwaysScrollableScrollPhysics(),
                  itemCount: displayItems.length,
                  separatorBuilder: (_, __) => const Divider(height: 1),
                  itemBuilder: (_, i) => BrowserListItemTile(
                    item: displayItems[i],
                    refreshNonce: _refreshNonce,
                    isHighlighted: _isItemHighlighted(displayItems[i]),
                    browserSettings: _browserSettings,
                    folderKey: _folderKeyForItem(displayItems[i]),
                    onTap: () => _openItem(displayItems[i]),
                    onLongPress: () => _onItemLongPress(displayItems[i]),
                  ),
                ),
      ),
    );
  }
}

