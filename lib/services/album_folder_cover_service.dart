import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;
import 'package:path_provider/path_provider.dart';

import '../models/browser_item.dart';
import '../utils/cache_key_utils.dart';
import 'app_database.dart';
import 'app_logger.dart';
import 'smb_service.dart';
import 'thumbnail_service.dart';
import 'webdav_service.dart';

/// 专辑文件夹封面图标服务（低耦合独立模块）。
///
/// 设计约束：
/// 1. 仅在「退出处于专辑视图的文件夹」时单向一次性尝试生成封面，之后不再重复尝试；
/// 2. 仅在文件夹内「手动下拉刷新」时重新触发更新；
/// 3. 当文件夹被切换为专辑视图以外的视图时，立即禁用并删除已缓存封面，恢复普通文件夹图标；
/// 4. 后台 Isolate 按原比例降采样至最长边 256px JPEG，并在内存保留小容量 LRU 字节缓存，
///    高速滑动时零磁盘 IO；展示层在任意长方形容器（列表/网格/书架）中用超低分辨率模糊底图
///    实现毛玻璃两侧/上下填充。
class AlbumFolderCoverService {
  AlbumFolderCoverService._();
  static final AlbumFolderCoverService instance = AlbumFolderCoverService._();

  static const String _kvIndexKey = 'album_folder_cover_index_v1';
  static const String _kvManualKey = 'album_folder_cover_manual_v1';
  static const String _statusReady = 'ready';
  static const String _statusNone = 'none';
  static const String _statusDisabled = 'disabled';

  static const int _maxDim = 256;
  static const int _jpegQuality = 80;
  static const int _maxHdDim = 1080;
  static const int _hdJpegQuality = 86;
  static const int _maxMemEntries = 64;
  static const int _maxHdMemEntries = 12;

  /// 当任意文件夹封面被创建、刷新或禁用时递增，供 UI 按需刷新。
  final ValueNotifier<int> version = ValueNotifier<int>(0);

  Directory? _cacheDir;
  final Map<String, String> _status = {};
  final Set<String> _manualKeys = {};
  final LinkedHashMap<String, Uint8List> _memBytes = LinkedHashMap();
  final LinkedHashMap<String, Uint8List> _hdMemBytes = LinkedHashMap();
  final Set<String> _inFlight = {};
  Future<void>? _initFuture;
  bool _initialized = false;

  /// 与 `BrowserScreen._dirScrollKey` 保持一致的稳定目录键。
  static String buildDirKey({
    required MediaSourceType sourceType,
    String? smbServerId,
    String? smbShare,
    required String path,
  }) =>
      '${sourceType.name}:${smbServerId ?? ''}:${smbShare ?? ''}:$path';

  /// 根据文件项推导其所属专辑文件夹的 `dirKey`（与浏览器目录键完全一致）。
  static String buildDirKeyForItem(BrowserItem item) {
    final norm = item.path.replaceAll('\\', '/');
    String parentDir;
    if (item.sourceType == MediaSourceType.local) {
      final trimmed =
          norm.endsWith('/') && norm.length > 1 ? norm.substring(0, norm.length - 1) : norm;
      final idx = trimmed.lastIndexOf('/');
      parentDir = idx <= 0 ? '/' : trimmed.substring(0, idx);
    } else {
      final clean = norm.replaceAll(RegExp(r'^/+|/+$'), '');
      final idx = clean.lastIndexOf('/');
      parentDir = idx < 0 ? '' : clean.substring(0, idx);
    }
    String? share;
    final sid = item.smbServerId;
    if (sid != null && sid.isNotEmpty) {
      final cfg = item.sourceType == MediaSourceType.webdav
          ? WebDavService.instance.getConfig(sid)
          : SmbService.instance.getConfig(sid);
      share = cfg?.share;
    }
    return buildDirKey(
      sourceType: item.sourceType,
      smbServerId: sid,
      smbShare: share,
      path: parentDir,
    );
  }

  Future<void> ensureInitialized() {
    if (_initialized) return Future.value();
    return _initFuture ??= _doInit();
  }

