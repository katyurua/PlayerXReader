import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import '../models/browser_item.dart';
import 'remote_server_repository.dart';
import 'streaming_zip_reader.dart';

/// 面向目录下独立图片列表的流式分页读取器，复用漫画阅读器接口。
class ImageFolderReader implements ComicPageSource {
  final List<BrowserItem> images;

  ImageFolderReader(this.images);

  final _memCache = LinkedHashMap<int, Uint8List>();
  final _inFlight = <int, Future<Uint8List?>>{};
  static const int _maxMemPages = 32;

  @override
  final Map<int, double> pageRatios = {};

  @override
  int prefetchCount = 2;

  @override
  int maxCacheBytes = 512 * 1024 * 1024;

  @override
  String get sourceKey => images.isEmpty ? 'gallery' : images.first.cacheKey;

  @override
  int get pageCount => images.length;

  @override
  Uint8List? getCachedPageSync(int index) => _memCache[index];

  @override
  Future<Uint8List?> getPage(int index, {bool prefetchNeighbors = true}) async {
    if (index < 0 || index >= images.length) return null;
    final mem = _memCache[index];
    if (mem != null) {
      if (prefetchNeighbors) _triggerPrefetch(index);
      return mem;
    }
    final existing = _inFlight[index];
    if (existing != null) return existing;

    final future = () async {
      try {
        final bytes = await RemoteServerRepository.instance.readFileBytes(
          images[index],
          maxBytes: 40 * 1024 * 1024,
        );
        if (bytes != null && bytes.isNotEmpty) {
          if (_memCache.length >= _maxMemPages) {
            _memCache.remove(_memCache.keys.first);
          }
          _memCache[index] = bytes;
        }
        return bytes;
      } catch (_) {
        return null;
      } finally {
        _inFlight.remove(index);
      }
    }();

    _inFlight[index] = future;
    final res = await future;
    if (res != null && prefetchNeighbors) {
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
        unawaited(getPage(idx, prefetchNeighbors: false));
      }
    }
  }

  @override
  Future<void> close() async {
    _memCache.clear();
    _inFlight.clear();
  }
}
