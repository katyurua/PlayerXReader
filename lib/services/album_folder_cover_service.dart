import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:image/image.dart' as img;
import 'package:path_provider/path_provider.dart';

import '../models/browser_item.dart';
import '../utils/cache_key_utils.dart';
import 'app_database.dart';
import 'app_logger.dart';
import 'thumbnail_service.dart';

/// 专辑文件夹封面图标服务（低耦合独立模块）。
///
/// 设计约束：
/// 1. 仅在「退出处于专辑视图的文件夹」时单向一次性尝试生成封面，之后不再重复尝试；
/// 2. 仅在文件夹内「手动下拉刷新」时重新触发更新；
/// 3. 当文件夹被切换为专辑视图以外的视图时，立即禁用并删除已缓存封面，恢复普通文件夹图标；
/// 4. 封面生成在后台 Isolate 中降采样至 256×256 JPEG；若长宽比偏差较大（不在 0.85..1.18 之间），
///    则预渲染「毛玻璃模糊暗化背景 + 居中完整封面」为单张静态图，列表滚动时零模糊开销。
class AlbumFolderCoverService {
  AlbumFolderCoverService._();
  static final AlbumFolderCoverService instance = AlbumFolderCoverService._();

  static const String _kvIndexKey = 'album_folder_cover_index_v1';
  static const String _statusReady = 'ready';
  static const String _statusNone = 'none';
  static const String _statusDisabled = 'disabled';

  static const int _targetSize = 256;
  static const int _jpegQuality = 82;
  static const double _minSquareRatio = 0.85;
  static const double _maxSquareRatio = 1.18;

  /// 当任意文件夹封面被创建、刷新或禁用时递增，供 UI 按需刷新。
  final ValueNotifier<int> version = ValueNotifier<int>(0);

  Directory? _cacheDir;
  final Map<String, String> _status = {};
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
      _initialized = true;
      version.value++;
    } catch (e) {
      AppLogger.instance.log('ALBUM_COVER', '初始化失败: $e');
      _initialized = true;
    }
  }

  String? _filePathForKey(String dirKey) {
    final dir = _cacheDir;
    if (dir == null) return null;
    final stem = CacheKeyUtils.safeFileStem(dirKey);
    return '${dir.path}/$stem.jpg';
  }

  /// O(1) 同步内存查询：返回已就绪的封面本地路径，否则返回 `null`。
  String? getCoverPath(String dirKey) {
    if (!_initialized) return null;
    if (_status[dirKey] != _statusReady) return null;
    return _filePathForKey(dirKey);
  }

  Future<void> _persistIndex() async {
    try {
      await AppDatabase.instance.setKv(_kvIndexKey, jsonEncode(_status));
    } catch (e) {
      AppLogger.instance.log('ALBUM_COVER', '保存索引失败: $e');
    }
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
      final filePath = _filePathForKey(dirKey);
      if (filePath != null) {
        final f = File(filePath);
        if (f.existsSync()) {
          try {
            await f.delete();
            await FileImage(f).evict();
          } catch (_) {}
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

    final current = _status[dirKey];
    if (current == _statusReady || current == _statusNone) {
      return;
    }
    if (current == _statusDisabled) {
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
        await _persistIndex();
        AppLogger.instance.log(
          'ALBUM_COVER',
          '[$reason] 未找到可用封面，已记录跳过: $dirKey',
        );
        return;
      }

      final processed = await Isolate.run<Uint8List?>(
        () => _renderFolderCoverJpeg(rawBytes),
      );
      if (processed == null || processed.isEmpty) {
        _status[dirKey] = _statusNone;
        await _persistIndex();
        AppLogger.instance.log(
          'ALBUM_COVER',
          '[$reason] 封面解码/降采样失败，已记录跳过: $dirKey',
        );
        return;
      }

      final outPath = _filePathForKey(dirKey);
      if (outPath == null) return;
      final outFile = File(outPath);
      await outFile.writeAsBytes(processed, flush: true);
      await FileImage(outFile).evict();

      _status[dirKey] = _statusReady;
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
        } catch (_) {}
      } else {
        try {
          final bytes = await ThumbnailService.instance.getThumbnail(
            standaloneCover,
            generation: ThumbnailService.instance.currentGeneration,
          );
          if (bytes != null && bytes.length > 200) return bytes;
        } catch (_) {}
      }
    }

    for (final item in items) {
      if (!item.isAudio) continue;
      try {
        final bytes = await ThumbnailService.instance.getAudioCoverForPlayer(item);
        if (bytes != null && bytes.length > 200) return bytes;
      } catch (_) {}
      break;
    }

    return null;
  }

  static Uint8List? _renderFolderCoverJpeg(Uint8List rawBytes) {
    final decoded = img.decodeImage(rawBytes);
    if (decoded == null || decoded.width <= 0 || decoded.height <= 0) {
      return null;
    }

    final ratio = decoded.width / decoded.height;
    final img.Image output;

    if (ratio >= _minSquareRatio && ratio <= _maxSquareRatio) {
      output = img.copyResizeCropSquare(
        decoded,
        size: _targetSize,
        interpolation: img.Interpolation.average,
      );
    } else {
      // 长宽比偏差较大：生成 48×48 高斯模糊 + 暗化毛玻璃背景，再居中叠放完整降采样封面
      final tiny = img.copyResizeCropSquare(
        decoded,
        size: 48,
        interpolation: img.Interpolation.average,
      );
      final blurred = img.gaussianBlur(tiny, radius: 3);
      final bg = img.copyResize(
        blurred,
        width: _targetSize,
        height: _targetSize,
        interpolation: img.Interpolation.linear,
      );
      final dimmedBg = img.adjustColor(bg, brightness: 0.58);

      final int fgW;
      final int fgH;
      if (decoded.width >= decoded.height) {
        fgW = _targetSize;
        fgH = (_targetSize * decoded.height / decoded.width)
            .round()
            .clamp(1, _targetSize);
      } else {
        fgH = _targetSize;
        fgW = (_targetSize * decoded.width / decoded.height)
            .round()
            .clamp(1, _targetSize);
      }
      final fg = img.copyResize(
        decoded,
        width: fgW,
        height: fgH,
        interpolation: img.Interpolation.average,
      );

      final dstX = (_targetSize - fgW) ~/ 2;
      final dstY = (_targetSize - fgH) ~/ 2;
      img.compositeImage(dimmedBg, fg, dstX: dstX, dstY: dstY);
      output = dimmedBg;
    }

    return Uint8List.fromList(img.encodeJpg(output, quality: _jpegQuality));
  }
}
