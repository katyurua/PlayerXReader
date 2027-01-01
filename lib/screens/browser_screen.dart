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

part 'browser_screen_data.dart';
part 'browser_screen_actions.dart';
part 'browser_screen_widgets.dart';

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
    } catch (e) {
      debugPrint('[BROWSER_SCREEN] 捕获异常(L53): $e');
    }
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


  void _setState(VoidCallback fn) => setState(fn);
}

