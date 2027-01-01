import 'dart:io';

import 'package:flutter/material.dart';
import '../l10n/l10n_ext.dart';
import '../models/browser_item.dart';
import '../services/app_database.dart';
import '../services/media_history_service.dart';
import '../services/mini_audio_player_service.dart';
import '../services/music_cache_service.dart';
import '../services/remote_server_repository.dart';
import 'audio_player_screen.dart';
import 'browser_screen.dart';
import 'player_screen.dart';

String _fmtHistoryTime(int ms) {
  if (ms <= 0) return '';
  final dt = DateTime.fromMillisecondsSinceEpoch(ms).toLocal();
  final m = dt.month.toString().padLeft(2, '0');
  final d = dt.day.toString().padLeft(2, '0');
  final hh = dt.hour.toString().padLeft(2, '0');
  final mm = dt.minute.toString().padLeft(2, '0');
  return '$m-$d $hh:$mm';
}

/// 【最近访问】页面：展示最近访问过的目录路径，支持点击直达、单条删除与多选批量删除。
class RecentVisitsScreen extends StatefulWidget {
  const RecentVisitsScreen({super.key});

  @override
  State<RecentVisitsScreen> createState() => _RecentVisitsScreenState();
}

class _RecentVisitsScreenState extends State<RecentVisitsScreen> {
  List<RecentVisitRecord> _records = [];
  bool _loading = true;
  bool _selecting = false;
  final Set<String> _selectedKeys = {};

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    await MusicCacheService.instance.ensureRootInitialized();
    final list = await AppDatabase.instance.getRecentVisits();
    if (mounted) {
      setState(() {
        _records = list;
        _loading = false;
        _selectedKeys.removeWhere(
          (k) => !_records.any((r) => r.visitKey == k),
        );
        if (_records.isEmpty) _selecting = false;
      });
    }
  }

  Future<void> _deleteKeys(List<String> keys) async {
    if (keys.isEmpty) return;
    await AppDatabase.instance.deleteRecentVisits(keys);
    await _load();
  }

  Future<void> _openVisit(RecentVisitRecord r) async {
    if (r.sourceType == 'local') {
      await Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => BrowserScreen(
            title: r.title.isEmpty ? context.l10n.localFilesTitle : r.title,
            sourceType: MediaSourceType.local,
            initialPath: r.dirPath.isEmpty ? '/storage/emulated/0' : r.dirPath,
          ),
        ),
      );
      _load();
      return;
    }

    final server = await RemoteServerRepository.instance.resolveServer(r.smbServerId, r.smbShare);
    if (!mounted) return;
    if (server == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(context.l10n.serverNotFound)),
      );
      return;
    }
    RemoteServerRepository.instance.prepareForUse(server);
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => BrowserScreen(
          title: server.isWebDav || server.share.isEmpty
              ? server.name
              : '${server.name} (${server.share})',
          sourceType:
              server.isWebDav ? MediaSourceType.webdav : MediaSourceType.smb,
          initialPath: r.dirPath,
          smbServer: server,
        ),
      ),
    );
    _load();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(
          _selecting ? context.l10n.selectedCount(_selectedKeys.length) : context.l10n.recentVisits,
        ),
        actions: [
          if (_selecting) ...[
            IconButton(
              icon: Icon(
                _selectedKeys.length == _records.length
                    ? Icons.deselect
                    : Icons.select_all,
              ),
              tooltip: _selectedKeys.length == _records.length ? context.l10n.deselectAll : context.l10n.selectAll,
              onPressed: () {
                setState(() {
                  if (_selectedKeys.length == _records.length) {
                    _selectedKeys.clear();
                  } else {
                    _selectedKeys.addAll(_records.map((e) => e.visitKey));
                  }
                });
              },
            ),
            IconButton(
              icon: const Icon(Icons.delete_outline_rounded),
              tooltip: context.l10n.deleteSelected,
              onPressed: _selectedKeys.isEmpty
                  ? null
                  : () => _deleteKeys(_selectedKeys.toList()),
            ),
            IconButton(
              icon: const Icon(Icons.close_rounded),
              tooltip: context.l10n.exitMultiSelect,
              onPressed: () => setState(() {
                _selecting = false;
                _selectedKeys.clear();
              }),
            ),
          ] else if (_records.isNotEmpty) ...[
            IconButton(
              icon: const Icon(Icons.checklist_rounded),
              tooltip: context.l10n.multiSelectDelete,
              onPressed: () => setState(() => _selecting = true),
            ),
          ],
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _records.isEmpty
              ? Center(child: Text(context.l10n.noRecentVisits))
              : ListView.separated(
                  itemCount: _records.length,
                  separatorBuilder: (_, __) => const Divider(height: 1),
                  itemBuilder: (_, i) {
                    final r = _records[i];
                    final checked = _selectedKeys.contains(r.visitKey);
                    final isSmb = r.sourceType == 'smb';
                    final isWebDav = r.sourceType == 'webdav';
                    final displayPath = isWebDav
                        ? (r.dirPath.isEmpty ? '/' : '/${r.dirPath}')
                        : isSmb
                            ? '/${r.smbShare ?? ''}${r.dirPath.isEmpty ? '' : '/${r.dirPath}'}'
                            : r.dirPath;
                    final isCachedLocal = !isWebDav &&
                        !isSmb &&
                        MusicCacheService.instance.isCachedMusicPath(r.dirPath);
                    final sourceLabel = isWebDav
                        ? 'WebDAV'
                        : (isSmb ? 'SMB' : (isCachedLocal ? context.l10n.localCachedTag : context.l10n.localTag));
                    return ListTile(
                      leading: _selecting
                          ? Checkbox(
                              value: checked,
                              onChanged: (v) {
                                setState(() {
                                  if (v == true) {
                                    _selectedKeys.add(r.visitKey);
                                  } else {
                                    _selectedKeys.remove(r.visitKey);
                                  }
                                });
                              },
                            )
                          : Icon(
                              isWebDav
                                  ? Icons.cloud_outlined
                                  : isSmb
                                      ? Icons.folder_shared_rounded
                                      : Icons.folder_rounded,
                              color: Theme.of(context).brightness ==
                                      Brightness.dark
                                  ? const Color(0xFFFFC857)
                                  : const Color(0xFFD99400),
                            ),
                      title: Text(
                        r.title.isEmpty ? displayPath : r.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        '$sourceLabel · $displayPath · ${_fmtHistoryTime(r.visitedAt)}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 12),
                      ),
                      trailing: _selecting
                          ? null
                          : IconButton(
                              icon: const Icon(Icons.delete_outline, size: 20),
                              tooltip: context.l10n.deleteRecord,
                              onPressed: () => _deleteKeys([r.visitKey]),
                            ),
                      onLongPress: () {
                        setState(() {
                          _selecting = true;
                          _selectedKeys.add(r.visitKey);
                        });
                      },
                      onTap: () {
                        if (_selecting) {
                          setState(() {
                            if (checked) {
                              _selectedKeys.remove(r.visitKey);
                            } else {
                              _selectedKeys.add(r.visitKey);
                            }
                          });
                        } else {
                          _openVisit(r);
                        }
                      },
                    );
                  },
                ),
    );
  }
}

