import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../models/browser_item.dart';
import '../models/smb_server.dart';
import '../services/app_logger.dart';
import '../services/remote_server_repository.dart';
import '../services/smb_service.dart';
import '../services/thumbnail_service.dart';
import '../services/webdav_service.dart';
import 'browser_item_cards.dart';

/// 弹窗手动选择专辑封面图片。
/// - 默认打开当前歌曲所在目录；
/// - 支持进入子目录与返回上级目录；
/// - 支持本地存储、SMB 与 WebDAV；
/// - 选中图片后返回原始字节，供调用方保存为整个专辑文件夹的封面。
Future<Uint8List?> showAlbumCoverPickerSheet(
  BuildContext context, {
  required BrowserItem currentItem,
}) {
  return showModalBottomSheet<Uint8List?>(
    context: context,
    isScrollControlled: true,
    backgroundColor: const Color(0xFF181A24),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
    ),
    builder: (_) => FractionallySizedBox(
      heightFactor: 0.78,
      child: _AlbumCoverPickerSheet(initialItem: currentItem),
    ),
  );
}

class _AlbumCoverPickerSheet extends StatefulWidget {
  final BrowserItem initialItem;

  const _AlbumCoverPickerSheet({required this.initialItem});

  @override
  State<_AlbumCoverPickerSheet> createState() => _AlbumCoverPickerSheetState();
}

class _AlbumCoverPickerSheetState extends State<_AlbumCoverPickerSheet> {
  late String _currentPath;
  SmbServerConfig? _remoteServer;
  List<BrowserItem> _entries = [];
  bool _loading = true;
  bool _picking = false;
  String? _error;
  int _refreshNonce = 0;

  MediaSourceType get _sourceType => widget.initialItem.sourceType;

  @override
  void initState() {
    super.initState();
    _currentPath = _parentPathOf(widget.initialItem.path, _sourceType);
    _initAndLoad();
  }

  static String _parentPathOf(String rawPath, MediaSourceType sourceType) {
    final norm = rawPath.replaceAll('\\', '/');
    if (sourceType == MediaSourceType.local) {
      final trimmed =
          norm.endsWith('/') && norm.length > 1 ? norm.substring(0, norm.length - 1) : norm;
      final idx = trimmed.lastIndexOf('/');
      if (idx <= 0) return '/';
      return trimmed.substring(0, idx);
    }
    final clean = norm.replaceAll(RegExp(r'^/+|/+$'), '');
    final idx = clean.lastIndexOf('/');
    if (idx < 0) return '';
    return clean.substring(0, idx);
  }

  bool get _canGoUp {
    if (_sourceType == MediaSourceType.local) {
      return _currentPath.isNotEmpty && _currentPath != '/';
    }
    return _currentPath.isNotEmpty;
  }

  String get _displayPath {
    if (_sourceType == MediaSourceType.local) {
      return _currentPath.isEmpty ? '/' : _currentPath;
    }
    final share = _remoteServer?.share.trim() ?? '';
    if (share.isNotEmpty) {
      return _currentPath.isEmpty ? '/$share' : '/$share/$_currentPath';
    }
    return _currentPath.isEmpty ? '/' : '/$_currentPath';
  }

  Future<void> _initAndLoad() async {
    if (_sourceType != MediaSourceType.local) {
      final sid = widget.initialItem.smbServerId;
      if (sid != null && sid.isNotEmpty) {
        _remoteServer = _sourceType == MediaSourceType.webdav
            ? WebDavService.instance.getConfig(sid)
            : SmbService.instance.getConfig(sid);
        if (_remoteServer == null) {
          _remoteServer = await RemoteServerRepository.instance.resolveServer(sid, null);
        }
      }
    }
    await _loadCurrentDir();
  }

  Future<void> _loadCurrentDir() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      List<BrowserItem> raw;
      if (_sourceType == MediaSourceType.local) {
        final dir = Directory(_currentPath.isEmpty ? '/' : _currentPath);
        if (!await dir.exists()) {
          throw StateError('目录不存在: $_currentPath');
        }
        final list = <BrowserItem>[];
        await for (final entity in dir.list(followLinks: false)) {
          final name = entity.path.split(Platform.pathSeparator).last;
          if (BrowserItem.isHiddenSystemEntry(name, isDirectory: entity is Directory)) {
            continue;
          }
          if (entity is Directory) {
            list.add(
              BrowserItem(
                name: name,
                path: entity.path,
                isDirectory: true,
                size: 0,
                sourceType: MediaSourceType.local,
              ),
            );
          } else if (entity is File) {
            int size = 0;
            try {
              size = await entity.length();
            } catch (e) {
              AppLogger.instance.log('ALBUM_COVER_PICKER_SHEET', '捕获异常(L145): $e');
            }
            list.add(
              BrowserItem(
                name: name,
                path: entity.path,
                isDirectory: false,
                size: size,
                sourceType: MediaSourceType.local,
              ),
            );
          }
        }
        raw = list;
      } else {
        final server = _remoteServer;
        if (server == null) {
          throw StateError('未找到远程服务器配置');
        }
        raw = await RemoteServerRepository.instance.listDirectory(
          server,
          _currentPath,
        );
      }

