import 'package:flutter/material.dart';
import '../models/browser_item.dart';
import '../models/smb_server.dart';
import '../services/app_database.dart';
import '../services/media_history_service.dart';
import '../services/secure_storage_service.dart';
import '../services/webdav_service.dart';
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

/// 根据保存的 smbServerId（可能是 `baseId` 或 `baseId_share`）查找原始服务器配置，并作用域化到指定共享名。
Future<SmbServerConfig?> _resolveSmbServer(
  String? storedServerId,
  String? share,
) async {
  if (storedServerId == null || storedServerId.isEmpty) return null;
  final servers = await SecureStorageService.instance.loadSmbServers();
  SmbServerConfig? matched;
  for (final s in servers) {
    if (s.id == storedServerId ||
        (share != null &&
            share.isNotEmpty &&
            storedServerId == '${s.id}_$share') ||
        storedServerId.startsWith('${s.id}_')) {
      matched = s;
      break;
    }
  }
  if (matched == null) return null;
  if (share != null && share.isNotEmpty && matched.share != share) {
    return SmbServerConfig(
      id: '${matched.id}_$share',
      name: matched.name,
      protocol: matched.protocol,
      host: matched.host,
      port: matched.port,
      share: share,
      username: matched.username,
      password: matched.password,
      domain: matched.domain,
      requireEncryption: matched.requireEncryption,
      useHttps: matched.useHttps,
      allowInsecureCert: matched.allowInsecureCert,
    );
  }
  return matched;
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
            title: r.title.isEmpty ? '本地文件' : r.title,
            sourceType: MediaSourceType.local,
            initialPath: r.dirPath.isEmpty ? '/storage/emulated/0' : r.dirPath,
          ),
        ),
      );
      _load();
      return;
    }

    final server = await _resolveSmbServer(r.smbServerId, r.smbShare);
    if (!mounted) return;
    if (server == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('未找到对应的网络服务器配置，可能已被删除')),
      );
      return;
    }
    if (server.isWebDav) {
      WebDavService.instance.registerConfig(server);
    }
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
          _selecting ? '已选 ${_selectedKeys.length} 项' : '最近访问',
        ),
        actions: [
          if (_selecting) ...[
            IconButton(
              icon: Icon(
                _selectedKeys.length == _records.length
                    ? Icons.deselect
                    : Icons.select_all,
              ),
              tooltip: _selectedKeys.length == _records.length ? '取消全选' : '全选',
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
              tooltip: '删除所选',
              onPressed: _selectedKeys.isEmpty
                  ? null
                  : () => _deleteKeys(_selectedKeys.toList()),
            ),
            IconButton(
              icon: const Icon(Icons.close_rounded),
              tooltip: '退出多选',
              onPressed: () => setState(() {
                _selecting = false;
                _selectedKeys.clear();
              }),
            ),
          ] else if (_records.isNotEmpty) ...[
            IconButton(
              icon: const Icon(Icons.checklist_rounded),
              tooltip: '多选删除',
              onPressed: () => setState(() => _selecting = true),
            ),
          ],
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _records.isEmpty
              ? const Center(child: Text('暂无最近访问记录'))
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
                    final sourceLabel =
                        isWebDav ? 'WebDAV' : (isSmb ? 'SMB' : '本地');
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
                              color: const Color(0xFFFFC857),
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
                              tooltip: '删除记录',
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
      final server = await _resolveSmbServer(r.smbServerId, r.smbShare);
      if (!mounted) return;
      if (server == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('未找到对应的网络服务器配置，无法播放')),
        );
        return;
      }
      if (server.isWebDav) {
        WebDavService.instance.registerConfig(server);
        srcType = MediaSourceType.webdav;
      } else {
        srcType = MediaSourceType.smb;
      }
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
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => PlayerScreen(playlist: [item], initialIndex: 0),
      ),
    );
    _load();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(
          _selecting ? '已选 ${_selectedKeys.length} 项' : '最近播放',
        ),
        actions: [
          if (_selecting) ...[
            IconButton(
              icon: Icon(
                _selectedKeys.length == _records.length
                    ? Icons.deselect
                    : Icons.select_all,
              ),
              tooltip: _selectedKeys.length == _records.length ? '取消全选' : '全选',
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
              tooltip: '删除所选',
              onPressed: _selectedKeys.isEmpty
                  ? null
                  : () => _deleteKeys(_selectedKeys.toList()),
            ),
            IconButton(
              icon: const Icon(Icons.close_rounded),
              tooltip: '退出多选',
              onPressed: () => setState(() {
                _selecting = false;
                _selectedKeys.clear();
              }),
            ),
          ] else if (_records.isNotEmpty) ...[
            IconButton(
              icon: const Icon(Icons.checklist_rounded),
              tooltip: '多选删除',
              onPressed: () => setState(() => _selecting = true),
            ),
          ],
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _records.isEmpty
              ? const Center(child: Text('暂无最近播放记录'))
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
                    final pathLabel = isWebDav
                        ? 'WebDAV · /${r.itemPath}'
                        : isSmb
                            ? '/${r.smbShare ?? ''}/${r.itemPath}'
                            : r.itemPath;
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
                          : const Icon(
                              Icons.play_circle_outline_rounded,
                              color: Color(0xFF4F8EF7),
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
                              tooltip: '删除记录',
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
