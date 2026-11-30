import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import '../models/browser_item.dart';
import '../models/browser_settings.dart';
import '../models/smb_server.dart';
import '../services/app_database.dart';
import '../services/media_history_service.dart';
import '../services/smb_service.dart';
import '../services/webdav_service.dart';
import '../services/app_logger.dart';
import 'package:flutter/services.dart';
import '../services/app_logger.dart';
import '../services/streaming_zip_reader.dart';
import '../services/streaming_zip_reader.dart';
import '../services/thumbnail_service.dart';
import 'comic_reader_screen.dart';
import 'player_screen.dart';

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

enum _ViewMode { list, grid, bookshelf }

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
  String? _error;
  _ViewMode _viewMode = _ViewMode.list;
  BrowserSettings _browserSettings = const BrowserSettings();
  _DirSortConfig _sortConfig = const _DirSortConfig();
  static final Map<String, _DirSortConfig> _savedSortConfigs = {};
  int _refreshNonce = 0;
  String? _latestPlayedKey;
  RecentPlayRecord? _globalLatestPlayed;
  final ScrollController _scrollController = ScrollController();
  static final Map<String, double> _savedScrollOffsets = {};

  String get _dirScrollKey =>
      '${widget.sourceType.name}:${_activeSmbServer?.id ?? ''}:${_activeSmbServer?.share ?? ''}:$_currentPath';

  void _saveCurrentScroll() {
    if (_scrollController.hasClients) {
      _savedScrollOffsets[_dirScrollKey] = _scrollController.offset;
    }
  }

  @override
  void initState() {
    super.initState();
    _currentPath = widget.initialPath;
    _activeSmbServer = widget.smbServer;
    _loadBrowserSettings();
    _loadDirectory();
  }

  @override
  void dispose() {
    _saveCurrentScroll();
    _scrollController.dispose();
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
        final dir = Directory(_currentPath);
        final entities = await dir.list().toList();
        loaded = [];
        for (final entity in entities) {
          final name = entity.path.split('/').last;
          if (name.startsWith('.')) continue;
          final stat = await entity.stat();
          final isDir = stat.type == FileSystemEntityType.directory;
          final item = BrowserItem(
            name: name,
            path: entity.path,
            isDirectory: isDir,
            size: isDir ? 0 : stat.size,
            modified: stat.modified,
            sourceType: MediaSourceType.local,
          );
          if (item.isSupported) {
            loaded.add(item);
          }
        }
      } else if (widget.sourceType == MediaSourceType.webdav) {
        final srv = _activeSmbServer!;
        loaded = await WebDavService.instance.listDirectory(srv, _currentPath);
      } else {
        final srv = _activeSmbServer!;
        if (srv.share.isEmpty) {
          final shares = await SmbService.instance.listShares(srv);
          loaded = shares
              .map(
                (s) => BrowserItem(
                  name: s,
                  path: s,
                  isDirectory: true,
                  size: 0,
                  sourceType: MediaSourceType.smb,
                  smbServerId: '${srv.id}_$s',
                ),
              )
              .toList();
        } else {
          loaded = await SmbService.instance.listDirectory(
            srv,
            _currentPath,
          );
        }
      }
      await _loadDirSortConfig();
      _sortItems(loaded);
      await StreamingZipReader.preloadNonComicFlags(loaded);
      if (isRefresh) {
        await ThumbnailService.instance.clearBrokenForItems(loaded);
      }
      final latestKey = await MediaHistoryService.instance.getLatestPlayedKey(
        loaded.where((e) => e.isPlayableMedia).map((e) => e.cacheKey),
      );
      final globalLatest = await MediaHistoryService.instance.getGlobalLatestPlayed();
      if (mounted) {
        setState(() {
          _items = loaded;
          _latestPlayedKey = latestKey;
          _globalLatestPlayed = globalLatest;
          _loading = false;
          _refreshNonce++;
        });
        final savedOffset = _savedScrollOffsets[_dirScrollKey] ?? 0.0;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _scrollController.hasClients) {
            final maxOff = _scrollController.position.maxScrollExtent;
            _scrollController.jumpTo(savedOffset.clamp(0.0, maxOff));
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
        _currentPath = item.path;
      }
      await _loadDirectory();
      return;
    }

    if (item.isComic) {
      final comics = _items.where((e) => e.isComic).toList();
      final idx = comics.indexWhere((e) => e.path == item.path);
      await Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => ComicReaderScreen(
            comics: comics,
            initialIndex: idx >= 0 ? idx : 0,
          ),
        ),
      );
      return;
    }

    unawaited(_recordCurrentDirVisit());
    final playlist = _items.where((e) => e.isPlayableMedia).toList();
    final idx = playlist.indexWhere((e) => e.path == item.path);
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => PlayerScreen(
          playlist: playlist,
          initialIndex: idx >= 0 ? idx : 0,
        ),
      ),
    );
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
      _saveCurrentScroll();
      final prev = _history.removeLast();
      _currentPath = prev.path;
      _activeSmbServer = prev.server;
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
                _viewMode == _ViewMode.list
                    ? Icons.view_list_rounded
                    : _viewMode == _ViewMode.grid
                        ? Icons.grid_view_rounded
                        : Icons.auto_stories_rounded,
              ),
              tooltip: _viewMode == _ViewMode.list
                  ? '列表视图（点击切换网格）'
                  : _viewMode == _ViewMode.grid
                      ? '网格视图（点击切换书架）'
                      : '书架视图（点击切换列表）',
              onPressed: () => setState(() {
                _viewMode = _ViewMode
                    .values[(_viewMode.index + 1) % _ViewMode.values.length];
              }),
            ),
            PopupMenuButton<String>(
              icon: const Icon(Icons.sort_rounded),
              tooltip: '排序设置（当前目录独立）',
              onSelected: (val) {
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
                  PopupMenuItem(value: 'name', child: buildSortRow('名称', _SortMode.name)),
                  PopupMenuItem(value: 'size', child: buildSortRow('大小', _SortMode.size)),
                  PopupMenuItem(value: 'date', child: buildSortRow('修改日期', _SortMode.date)),
                  const PopupMenuDivider(),
                  CheckedPopupMenuItem<String>(
                    value: 'folders_first',
                    checked: _sortConfig.foldersFirst,
                    child: const Text('文件夹始终置顶'),
                  ),
                ];
              },
            ),
          ],
        ),
        body: _buildBody(),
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
            Center(child: Text('当前目录没有支持的媒体或漫画文件')),
          ],
        ),
      );
    }

    return RefreshIndicator(
      onRefresh: () => _loadDirectory(isRefresh: true),
      child: _viewMode == _ViewMode.bookshelf
          ? GridView.builder(
              controller: _scrollController,
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.all(8),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 3,
                crossAxisSpacing: 8,
                mainAxisSpacing: 8,
                childAspectRatio: 0.54,
              ),
              itemCount: _items.length,
              itemBuilder: (_, i) => _GridItemCard(
                item: _items[i],
                refreshNonce: _refreshNonce,
                isHighlighted: _isItemHighlighted(_items[i]),
                isBookshelf: true,
                onTap: () => _openItem(_items[i]),
              ),
            )
          : _viewMode == _ViewMode.grid
              ? GridView.builder(
                  controller: _scrollController,
                  physics: const AlwaysScrollableScrollPhysics(),
                  padding: const EdgeInsets.all(8),
                  gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 2,
                    crossAxisSpacing: 8,
                    mainAxisSpacing: 8,
                    childAspectRatio: 1.02,
                  ),
                  itemCount: _items.length,
                  itemBuilder: (_, i) => _GridItemCard(
                    item: _items[i],
                    refreshNonce: _refreshNonce,
                    isHighlighted: _isItemHighlighted(_items[i]),
                    isBookshelf: false,
                    onTap: () => _openItem(_items[i]),
                  ),
                )
              : ListView.separated(
                  controller: _scrollController,
                  physics: const AlwaysScrollableScrollPhysics(),
                  itemCount: _items.length,
                  separatorBuilder: (_, __) => const Divider(height: 1),
                  itemBuilder: (_, i) => _ListItemTile(
                    item: _items[i],
                    refreshNonce: _refreshNonce,
                    isHighlighted: _isItemHighlighted(_items[i]),
                    browserSettings: _browserSettings,
                    onTap: () => _openItem(_items[i]),
                  ),
                ),
    );
  }
}