      // 仅保留子目录与图片文件，目录在前、按名称排序
      final filtered = raw.where((e) => e.isDirectory || e.isImage).toList()
        ..sort((a, b) {
          if (a.isDirectory != b.isDirectory) {
            return a.isDirectory ? -1 : 1;
          }
          return a.name.toLowerCase().compareTo(b.name.toLowerCase());
        });

      if (!mounted) return;
      setState(() {
        _entries = filtered;
        _loading = false;
        _refreshNonce++;
      });
    } catch (e) {
      AppLogger.instance.log('ALBUM_COVER', '选择封面浏览目录失败($_currentPath): $e');
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  void _goUp() {
    if (!_canGoUp || _picking) return;
    _currentPath = _parentPathOf(_currentPath, _sourceType);
    _loadCurrentDir();
  }

  void _openFolder(BrowserItem folder) {
    if (_picking) return;
    _currentPath = folder.path;
    _loadCurrentDir();
  }

  Future<void> _selectImage(BrowserItem imageItem) async {
    if (_picking) return;
    setState(() => _picking = true);
    try {
      Uint8List? bytes;
      if (imageItem.sourceType == MediaSourceType.local) {
        final f = File(imageItem.path);
        if (await f.exists()) {
          bytes = await f.readAsBytes();
        }
      } else {
        bytes = await RemoteServerRepository.instance.readFileBytes(imageItem);
        if (bytes == null || bytes.length < 200) {
          bytes = await ThumbnailService.instance.getThumbnail(
            imageItem,
            generation: ThumbnailService.instance.currentGeneration,
          );
        }
      }
      if (!mounted) return;
      if (bytes == null || bytes.length < 200) {
        setState(() => _picking = false);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('读取图片失败，请尝试其他图片')),
        );
        return;
      }
      Navigator.pop(context, bytes);
    } catch (e) {
      AppLogger.instance.log('ALBUM_COVER', '读取手动封面失败(${imageItem.name}): $e');
      if (!mounted) return;
      setState(() => _picking = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('读取图片失败：$e')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    return SafeArea(
      child: Stack(
        children: [
          Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 8, 6),
                child: Row(
                  children: [
                    Icon(Icons.image_search_rounded, color: accent, size: 22),
                    const SizedBox(width: 8),
                    const Expanded(
                      child: Text(
                        '选择专辑封面图片',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close_rounded, color: Colors.white70),
                      onPressed: _picking ? null : () => Navigator.pop(context),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 0, 14, 8),
                child: Row(
                  children: [
                    IconButton(
                      icon: Icon(
                        Icons.arrow_upward_rounded,
                        color: _canGoUp ? Colors.white : Colors.white24,
                        size: 20,
                      ),
                      tooltip: '返回上级目录',
                      onPressed: _canGoUp && !_picking ? _goUp : null,
                    ),
                    Expanded(
                      child: Text(
                        _displayPath,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: Colors.white.withValues(alpha: 0.72),
                          fontSize: 12.5,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1, color: Colors.white12),
              Expanded(
                child: _loading
                    ? const Center(child: CircularProgressIndicator())
                    : _error != null
                        ? Center(
                            child: Padding(
                              padding: const EdgeInsets.all(20),
                              child: Text(
                                _error!,
                                textAlign: TextAlign.center,
                                style: const TextStyle(color: Colors.white70),
                              ),
                            ),
                          )
                        : _entries.isEmpty
                            ? const Center(
                                child: Text(
                                  '当前目录没有子文件夹或图片',
                                  style: TextStyle(color: Colors.white60),
                                ),
                              )
                            : ListView.builder(
                                itemCount: _entries.length,
                                itemBuilder: (_, i) {
                                  final item = _entries[i];
                                  if (item.isDirectory) {
                                    return ListTile(
                                      leading: const Icon(
                                        Icons.folder_rounded,
                                        color: Color(0xFFFFC857),
                                        size: 32,
                                      ),
                                      title: Text(
                                        item.name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(color: Colors.white),
                                      ),
                                      trailing: const Icon(
                                        Icons.chevron_right_rounded,
                                        color: Colors.white38,
                                      ),
                                      onTap: () => _openFolder(item),
                                    );
                                  }
                                  return ListTile(
                                    leading: VideoThumbnailBox(
                                      item: item,
                                      refreshNonce: _refreshNonce,
                                      width: 44,
                                      height: 44,
                                    ),
                                    title: Text(
                                      item.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(color: Colors.white),
                                    ),
                                    subtitle: Text(
                                      item.formattedSize,
                                      style: const TextStyle(
                                        color: Colors.white54,
                                        fontSize: 12,
                                      ),
                                    ),
                                    onTap: () => _selectImage(item),
                                  );
                                },
                              ),
              ),
            ],
          ),
          if (_picking)
            Positioned.fill(
              child: ColoredBox(
                color: Colors.black.withValues(alpha: 0.45),
                child: const Center(child: CircularProgressIndicator()),
              ),
            ),
        ],
      ),
    );
  }
}