/// 【最近播放】页面：展示最近播放过的视频/音频记录，支持点击续播、单条删除与多选批量删除。
class RecentPlaybackScreen extends StatefulWidget {
  const RecentPlaybackScreen({super.key});

  @override
  State<RecentPlaybackScreen> createState() => _RecentPlaybackScreenState();
}

class _RecentPlaybackScreenState extends State<RecentPlaybackScreen> {
  List<RecentPlayRecord> _records = [];
  bool _loading = true;
  bool _selecting = false;
  final Set<String> _selectedKeys = {};

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    await MusicCacheService.instance.ensureRootInitialized();
    final list = await MediaHistoryService.instance.getRecentPlayedList();
    if (mounted) {
      setState(() {
        _records = list;
        _loading = false;
        _selectedKeys.removeWhere(
          (k) => !_records.any((r) => r.cacheKey == k),
        );
        if (_records.isEmpty) _selecting = false;
      });
    }
  }

  Future<void> _deleteKeys(List<String> keys) async {
    if (keys.isEmpty) return;
    await MediaHistoryService.instance.deleteHistoryRecords(keys);
    await _load();
  }

  Future<void> _playRecord(RecentPlayRecord r) async {
    final isSmb = r.sourceType == 'smb';
    final isWebDav = r.sourceType == 'webdav';
    String? activeServerId = r.smbServerId;
    MediaSourceType srcType = MediaSourceType.local;
    if (isSmb || isWebDav) {
      final server = await RemoteServerRepository.instance.resolveServer(r.smbServerId, r.smbShare);
      if (!mounted) return;
      if (server == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(context.l10n.serverNotFoundPlay)),
        );
        return;
      }
      RemoteServerRepository.instance.prepareForUse(server);
      srcType = server.isWebDav ? MediaSourceType.webdav : MediaSourceType.smb;
      activeServerId = server.id;
    }

    final item = BrowserItem(
      name: r.itemName.isEmpty ? r.itemPath.split('/').last : r.itemName,
      path: r.itemPath,
      isDirectory: false,
      size: r.fileSize,
      sourceType: srcType,
      smbServerId: activeServerId,
    );
    final isAndroidAudio = item.isAudio && Platform.isAndroid;
    Widget buildTarget(BuildContext _) => isAndroidAudio
        ? (() {
            final miniState = MiniAudioPlayerService.instance.state.value;
            if (MiniAudioPlayerService.instance.hasActiveSession &&
                miniState != null &&
                miniState.item.cacheKey == item.cacheKey) {
              final payload = MiniAudioPlayerService.instance.detachForResume();
              if (payload != null) {
                return AudioPlayerScreen(
                  playlist: payload.playlist,
                  initialIndex: payload.currentIndex,
                  directoryItems: payload.directoryItems,
                  resumeAudio: payload,
                );
              }
            }
            return AudioPlayerScreen(playlist: [item], initialIndex: 0);
          })()
        : PlayerScreen(playlist: [item], initialIndex: 0);
    await Navigator.of(context, rootNavigator: true).push(
      isAndroidAudio
          ? MaterialPageRoute(builder: buildTarget)
          : PageRouteBuilder(
              transitionDuration: const Duration(milliseconds: 150),
              reverseTransitionDuration: Duration.zero,
              pageBuilder: (ctx, __, ___) => buildTarget(ctx),
              transitionsBuilder: (_, animation, __, child) =>
                  FadeTransition(opacity: animation, child: child),
            ),
    );
    _load();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(
          _selecting ? context.l10n.selectedCount(_selectedKeys.length) : context.l10n.recentPlays,
        ),
        actions: [
          if (_selecting) ...[
            IconButton(
              icon: Icon(
                _selectedKeys.length == _records.length
                    ? Icons.deselect
                    : Icons.select_all,
              ),
              tooltip: _selectedKeys.length == _records.length ? context.l10n.deselectAll : context.l10n.selectAll,
              onPressed: () {
                setState(() {
                  if (_selectedKeys.length == _records.length) {
                    _selectedKeys.clear();
                  } else {
                    _selectedKeys.addAll(_records.map((e) => e.cacheKey));
                  }
                });
              },
            ),
            IconButton(
              icon: const Icon(Icons.delete_outline_rounded),
              tooltip: context.l10n.deleteSelected,
              onPressed: _selectedKeys.isEmpty
                  ? null
                  : () => _deleteKeys(_selectedKeys.toList()),
            ),
            IconButton(
              icon: const Icon(Icons.close_rounded),
              tooltip: context.l10n.exitMultiSelect,
              onPressed: () => setState(() {
                _selecting = false;
                _selectedKeys.clear();
              }),
            ),
          ] else if (_records.isNotEmpty) ...[
            IconButton(
              icon: const Icon(Icons.checklist_rounded),
              tooltip: context.l10n.multiSelectDelete,
              onPressed: () => setState(() => _selecting = true),
            ),
          ],
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _records.isEmpty
              ? Center(child: Text(context.l10n.noRecentPlays))
              : ListView.separated(
                  itemCount: _records.length,
                  separatorBuilder: (_, __) => const Divider(height: 1),
                  itemBuilder: (_, i) {
                    final r = _records[i];
                    final checked = _selectedKeys.contains(r.cacheKey);
                    final isSmb = r.sourceType == 'smb';
                    final isWebDav = r.sourceType == 'webdav';
                    final progressStr = MediaProgress(
                      positionMs: r.positionMs,
                      durationMs: r.durationMs,
                    ).displayText;
                    final isCachedLocal = !isWebDav &&
                        !isSmb &&
                        MusicCacheService.instance.isCachedMusicPath(r.itemPath);
                    final pathLabel = isWebDav
                        ? 'WebDAV · /${r.itemPath}'
                        : isSmb
                            ? 'SMB · /${r.smbShare ?? ''}/${r.itemPath}'
                            : (isCachedLocal
                                ? '${context.l10n.localCachedTag} · ${r.itemPath}'
                                : '${context.l10n.localTag} · ${r.itemPath}');
                    return ListTile(
                      leading: _selecting
                          ? Checkbox(
                              value: checked,
                              onChanged: (v) {
                                setState(() {
                                  if (v == true) {
                                    _selectedKeys.add(r.cacheKey);
                                  } else {
                                    _selectedKeys.remove(r.cacheKey);
                                  }
                                });
                              },
                            )
                          : Icon(
                              Icons.play_circle_outline_rounded,
                              color: Theme.of(context).colorScheme.primary,
                              size: 28,
                            ),
                      title: Text(
                        r.itemName.isEmpty ? r.itemPath : r.itemName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        '$progressStr · ${_fmtHistoryTime(r.lastPlayedAt)}\n$pathLabel',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 12),
                      ),
                      isThreeLine: true,
                      trailing: _selecting
                          ? null
                          : IconButton(
                              icon: const Icon(Icons.delete_outline, size: 20),
                              tooltip: context.l10n.deleteRecord,
                              onPressed: () => _deleteKeys([r.cacheKey]),
                            ),
                      onLongPress: () {
                        setState(() {
                          _selecting = true;
                          _selectedKeys.add(r.cacheKey);
                        });
                      },
                      onTap: () {
                        if (_selecting) {
                          setState(() {
                            if (checked) {
                              _selectedKeys.remove(r.cacheKey);
                            } else {
                              _selectedKeys.add(r.cacheKey);
                            }
                          });
                        } else {
                          _playRecord(r);
                        }
                      },
                    );
                  },
                ),
    );
  }
}