  Future<void> _doInit() async {
    try {
      final supportDir = await getApplicationSupportDirectory();
      final dir = Directory('${supportDir.path}/album_folder_covers');
      if (!dir.existsSync()) {
        await dir.create(recursive: true);
      }
      _cacheDir = dir;

      final raw = await AppDatabase.instance.getKv(_kvIndexKey);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          decoded.forEach((k, v) {
            if (k is String && v is String) {
              _status[k] = v;
            }
          });
        }
      }
      final rawManual = await AppDatabase.instance.getKv(_kvManualKey);
      if (rawManual != null && rawManual.isNotEmpty) {
        final decoded = jsonDecode(rawManual);
        if (decoded is List) {
          for (final item in decoded) {
            if (item is String && item.isNotEmpty) {
              _manualKeys.add(item);
            }
          }
        }
      }
      _initialized = true;
      version.value++;
    } catch (e) {
      AppLogger.instance.log('ALBUM_COVER', '初始化失败: $e');
      _initialized = true;
    }
  }

  void _putMem(String dirKey, Uint8List bytes) {
    _memBytes.remove(dirKey);
    _memBytes[dirKey] = bytes;
    while (_memBytes.length > _maxMemEntries) {
      _memBytes.remove(_memBytes.keys.first);
    }
  }

  void _putHdMem(String dirKey, Uint8List bytes) {
    _hdMemBytes.remove(dirKey);
    _hdMemBytes[dirKey] = bytes;
    while (_hdMemBytes.length > _maxHdMemEntries) {
      _hdMemBytes.remove(_hdMemBytes.keys.first);
    }
  }

  String? _filePathForKey(String dirKey) {
    final dir = _cacheDir;
    if (dir == null) return null;
    final stem = CacheKeyUtils.safeFileStem(dirKey);
    return '${dir.path}/$stem.jpg';
  }

  String? _hdFilePathForKey(String dirKey) {
    final dir = _cacheDir;
    if (dir == null) return null;
    final stem = CacheKeyUtils.safeFileStem(dirKey);
    return '${dir.path}/${stem}_hd.jpg';
  }

  /// O(1) 判断当前目录是否已确认有封面（不含未初始化状态）。
  bool hasReadyCover(String dirKey) =>
      _initialized && _status[dirKey] == _statusReady;

  /// O(1) 同步内存读取，命中时零磁盘 IO、零闪烁。
  Uint8List? getCoverBytesSync(String dirKey) {
    if (!_initialized || _status[dirKey] != _statusReady) return null;
    final hit = _memBytes.remove(dirKey);
    if (hit != null) {
      _memBytes[dirKey] = hit;
      return hit;
    }
    return null;
  }

  /// 按需异步从磁盘读取一次并写入内存 LRU 缓存。
  Future<Uint8List?> loadCoverBytes(String dirKey) async {
    await ensureInitialized();
    if (_status[dirKey] != _statusReady) return null;
    final mem = getCoverBytesSync(dirKey);
    if (mem != null) return mem;

    final path = _filePathForKey(dirKey);
    if (path == null) return null;
    try {
      final f = File(path);
      if (!f.existsSync()) return null;
      final bytes = await f.readAsBytes();
      if (bytes.isEmpty) return null;
      _putMem(dirKey, bytes);
      return bytes;
    } catch (_) {
      return null;
    }
  }

  Future<void> _persistIndex() async {
    try {
      await AppDatabase.instance.setKv(_kvIndexKey, jsonEncode(_status));
      await AppDatabase.instance.setKv(
        _kvManualKey,
        jsonEncode(_manualKeys.toList()),
      );
    } catch (e) {
      AppLogger.instance.log('ALBUM_COVER', '保存索引失败: $e');
    }
  }

  /// 手动为整个专辑文件夹设置封面：
  /// - 保存 256px 缩略图供浏览器文件夹图标使用；
  /// - 保存 1080px 高清图供播放器与同专辑所有曲目使用；
  /// - 立即同步 [albumItems] 中属于该文件夹的曲目缩略图缓存。
  Future<Uint8List?> setManualCover(
    String dirKey,
    Uint8List rawBytes, {
    List<BrowserItem> albumItems = const [],
  }) async {
    await ensureInitialized();
    final dir = _cacheDir;
    if (dir == null || rawBytes.length < 200) return null;

    final processed = await Isolate.run<({Uint8List thumb, Uint8List hd})?>(
      () => _encodeManualCoverPair(rawBytes),
    );
    if (processed == null || processed.thumb.isEmpty || processed.hd.isEmpty) {
      AppLogger.instance.log('ALBUM_COVER', '手动封面解码/编码失败: $dirKey');
      return null;
    }

    final thumbPath = _filePathForKey(dirKey);
    final hdPath = _hdFilePathForKey(dirKey);
    if (thumbPath == null || hdPath == null) return null;

    await File(thumbPath).writeAsBytes(processed.thumb, flush: true);
    await File(hdPath).writeAsBytes(processed.hd, flush: true);

    _status[dirKey] = _statusReady;
    _manualKeys.add(dirKey);
    _putMem(dirKey, processed.thumb);
    _putHdMem(dirKey, processed.hd);
    await _persistIndex();

    for (final it in albumItems) {
      if (it.isAudio && buildDirKeyForItem(it) == dirKey) {
        ThumbnailService.instance.overrideAudioCover(it, processed.hd);
      }
    }

    version.value++;
    AppLogger.instance.log(
      'ALBUM_COVER',
      '已手动设置专辑文件夹封面 (thumb=${processed.thumb.length}B, hd=${processed.hd.length}B): $dirKey',
    );
    return processed.hd;
  }

  /// 读取某首音频所属专辑文件夹的手动封面高清图（未设置时 O(1) 返回 null）。
  Future<Uint8List?> loadManualCoverForAudio(BrowserItem item) async {
    if (!item.isAudio) return null;
    await ensureInitialized();
    final dirKey = buildDirKeyForItem(item);
    if (!_manualKeys.contains(dirKey)) return null;

    final mem = _hdMemBytes.remove(dirKey);
    if (mem != null) {
      _hdMemBytes[dirKey] = mem;
      return mem;
    }

    final hdPath = _hdFilePathForKey(dirKey);
    if (hdPath != null) {
      try {
        final f = File(hdPath);
        if (f.existsSync()) {
          final bytes = await f.readAsBytes();
          if (bytes.length > 200) {
            _putHdMem(dirKey, bytes);
            return bytes;
          }
        }
      } catch (e) {
        AppLogger.instance.log('ALBUM_COVER', '捕获异常(L291): $e');
      }
    }
    return loadCoverBytes(dirKey);
  }

  /// 视图切换时调用：
  /// - `enabled == false`（切换为非专辑视图）：立即移除封面并标记禁用，恢复普通文件夹图标；
  /// - `enabled == true`（切换为专辑视图）：若之前被禁用则解除标记，以便退出时一次性生成。
  Future<void> setFolderCoverEnabled(
    String dirKey, {
    required bool enabled,
  }) async {
    await ensureInitialized();
    final current = _status[dirKey];

    if (!enabled) {
      if (current == _statusDisabled || current == null) return;
      _status[dirKey] = _statusDisabled;
      _memBytes.remove(dirKey);
      final filePath = _filePathForKey(dirKey);
      if (filePath != null) {
        final f = File(filePath);
        if (f.existsSync()) {
          try {
            await f.delete();
          } catch (e) {
            AppLogger.instance.log('ALBUM_COVER', '捕获异常(L316): $e');
          }
        }
      }
      await _persistIndex();
      version.value++;
      AppLogger.instance.log('ALBUM_COVER', '已禁用并恢复普通文件夹图标: $dirKey');
      return;
    }

    if (current == _statusDisabled) {
      _status.remove(dirKey);
      await _persistIndex();
      AppLogger.instance.log('ALBUM_COVER', '已重新启用专辑封面更新: $dirKey');
    }
  }

  /// 退出文件夹时调用（单向一次性）：
  /// - 非专辑视图：若曾存在封面则禁用并恢复普通图标；
  /// - 专辑视图：仅在尚未处理过（absent）时提取并保存封面，已就绪或已确认无封面则直接跳过。
  Future<void> maybeUpdateOnExit({
    required String dirKey,
    required List<BrowserItem> items,
    required bool isAlbumView,
  }) async {
    await ensureInitialized();
    if (!isAlbumView) {
      if (_status[dirKey] == _statusReady) {
        await setFolderCoverEnabled(dirKey, enabled: false);
      }
      return;
    }

    if (_manualKeys.contains(dirKey)) {
      return;
    }
    final current = _status[dirKey];
    if (current == _statusReady ||
        current == _statusNone ||
        current == _statusDisabled) {
      return;
    }

    await _generateAndSave(dirKey, items, reason: 'exit');
  }

  /// 文件夹内手动下拉刷新时调用：强制尝试重新提取并更新封面。
  Future<void> refreshOnManualPull({
    required String dirKey,
    required List<BrowserItem> items,
    required bool isAlbumView,
  }) async {
    if (!isAlbumView) return;
    await ensureInitialized();
    await _generateAndSave(dirKey, items, reason: 'manual_refresh');
  }

  Future<void> _generateAndSave(
    String dirKey,
    List<BrowserItem> items, {
    required String reason,
  }) async {
    if (_cacheDir == null) return;
    if (!_inFlight.add(dirKey)) return;

    try {
      final rawBytes = await _pickSourceCoverBytes(items);
      if (rawBytes == null || rawBytes.length < 200) {
        _status[dirKey] = _statusNone;
        _memBytes.remove(dirKey);
        await _persistIndex();
        AppLogger.instance.log(
          'ALBUM_COVER',
          '[$reason] 未找到可用封面，已记录跳过: $dirKey',
        );
        return;
      }

      final processed = await Isolate.run<Uint8List?>(
        () => _downsampleCoverJpeg(rawBytes),
      );
      if (processed == null || processed.isEmpty) {
        _status[dirKey] = _statusNone;
        _memBytes.remove(dirKey);
        await _persistIndex();
        AppLogger.instance.log(
          'ALBUM_COVER',
          '[$reason] 封面解码/降采样失败，已记录跳过: $dirKey',
        );
        return;
      }

      final outPath = _filePathForKey(dirKey);
      if (outPath == null) return;
      await File(outPath).writeAsBytes(processed, flush: true);

      _status[dirKey] = _statusReady;
      _putMem(dirKey, processed);
      await _persistIndex();
      version.value++;
      AppLogger.instance.log(
        'ALBUM_COVER',
        '[$reason] 已更新专辑文件夹封面 (${processed.length}B): $dirKey',
      );
    } catch (e) {
      AppLogger.instance.log('ALBUM_COVER', '[$reason] 生成封面异常 ($dirKey): $e');
    } finally {
      _inFlight.remove(dirKey);
    }
  }

  /// 按优先级选取源封面：
  /// 1. 目录内的独立封面图（cover / folder / front）；
  /// 2. 首个音频文件的内嵌封面（优先复用 ThumbnailService 内存/磁盘缓存）。
  Future<Uint8List?> _pickSourceCoverBytes(List<BrowserItem> items) async {
    BrowserItem? standaloneCover;
    for (final item in items) {
      if (!item.isImage) continue;
      final base = item.baseNameWithoutExt.toLowerCase();
      if (base == 'cover') {
        standaloneCover = item;
        break;
      }
      if (standaloneCover == null && (base == 'folder' || base == 'front')) {
        standaloneCover = item;
      }
    }

    if (standaloneCover != null) {
      if (standaloneCover.sourceType == MediaSourceType.local) {
        try {
          final f = File(standaloneCover.path);
          if (f.existsSync()) {
            final bytes = await f.readAsBytes();
            if (bytes.length > 200) return bytes;
          }
        } catch (e) {
          AppLogger.instance.log('ALBUM_COVER', '捕获异常(L451): $e');
        }
      } else {
        try {
          final bytes = await ThumbnailService.instance.getThumbnail(
            standaloneCover,
            generation: ThumbnailService.instance.currentGeneration,
          );
          if (bytes != null && bytes.length > 200) return bytes;
        } catch (e) {
          AppLogger.instance.log('ALBUM_COVER', '捕获异常(L459): $e');
        }
      }
    }

    for (final item in items) {
      if (!item.isAudio) continue;
      try {
        final bytes = await ThumbnailService.instance.getAudioCoverForPlayer(item);
        if (bytes != null && bytes.length > 200) return bytes;
      } catch (e) {
        AppLogger.instance.log('ALBUM_COVER', '捕获异常(L468): $e');
      }
      break;
    }

    return null;
  }

  /// 保持原图比例降采样至最长边 256px，由展示层根据容器形状（长方形/竖长方形/正方形）
  /// 动态填充两侧/上下毛玻璃底图，避免双重裁切与嵌套黑边。
  static Uint8List? _downsampleCoverJpeg(Uint8List rawBytes) {
    final decoded = img.decodeImage(rawBytes);
    if (decoded == null || decoded.width <= 0 || decoded.height <= 0) {
      return null;
    }

    final img.Image resized;
    if (decoded.width <= _maxDim && decoded.height <= _maxDim) {
      resized = decoded;
    } else if (decoded.width >= decoded.height) {
      resized = img.copyResize(
        decoded,
        width: _maxDim,
        interpolation: img.Interpolation.average,
      );
    } else {
      resized = img.copyResize(
        decoded,
        height: _maxDim,
        interpolation: img.Interpolation.average,
      );
    }

    return Uint8List.fromList(img.encodeJpg(resized, quality: _jpegQuality));
  }

  static ({Uint8List thumb, Uint8List hd})? _encodeManualCoverPair(
    Uint8List rawBytes,
  ) {
    final decoded = img.decodeImage(rawBytes);
    if (decoded == null || decoded.width <= 0 || decoded.height <= 0) {
      return null;
    }
    img.Image resizeMax(int maxEdge) {
      if (decoded.width <= maxEdge && decoded.height <= maxEdge) {
        return decoded;
      }
      if (decoded.width >= decoded.height) {
        return img.copyResize(
          decoded,
          width: maxEdge,
          interpolation: img.Interpolation.average,
        );
      }
      return img.copyResize(
        decoded,
        height: maxEdge,
        interpolation: img.Interpolation.average,
      );
    }

    final thumbImg = resizeMax(_maxDim);
    final hdImg = resizeMax(_maxHdDim);
    return (
      thumb: Uint8List.fromList(img.encodeJpg(thumbImg, quality: _jpegQuality)),
      hd: Uint8List.fromList(img.encodeJpg(hdImg, quality: _hdJpegQuality)),
    );
  }

  /// 统计专辑文件夹封面磁盘缓存总字节数。
  Future<int> getDiskCacheBytes() async {
    await ensureInitialized();
    final dir = _cacheDir;
    if (dir == null || !dir.existsSync()) return 0;
    int total = 0;
    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is File) {
          total += await entity.length();
        }
      }
    } catch (e) {
      AppLogger.instance.log('ALBUM_COVER', '捕获异常(L548): $e');
    }
    return total;
  }

  /// 清空全部专辑文件夹封面缓存与状态索引。
  Future<void> clearDiskCache() async {
    await ensureInitialized();
    final dir = _cacheDir;
    if (dir != null && dir.existsSync()) {
      try {
        await for (final entity in dir.list(followLinks: false)) {
          if (entity is File) {
            try {
              await entity.delete();
            } catch (e) {
              AppLogger.instance.log('ALBUM_COVER', '捕获异常(L562): $e');
            }
          }
        }
      } catch (e) {
        AppLogger.instance.log('ALBUM_COVER', '捕获异常(L565): $e');
      }
    }
    _memBytes.clear();
    _hdMemBytes.clear();
    _manualKeys.clear();
    _status.clear();
    await _persistIndex();
    version.value++;
    AppLogger.instance.log('ALBUM_COVER', '已清空全部专辑文件夹封面缓存');
  }
}
