import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import '../models/browser_item.dart';
import '../models/gesture_settings.dart';
import '../models/playback_settings.dart';
import '../models/smb_server.dart';
import '../services/smb_service.dart';
import '../services/thumbnail_service.dart';
import 'player_screen.dart';

enum _SortMode { name, size, date }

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
  final List<String> _history = [];
  List<BrowserItem> _items = [];
  bool _loading = true;
  String? _error;
  bool _isGrid = false;
  _SortMode _sortMode = _SortMode.name;

  @override
  void initState() {
    super.initState();
    _currentPath = widget.initialPath;
    _loadDirectory();
  }

  @override
  void dispose() {
    ThumbnailService.instance.cancelPending();
    super.dispose();
  }

  Future<void> _loadDirectory() async {
    ThumbnailService.instance.cancelPending();
    setState(() {
      _loading = true;
      _error = null;
    });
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
          if (item.isDirectory || item.isVideo) {
            loaded.add(item);
          }
        }
      } else {
        loaded = await SmbService.instance.listDirectory(
          widget.smbServer!,
          _currentPath,
        );
      }
      _sortItems(loaded);
      if (mounted) {
        setState(() {
          _items = loaded;
          _loading = false;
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

  void _openItem(BrowserItem item) {
    if (item.isDirectory) {
      _history.add(_currentPath);
      _currentPath = item.path;
      _loadDirectory();
      return;
    }

    final playlist = _items.where((e) => e.isVideo).toList();
    final idx = playlist.indexWhere((e) => e.path == item.path);
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => PlayerScreen(
          playlist: playlist,
          initialIndex: idx >= 0 ? idx : 0,
        ),
      ),
    );
  }

  Future<bool> _handleBack() async {
    if (_history.isNotEmpty) {
      _currentPath = _history.removeLast();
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
                _currentPath.isEmpty ? '/' : _currentPath,
                style: Theme.of(context).textTheme.bodySmall,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
          actions: [
            IconButton(
              icon: Icon(_isGrid ? Icons.view_list_rounded : Icons.grid_view_rounded),
              tooltip: '切换视图',
              onPressed: () => setState(() => _isGrid = !_isGrid),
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
              FilledButton(onPressed: _loadDirectory, child: const Text('重试')),
            ],
          ),
        ),
      );
    }
    if (_items.isEmpty) {
      return RefreshIndicator(
        onRefresh: _loadDirectory,
        child: ListView(
          children: const [
            SizedBox(height: 160),
            Center(child: Text('当前目录没有文件夹或视频')),
          ],
        ),
      );
    }

    return RefreshIndicator(
      onRefresh: _loadDirectory,
      child: _isGrid
          ? GridView.builder(
              padding: const EdgeInsets.all(12),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 2,
                crossAxisSpacing: 10,
                mainAxisSpacing: 10,
                childAspectRatio: 1.05,
              ),
              itemCount: _items.length,
              itemBuilder: (_, i) => _GridItemCard(
                item: _items[i],
                onTap: () => _openItem(_items[i]),
              ),
            )
          : ListView.separated(
              itemCount: _items.length,
              separatorBuilder: (_, __) => const Divider(height: 1),
              itemBuilder: (_, i) => _ListItemTile(
                item: _items[i],
                onTap: () => _openItem(_items[i]),
              ),
            ),
    );
  }
}

class _VideoThumbnailBox extends StatefulWidget {
  final BrowserItem item;
  final double width;
  final double height;

  const _VideoThumbnailBox({
    required this.item,
    required this.width,
    required this.height,
  });

  @override
  State<_VideoThumbnailBox> createState() => _VideoThumbnailBoxState();
}

class _VideoThumbnailBoxState extends State<_VideoThumbnailBox> {
  Future<Uint8List?>? _future;

  @override
  void initState() {
    super.initState();
    if (widget.item.isVideo) {
      _future = ThumbnailService.instance.getThumbnail(widget.item, generation: ThumbnailService.instance.currentGeneration);
    }
  }

  @override
  void didUpdateWidget(covariant _VideoThumbnailBox oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.item.cacheKey != widget.item.cacheKey) {
      _future = widget.item.isVideo
          ? ThumbnailService.instance.getThumbnail(widget.item)
          : null;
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
              return Stack(
                fit: StackFit.expand,
                children: [
                  Image.memory(data, fit: BoxFit.cover),
                  const Center(
                    child: Icon(
                      Icons.play_circle_outline_rounded,
                      color: Colors.white70,
                      size: 28,
                    ),
                  ),
                ],
              );
            }
            return const Center(
              child: Icon(Icons.movie_outlined, color: Colors.white54, size: 28),
            );
          },
        ),
      ),
    );
  }
}

class _ListItemTile extends StatelessWidget {
  final BrowserItem item;
  final VoidCallback onTap;

  const _ListItemTile({required this.item, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
      leading: _VideoThumbnailBox(item: item, width: 96, height: 56),
      title: Text(
        item.name,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: 14),
      ),
      subtitle: item.isDirectory
          ? const Text('文件夹', style: TextStyle(fontSize: 12))
          : Text(item.formattedSize, style: const TextStyle(fontSize: 12)),
      onTap: onTap,
    );
  }
}

class _GridItemCard extends StatelessWidget {
  final BrowserItem item;
  final VoidCallback onTap;

  const _GridItemCard({required this.item, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: Card(
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.all(8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: _VideoThumbnailBox(
                  item: item,
                  width: double.infinity,
                  height: double.infinity,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                item.name,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 13),
              ),
              if (!item.isDirectory)
                Text(
                  item.formattedSize,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
            ],
          ),
        ),
      ),
    );
  }
}
