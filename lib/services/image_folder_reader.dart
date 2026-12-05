import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import '../models/browser_item.dart';
import '../models/comic_settings.dart';
import 'comic_downscale_service.dart';
import 'remote_server_repository.dart';
import 'streaming_zip_reader.dart';

/// 面向目录下独立图片列表的流式分页读取器，复用漫画阅读器接口。
class ImageFolderReader implements ComicPageSource {
  final List<BrowserItem> images;

  ImageFolderReader(this.images);

  final _memCache = LinkedHashMap<int, Uint8List>();
  final _inFlight = <int, Future<({Uint8List? bytes, String? error})>>{};
  static const int _maxMemPages = 32;

  @override
  final Map<int, double> pageRatios = {};

  @override
  int prefetchCount = 2;

  @override
  int maxCacheBytes = 512 * 1024 * 1024;
  ComicSettings _settings = const ComicSettings();

  @override
  void applySettings(ComicSettings settings) {
    final changed = _settings.autoDownscale != settings.autoDownscale ||
        _settings.downscaleShortEdge != settings.downscaleShortEdge ||
        _settings.downscaleAlgorithm != settings.downscaleAlgorithm ||
        _settings.downscaleFormat != settings.downscaleFormat ||
        _settings.downscaleQuality != settings.downscaleQuality ||
        _settings.downscaleNativeEngine != settings.downscaleNativeEngine ||
        _settings.downscaleZeroReencodeNative != settings.downscaleZeroReencodeNative;
    _settings = settings;
    prefetchCount = settings.prefetchPages;
    maxCacheBytes = settings.cacheSizeMb * 1024 * 1024;
    if (changed) {
      _memCache.clear();
      pageRatios.clear();
    }
  }

  @override
  String get sourceKey => images.isEmpty ? 'gallery' : images.first.cacheKey;

  @override
  int get pageCount => images.length;

  @override
  Uint8List? getCachedPageSync(int index) => _memCache[index];

  @override
  Future<Uint8List?> getPage(int index, {bool prefetchNeighbors = true}) async {
    final res = await getPageResult(index, prefetchNeighbors: prefetchNeighbors);
    return res.bytes;
  }

  @override
  Future<({Uint8List? bytes, String? error})> getPageResult(
    int index, {
    bool prefetchNeighbors = true,
    bool skipDownscaleReencode = false,
  }) async {
    if (index < 0 || index >= images.length) {
      return (bytes: null, error: '页码越界 (${index + 1}/${images.length})');
    }
    final mem = _memCache[index];
    if (mem != null) {
      if (prefetchNeighbors) _triggerPrefetch(index);
      return (bytes: mem, error: null);
    }
    final existing = _inFlight[index];
    if (existing != null) return existing;

    final future = () async {
      final item = images[index];
      try {
        if (item.sourceType != MediaSourceType.local && item.size <= 0) {
          return (bytes: null, error: '远程文件大小未知或为空 (${item.name})');
        }
        if (item.size > 40 * 1024 * 1024) {
          return (
            bytes: null,
            error: '图片超过 40 MB 上限 (${(item.size / (1024 * 1024)).toStringAsFixed(1)} MB)',
          );
        }
        final bytes = await RemoteServerRepository.instance.readFileBytes(
          item,
          maxBytes: 40 * 1024 * 1024,
        );
        if (bytes == null || bytes.isEmpty) {
          return (bytes: null, error: '读取图片返回空数据 (${item.name})');
        }
        final processed = skipDownscaleReencode
            ? bytes
            : await ComicDownscaleService.instance.processIfNeeded(
                bytes,
                enabled: _settings.autoDownscale,
                targetShortEdge: _settings.downscaleShortEdge,
                algorithm: _settings.downscaleAlgorithm,
                concurrency: _settings.downscaleConcurrency,
                format: _settings.downscaleFormat,
                quality: _settings.downscaleQuality,
                useNativeEngine: _settings.downscaleNativeEngine,
              );
        if (_memCache.length >= _maxMemPages) {
          _memCache.remove(_memCache.keys.first);
        }
        _memCache[index] = processed;
        return (bytes: processed, error: null);
      } catch (e) {
        return (bytes: null, error: '加载失败 (${item.name}): $e');
      } finally {
        _inFlight.remove(index);
      }
    }();

    _inFlight[index] = future;
    final res = await future;
    if (res.bytes != null && prefetchNeighbors) {
      _triggerPrefetch(index);
    }
    return res;
  }

  void _triggerPrefetch(int center) {
    for (int i = 1; i <= prefetchCount; i++) {
      final idx = center + i;
      if (idx < images.length &&
          !_memCache.containsKey(idx) &&
          !_inFlight.containsKey(idx)) {
        unawaited(getPageResult(idx, prefetchNeighbors: false));
      }
    }
  }

  @override
  Future<void> close() async {
    _memCache.clear();
    _inFlight.clear();
  }
}
