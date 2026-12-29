import 'package:flutter/material.dart';

import '../../l10n/l10n_ext.dart';
import '../../services/album_folder_cover_service.dart';
import '../../services/comic_cover_index_store.dart';
import '../../services/music_cache_service.dart';
import '../../services/netease_lyric_service.dart';
import '../../services/seek_preview_service.dart';
import '../../services/smb_stream_proxy.dart';
import '../../services/streaming_zip_reader.dart';
import '../../services/thumbnail_service.dart';

/// 统一缓存管理面板：汇总应用全部磁盘缓存并支持按项统计与清理。
class CacheManagerScreen extends StatefulWidget {
  const CacheManagerScreen({super.key});

  @override
  State<CacheManagerScreen> createState() => _CacheManagerScreenState();
}

class _CacheEntry {
  final String id;
  final IconData icon;
  final String title;
  final String subtitle;
  final bool destructiveWarning;
  int bytes;
  bool selected;

  _CacheEntry({
    required this.id,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.bytes,
    required this.selected,
    this.destructiveWarning = false,
  });
}

class _CacheManagerScreenState extends State<CacheManagerScreen> {
  bool _loading = true;
  bool _clearing = false;
  List<_CacheEntry> _entries = [];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _refreshStats());
  }

  String _fmtBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  Future<void> _refreshStats() async {
    if (!mounted) return;
    setState(() => _loading = true);
    final l = context.l10n;

    final results = await Future.wait<int>([
      ThumbnailService.instance.getThumbnailCacheBytes(),
      Future.value(SmbStreamProxy.instance.estimatedCacheBytes),
      StreamingZipReader.getDiskCacheBytes(),
      SeekPreviewService.getDiskCacheBytes(),
      AlbumFolderCoverService.instance.getDiskCacheBytes(),
      NeteaseLyricService.instance.getCacheStats().then((s) => s.totalBytes),
      ComicCoverIndexStore.instance.getDiskCacheBytes(),
      MusicCacheService.instance.getTotalCacheBytes(),
    ]);

    if (!mounted) return;
    setState(() {
      _entries = [
        _CacheEntry(
          id: 'thumb',
          icon: Icons.image_outlined,
          title: l.thumbCache,
          subtitle: l.cacheDescThumb,
          bytes: results[0],
          selected: true,
        ),
        _CacheEntry(
          id: 'video',
          icon: Icons.movie_outlined,
          title: l.videoCache,
          subtitle: l.cacheDescVideo,
          bytes: results[1],
          selected: true,
        ),
        _CacheEntry(
          id: 'comic',
          icon: Icons.menu_book_outlined,
          title: l.comicDiskCache,
          subtitle: l.cacheDescComic,
          bytes: results[2],
          selected: true,
        ),
        _CacheEntry(
          id: 'preview',
          icon: Icons.view_carousel_outlined,
          title: l.previewDiskCache,
          subtitle: l.cacheDescPreview,
          bytes: results[3],
          selected: true,
        ),
        _CacheEntry(
          id: 'album_cover',
          icon: Icons.album_outlined,
          title: l.cacheAlbumFolderCover,
          subtitle: l.cacheDescAlbumFolderCover,
          bytes: results[4],
          selected: true,
        ),
        _CacheEntry(
          id: 'lyrics',
          icon: Icons.lyrics_outlined,
          title: l.cacheLyrics,
          subtitle: l.cacheDescLyrics,
          bytes: results[5],
          selected: false,
        ),
        _CacheEntry(
          id: 'comic_index',
          icon: Icons.bookmark_border_rounded,
          title: l.cacheComicIndex,
          subtitle: l.cacheDescComicIndex,
          bytes: results[6],
          selected: true,
        ),
        _CacheEntry(
          id: 'offline_music',
          icon: Icons.download_done_rounded,
          title: l.cacheOfflineMusic,
          subtitle: l.cacheDescOfflineMusic,
          bytes: results[7],
          selected: false,
          destructiveWarning: true,
        ),
      ];
      _loading = false;
    });
  }

  Future<void> _clearById(String id) async {
    switch (id) {
      case 'thumb':
        await ThumbnailService.instance.clearThumbnailCache();
        break;
      case 'video':
        SmbStreamProxy.instance.clearVideoCache();
        break;
      case 'comic':
        await StreamingZipReader.clearDiskCache();
        break;
      case 'preview':
        await SeekPreviewService.clearDiskCache();
        break;
      case 'album_cover':
        await AlbumFolderCoverService.instance.clearDiskCache();
        break;
      case 'lyrics':
        await NeteaseLyricService.instance.clearAllCache();
        break;
      case 'comic_index':
        await ComicCoverIndexStore.instance.clearDiskCache();
        break;
      case 'offline_music':
        final albums = await MusicCacheService.instance.listCachedAlbums();
        await MusicCacheService.instance
            .deleteAlbums(albums.map((a) => a.albumId).toList());
        break;
    }
  }

  Future<void> _clearSelected() async {
    final chosen = _entries.where((e) => e.selected && e.bytes > 0).toList();
    if (chosen.isEmpty) return;

    final hasOffline = chosen.any((e) => e.destructiveWarning);
    if (hasOffline) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(ctx.l10n.clearCacheTitle),
          content: Text(ctx.l10n.cacheOfflineMusicWarning),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(ctx.l10n.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(ctx.l10n.clear),
            ),
          ],
        ),
      );
      if (ok != true) return;
    }

    setState(() => _clearing = true);
    for (final entry in chosen) {
      await _clearById(entry.id);
    }
    if (!mounted) return;
    setState(() => _clearing = false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(context.l10n.clearedSelectedCache)),
    );
    await _refreshStats();
  }

  Future<void> _clearSingle(_CacheEntry entry) async {
    if (entry.destructiveWarning) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(entry.title),
          content: Text(ctx.l10n.cacheOfflineMusicWarning),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(ctx.l10n.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(ctx.l10n.clear),
            ),
          ],
        ),
      );
      if (ok != true) return;
    }
    setState(() => _clearing = true);
    await _clearById(entry.id);
    if (!mounted) return;
    setState(() => _clearing = false);
    await _refreshStats();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final totalBytes = _entries.fold<int>(0, (sum, e) => sum + e.bytes);
    final selectedBytes = _entries
        .where((e) => e.selected)
        .fold<int>(0, (sum, e) => sum + e.bytes);

    return Scaffold(
      appBar: AppBar(
        title: Text(l.cacheManagerTitle),
        actions: [
          IconButton(
            onPressed: (_loading || _clearing) ? null : _refreshStats,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                l.cacheTotalLabel,
                                style: Theme.of(context).textTheme.bodySmall,
                              ),
                              const SizedBox(height: 4),
                              Text(
                                _fmtBytes(totalBytes),
                                style: Theme.of(context)
                                    .textTheme
                                    .headlineSmall
                                    ?.copyWith(fontWeight: FontWeight.w700),
                              ),
                            ],
                          ),
                        ),
                        FilledButton.icon(
                          onPressed: (_clearing || selectedBytes == 0)
                              ? null
                              : _clearSelected,
                          icon: const Icon(Icons.cleaning_services_outlined),
                          label: Text(
                            '${l.cacheClearSelected} (${_fmtBytes(selectedBytes)})',
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Card(
                  child: Column(
                    children: [
                      for (int i = 0; i < _entries.length; i++) ...[
                        if (i > 0) const Divider(height: 1),
                        CheckboxListTile(
                          controlAffinity: ListTileControlAffinity.leading,
                          value: _entries[i].selected,
                          onChanged: _clearing
                              ? null
                              : (v) => setState(
                                    () => _entries[i].selected = v ?? false,
                                  ),
                          title: Row(
                            children: [
                              Icon(_entries[i].icon, size: 18),
                              const SizedBox(width: 8),
                              Expanded(child: Text(_entries[i].title)),
                              Text(
                                _fmtBytes(_entries[i].bytes),
                                style: Theme.of(context)
                                    .textTheme
                                    .bodySmall
                                    ?.copyWith(fontWeight: FontWeight.w600),
                              ),
                            ],
                          ),
                          subtitle: Padding(
                            padding: const EdgeInsets.only(top: 2),
                            child: Text(_entries[i].subtitle),
                          ),
                          secondary: IconButton(
                            tooltip: l.clear,
                            onPressed: (_clearing || _entries[i].bytes == 0)
                                ? null
                                : () => _clearSingle(_entries[i]),
                            icon: const Icon(Icons.delete_outline_rounded),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
    );
  }
}
