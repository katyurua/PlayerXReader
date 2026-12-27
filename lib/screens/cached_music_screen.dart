import 'dart:io';

import 'package:flutter/material.dart';

import '../l10n/l10n_ext.dart';
import '../models/browser_item.dart';
import '../services/music_cache_service.dart';
import 'browser_screen.dart';

/// 【缓存的音乐】管理页面：
/// - 显示当前缓存总大小与专辑数量
/// - 实时展示正在进行的转码任务进度并支持取消
/// - 支持点击进入本地专辑目录播放
/// - 支持长按多选删除与单条删除
class CachedMusicScreen extends StatefulWidget {
  const CachedMusicScreen({super.key});

  @override
  State<CachedMusicScreen> createState() => _CachedMusicScreenState();
}

class _CachedMusicScreenState extends State<CachedMusicScreen> {
  List<CachedAlbumInfo> _albums = [];
  int _totalBytes = 0;
  bool _loading = true;
  bool _selecting = false;
  final Set<String> _selectedIds = {};

  @override
  void initState() {
    super.initState();
    MusicCacheService.instance.cacheVersion.addListener(_onCacheChanged);
    _load();
  }

  @override
  void dispose() {
    MusicCacheService.instance.cacheVersion.removeListener(_onCacheChanged);
    super.dispose();
  }

  void _onCacheChanged() {
    if (mounted) _load();
  }

  Future<void> _load() async {
    final list = await MusicCacheService.instance.listCachedAlbums();
    final total = list.fold<int>(0, (sum, a) => sum + a.totalBytes);
    if (!mounted) return;
    setState(() {
      _albums = list;
      _totalBytes = total;
      _loading = false;
      _selectedIds.removeWhere((id) => !_albums.any((a) => a.albumId == id));
      if (_albums.isEmpty) _selecting = false;
    });
  }