class _VideoThumbnailBox extends StatefulWidget {
  final BrowserItem item;
  final int refreshNonce;
  final double width;
  final double height;
  final BoxFit imageFit;
  final VoidCallback? onLoaded;

  const _VideoThumbnailBox({
    required this.item,
    required this.refreshNonce,
    required this.width,
    required this.height,
    this.imageFit = BoxFit.cover,
    this.onLoaded,
  });

  @override
  State<_VideoThumbnailBox> createState() => _VideoThumbnailBoxState();
}

class _VideoThumbnailBoxState extends State<_VideoThumbnailBox> {
  Future<Uint8List?>? _future;

  @override
  void initState() {
    super.initState();
    _trigger();
  }

  void _trigger() {
    if (widget.item.isVideo || widget.item.isComic) {
      ThumbnailService.instance.markVisible(widget.item.cacheKey);
      _future = ThumbnailService.instance
          .getThumbnail(
            widget.item,
            generation: ThumbnailService.instance.currentGeneration,
          )
          .then((bytes) {
        if (bytes != null) widget.onLoaded?.call();
        return bytes;
      });
    } else {
      _future = null;
    }
  }

  @override
  void dispose() {
    if (widget.item.isVideo || widget.item.isComic) {
      ThumbnailService.instance.cancelItem(widget.item.cacheKey);
    }
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant _VideoThumbnailBox oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.item.cacheKey != widget.item.cacheKey ||
        oldWidget.refreshNonce != widget.refreshNonce) {
      _trigger();
    }
  }

  String _fmtModified(DateTime dt) {
    final l = dt.toLocal();
    final y = l.year.toString().padLeft(4, '0');
    final m = l.month.toString().padLeft(2, '0');
    final d = l.day.toString().padLeft(2, '0');
    final hh = l.hour.toString().padLeft(2, '0');
    final mm = l.minute.toString().padLeft(2, '0');
    return '$y-$m-$d $hh:$mm';
  }

  @override
  Widget build(BuildContext context) {
    if (widget.item.isDirectory) {
      return Container(
        width: widget.width,
        height: widget.height,
        decoration: BoxDecoration(
          color: const Color(0xFF1E2433),
          borderRadius: BorderRadius.circular(8),
        ),
        child: const Icon(Icons.folder_rounded, color: Color(0xFFFFC857), size: 34),
      );
    }

    if (widget.item.isAudio) {
      return Container(
        width: widget.width,
        height: widget.height,
        decoration: BoxDecoration(
          color: const Color(0xFF1E2433),
          borderRadius: BorderRadius.circular(8),
        ),
        child: const Icon(Icons.music_note_rounded, color: Color(0xFF4F8EF7), size: 32),
      );
    }

    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: Container(
        width: widget.width,
        height: widget.height,
        color: const Color(0xFF1A1E29),
        child: FutureBuilder<Uint8List?>(
          future: _future,
          builder: (context, snap) {
            final data = snap.data;
            if (data != null) {
              return Image.memory(data, fit: widget.imageFit);
            }
            final isNonComicZip = widget.item.isComic &&
                (StreamingZipReader.knownNonComicKeys
                        .contains(widget.item.cacheKey) ||
                    widget.item.extension == '.zip');
            return Center(
              child: Icon(
                isNonComicZip
                    ? Icons.folder_zip_rounded
                    : widget.item.isComic
                        ? Icons.menu_book_rounded
                        : Icons.movie_outlined,
                color: Colors.white54,
                size: 28,
              ),
            );
          },
        ),
      ),
    );
  }
}

