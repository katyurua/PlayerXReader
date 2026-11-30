import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import '../models/browser_item.dart';
import '../models/browser_settings.dart';
import '../models/smb_server.dart';
import '../services/media_history_service.dart';
import '../services/smb_service.dart';
import '../services/app_logger.dart';
import 'package:flutter/services.dart';
import '../services/app_logger.dart';
import '../services/streaming_zip_reader.dart';
import '../services/streaming_zip_reader.dart';
import '../services/thumbnail_service.dart';
import 'comic_reader_screen.dart';
import 'player_screen.dart';

enum _SortMode { name, size, date }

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
  _SortMode _sortMode = _SortMode.name;
  int _refreshNonce = 0;
  String? _latestPlayedKey;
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
      _sortItems(loaded);
      await StreamingZipReader.preloadNonComicFlags(loaded);
      if (isRefresh) {
        await ThumbnailService.instance.clearBrokenForItems(loaded);
      }
      final latestKey = await MediaHistoryService.instance.getLatestPlayedKey(
        loaded.where((e) => e.isPlayableMedia).map((e) => e.cacheKey),
      );
      if (mounted) {
        setState(() {
          _items = loaded;
          _latestPlayedKey = latestKey;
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

  void _sortItems(List<BrowserItem> list) {
    list.sort((a, b) {
      if (a.isDirectory != b.isDirectory) {
        return a.isDirectory ? -1 : 1;
      }
      switch (_sortMode) {
        case _SortMode.name:
          return a.name.toLowerCase().compareTo(b.name.toLowerCase());
        case _SortMode.size:
          return b.size.compareTo(a.size);
        case _SortMode.date:
          final ad = a.modified ?? DateTime(1970);
          final bd = b.modified ?? DateTime(1970);
          return bd.compareTo(ad);
      }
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
      if (mounted) {
        setState(() {
          _latestPlayedKey = latestKey;
          _refreshNonce++;
        });
      }
    }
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
            PopupMenuButton<_SortMode>(
              icon: const Icon(Icons.sort_rounded),
              onSelected: (mode) {
                setState(() {
                  _sortMode = mode;
                  _sortItems(_items);
                });
              },
              itemBuilder: (_) => const [
                PopupMenuItem(value: _SortMode.name, child: Text('按名称排序')),
                PopupMenuItem(value: _SortMode.size, child: Text('按大小排序')),
                PopupMenuItem(value: _SortMode.date, child: Text('按修改时间排序')),
              ],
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
                isHighlighted: _items[i].cacheKey == _latestPlayedKey,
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
                    isHighlighted: _items[i].cacheKey == _latestPlayedKey,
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
                    isHighlighted: _items[i].cacheKey == _latestPlayedKey,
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
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(widget.item.formattedSize, style: const TextStyle(fontSize: 12)),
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