  Future<void> _confirmAndDelete(List<String> ids) async {
    if (ids.isEmpty) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(context.l10n.cachedMusicDeleteTitle),
        content: Text(
          ids.length == 1
              ? context.l10n.cachedMusicDeleteOneSub
              : context.l10n.cachedMusicDeleteMultiSub(ids.length),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(MaterialLocalizations.of(ctx).cancelButtonLabel),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(context.l10n.deleteSelected),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await MusicCacheService.instance.deleteAlbums(ids);
    await _load();
  }

  Future<void> _openAlbum(CachedAlbumInfo album) async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => BrowserScreen(
          title: album.title,
          sourceType: MediaSourceType.local,
          initialPath: album.dirPath,
        ),
      ),
    );
    _load();
  }

  Widget _buildActiveTaskCard(MusicCacheTaskState state) {
    if (!state.running) return const SizedBox.shrink();
    final ratio = state.total > 0 ? state.progressRatio : null;
    return Card(
      margin: const EdgeInsets.fromLTRB(12, 12, 12, 4),
      color: Theme.of(context).colorScheme.primaryContainer.withValues(alpha: 0.45),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    state.albumTitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                ),
                TextButton(
                  onPressed: MusicCacheService.instance.cancelCurrentTask,
                  child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              state.total > 0
                  ? '${state.phase} (${state.completed}/${state.total})'
                  : state.phase,
              style: const TextStyle(fontSize: 12),
            ),
            if (state.currentFile.isNotEmpty) ...[
              const SizedBox(height: 2),
              Text(
                state.currentFile,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ],
            const SizedBox(height: 8),
            LinearProgressIndicator(value: ratio),
          ],
        ),
      ),
    );
  }

  Widget _buildSummaryBar() {
    final sizeStr = MusicCacheService.formatBytes(_totalBytes);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHighest.withValues(alpha: 0.5),
        border: Border(
          bottom: BorderSide(
            color: Theme.of(context).dividerColor.withValues(alpha: 0.4),
          ),
        ),
      ),
      child: Row(
        children: [
          const Icon(Icons.storage_rounded, size: 18),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              context.l10n.cachedMusicSummary(_albums.length, sizeStr),
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCoverThumb(CachedAlbumInfo album) {
    final cover = album.coverPath;
    if (cover != null && cover.isNotEmpty) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: Image.file(
          File(cover),
          width: 52,
          height: 52,
          cacheWidth: 128,
          fit: BoxFit.cover,
          errorBuilder: (_, __, ___) => _fallbackIcon(),
        ),
      );
    }
    return _fallbackIcon();
  }

  Widget _fallbackIcon() {
    return Container(
      width: 52,
      height: 52,
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(8),
      ),
      child: const Icon(Icons.album_rounded, color: Color(0xFF4F8EF7), size: 28),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(
          _selecting
              ? '已选 ${_selectedIds.length} 项'
              : context.l10n.cachedMusicTitle,
        ),
        actions: [
          if (_selecting) ...[
            IconButton(
              icon: Icon(
                _selectedIds.length == _albums.length
                    ? Icons.deselect
                    : Icons.select_all,
              ),
              tooltip: _selectedIds.length == _albums.length ? '取消全选' : '全选',
              onPressed: () {
                setState(() {
                  if (_selectedIds.length == _albums.length) {
                    _selectedIds.clear();
                  } else {
                    _selectedIds.addAll(_albums.map((e) => e.albumId));
                  }
                });
              },
            ),
            IconButton(
              icon: const Icon(Icons.delete_outline_rounded),
              tooltip: context.l10n.deleteSelected,
              onPressed: _selectedIds.isEmpty
                  ? null
                  : () => _confirmAndDelete(_selectedIds.toList()),
            ),
            IconButton(
              icon: const Icon(Icons.close_rounded),
              tooltip: context.l10n.exitMultiSelect,
              onPressed: () => setState(() {
                _selecting = false;
                _selectedIds.clear();
              }),
            ),
          ] else if (_albums.isNotEmpty) ...[
            IconButton(
              icon: const Icon(Icons.checklist_rounded),
              tooltip: context.l10n.multiSelectDelete,
              onPressed: () => setState(() => _selecting = true),
            ),
          ],
        ],
      ),
      body: Column(
        children: [
          _buildSummaryBar(),
          ValueListenableBuilder<MusicCacheTaskState>(
            valueListenable: MusicCacheService.instance.taskState,
            builder: (_, state, __) => _buildActiveTaskCard(state),
          ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _albums.isEmpty
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Text(
                            context.l10n.cachedMusicEmpty,
                            textAlign: TextAlign.center,
                          ),
                        ),
                      )
                    : ListView.separated(
                        itemCount: _albums.length,
                        separatorBuilder: (_, __) => const Divider(height: 1),
                        itemBuilder: (_, i) {
                          final a = _albums[i];
                          final checked = _selectedIds.contains(a.albumId);
                          final sizeStr =
                              MusicCacheService.formatBytes(a.totalBytes);
                          final cueTag = a.fromCue ? ' · CUE' : '';
                          final subtitle =
                              '本地 · 缓存 · Opus ${a.bitrateKbps}k · ${a.trackCount} 首$cueTag · $sizeStr';
                          return ListTile(
                            leading: _selecting
                                ? Checkbox(
                                    value: checked,
                                    onChanged: (v) {
                                      setState(() {
                                        if (v == true) {
                                          _selectedIds.add(a.albumId);
                                        } else {
                                          _selectedIds.remove(a.albumId);
                                        }
                                      });
                                    },
                                  )
                                : _buildCoverThumb(a),
                            title: Text(
                              a.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            subtitle: Text(
                              subtitle,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 12),
                            ),
                            trailing: _selecting
                                ? null
                                : IconButton(
                                    icon: const Icon(Icons.delete_outline,
                                        size: 20),
                                    tooltip: context.l10n.deleteRecord,
                                    onPressed: () =>
                                        _confirmAndDelete([a.albumId]),
                                  ),
                            onLongPress: () {
                              setState(() {
                                _selecting = true;
                                _selectedIds.add(a.albumId);
                              });
                            },
                            onTap: () {
                              if (_selecting) {
                                setState(() {
                                  if (checked) {
                                    _selectedIds.remove(a.albumId);
                                  } else {
                                    _selectedIds.add(a.albumId);
                                  }
                                });
                              } else {
                                _openAlbum(a);
                              }
                            },
                          );
                        },
                      ),
          ),
        ],
      ),
    );
  }
}