class _MediaMetaSubtitle extends StatefulWidget {
  final BrowserItem item;
  final int refreshNonce;

  const _MediaMetaSubtitle({
    required this.item,
    required this.refreshNonce,
  });

  @override
  State<_MediaMetaSubtitle> createState() => _MediaMetaSubtitleState();
}

class _MediaMetaSubtitleState extends State<_MediaMetaSubtitle> {
  MediaProgress? _progress;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant _MediaMetaSubtitle oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.item.cacheKey != widget.item.cacheKey ||
        oldWidget.refreshNonce != widget.refreshNonce) {
      _load();
    }
  }

  Future<void> _load() async {
    if (!widget.item.isPlayableMedia) return;
    final p = await MediaHistoryService.instance.getProgress(widget.item.cacheKey);
    if (mounted) setState(() => _progress = p);
  }

  String _fmtModified(DateTime dt) {
    final l = dt.toLocal();
    final y = l.year.toString().padLeft(4, '0');
    final m = l.month.toString().padLeft(2, '0');
    final d = l.day.toString().padLeft(2, '0');
    final hh = l.hour.toString().padLeft(2, '0');
    final mm = l.minute.toString().padLeft(2, '0');
    return '$y-$m-$d $hh:$mm';
  }

  @override
  Widget build(BuildContext context) {
    if (widget.item.isDirectory) {
      return const Text('文件夹', style: TextStyle(fontSize: 12));
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Text(widget.item.formattedSize, style: const TextStyle(fontSize: 12)),
            const Spacer(),
            if (widget.item.modified != null) ...[
              Text(
                _fmtModified(widget.item.modified!),
                style: TextStyle(
                  fontSize: 11,
                  color: Theme.of(context).colorScheme.outline,
                ),
              ),
              const SizedBox(width: 6),
            ],
            Text(
              widget.item.formatLabel,
              style: TextStyle(
                fontSize: 11,
                color: Theme.of(context).colorScheme.primary,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
        if (widget.item.isPlayableMedia)
          Text(
            _progress?.displayText ?? '--:--',
            style: TextStyle(
              fontSize: 11,
              color: Theme.of(context).colorScheme.outline,
            ),
          ),
      ],
    );
  }
}

class _ListItemTile extends StatefulWidget {
  final BrowserItem item;
  final int refreshNonce;
  final bool isHighlighted;
  final BrowserSettings browserSettings;
  final VoidCallback onTap;

  const _ListItemTile({
    required this.item,
    required this.refreshNonce,
    required this.isHighlighted,
    required this.browserSettings,
    required this.onTap,
  });

  @override
  State<_ListItemTile> createState() => _ListItemTileState();
}

class _ListItemTileState extends State<_ListItemTile> {
  int _localNonce = 0;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: widget.onTap,
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: 10,
          vertical: widget.browserSettings.listVerticalPadding,
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            _VideoThumbnailBox(
              item: widget.item,
              refreshNonce: widget.refreshNonce,
              width: widget.browserSettings.listThumbWidth,
              height: widget.browserSettings.listThumbHeight,
              onLoaded: () {
                if (mounted) setState(() => _localNonce++);
              },
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    widget.item.name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13.5,
                      height: 1.2,
                      color: widget.isHighlighted
                          ? Theme.of(context).colorScheme.primary
                          : null,
                      fontWeight: widget.isHighlighted
                          ? FontWeight.bold
                          : FontWeight.normal,
                    ),
                  ),
                  const SizedBox(height: 3),
                  _MediaMetaSubtitle(
                    item: widget.item,
                    refreshNonce: widget.refreshNonce + _localNonce,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _GridItemCard extends StatefulWidget {
  final BrowserItem item;
  final int refreshNonce;
  final bool isHighlighted;
  final bool isBookshelf;
  final VoidCallback onTap;

  const _GridItemCard({
    required this.item,
    required this.refreshNonce,
    required this.isHighlighted,
    this.isBookshelf = false,
    required this.onTap,
  });

  @override
  State<_GridItemCard> createState() => _GridItemCardState();
}

class _GridItemCardState extends State<_GridItemCard> {
  int _localNonce = 0;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: widget.onTap,
      child: Card(
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.all(5),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: _VideoThumbnailBox(
                  item: widget.item,
                  refreshNonce: widget.refreshNonce,
                  width: double.infinity,
                  height: double.infinity,
                  imageFit:
                      widget.isBookshelf ? BoxFit.contain : BoxFit.cover,
                  onLoaded: () {
                    if (mounted) setState(() => _localNonce++);
                  },
                ),
              ),
              const SizedBox(height: 4),
              Text(
                widget.item.name,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: widget.isBookshelf ? 12 : 13,
                  height: 1.2,
                  color: widget.isHighlighted
                      ? Theme.of(context).colorScheme.primary
                      : null,
                  fontWeight:
                      widget.isHighlighted ? FontWeight.bold : FontWeight.normal,
                ),
              ),
              const SizedBox(height: 2),
              _MediaMetaSubtitle(
                item: widget.item,
                refreshNonce: widget.refreshNonce + _localNonce,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
