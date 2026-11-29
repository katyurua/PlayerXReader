import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'package:fc_native_video_thumbnail/fc_native_video_thumbnail.dart';
import 'package:fc_native_video_thumbnail/fc_native_video_thumbnail_platform_interface.dart';
import 'package:image/image.dart' as img;
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import '../models/browser_item.dart';
import 'app_logger.dart';
import 'media_history_service.dart';
import 'smb_stream_proxy.dart';
import 'streaming_zip_reader.dart';

class _MpvThumbWorker {
  final int id;
  final Player player;
  final VideoController controller;
  bool busy = false;

  _MpvThumbWorker(this.id, this.player, this.controller);
}

class ThumbnailService {
  ThumbnailService._();
  static final ThumbnailService instance = ThumbnailService._();

  final _plugin = FcNativeVideoThumbnail();
  final _memoryCache = LinkedHashMap<String, Uint8List>();
  final _inFlight = <String, Future<Uint8List?>>{};
  final _failedKeys = <String>{};
  static const int _maxMemoryItems = 250;

  int _generation = 0;
  bool _pausedForPlayback = false;

  static const int _poolSize = 2;
  int _creatingWorkers = 0;
  final List<_MpvThumbWorker> _workers = [];
  final Queue<Completer<_MpvThumbWorker>> _workerWaiters = Queue();
  final Set<String> _visibleKeys = {};

  int get currentGeneration => _generation;
  bool get isPausedForPlayback => _pausedForPlayback;

  void markVisible(String key) {
    _visibleKeys.add(key);
  }

  void cancelItem(String key) {
    _visibleKeys.remove(key);
  }

  void setPlaybackPaused(bool paused) {
    _pausedForPlayback = paused;
    AppLogger.instance.log(
        'THUMB', paused ? '播放开始，完全停止后台缩略图任务' : '播放结束，恢复缩略图许可');
    if (paused) {
      cancelPending();
    }
  }

  void cancelPending() {
    _visibleKeys.clear();
    _generation++;
    _inFlight.clear();
    while (_workerWaiters.isNotEmpty) {
      final waiter = _workerWaiters.removeFirst();
      if (!waiter.isCompleted) {
        waiter.completeError(StateError('Thumbnail generation cancelled'));
      }
    }
    for (final w in _workers) {
      if (w.busy) {
        unawaited(w.player.stop().catchError((_) {}));
      }
    }
    AppLogger.instance.log('THUMB', '已取消当前目录未完成的缩略图任务 (gen=$_generation)');
  }

  Future<int> getThumbnailCacheBytes() async {
    try {
      final dir = await _thumbDir();
      if (!await dir.exists()) return 0;
      int sum = 0;
      await for (final entity in dir.list()) {
        if (entity is File) sum += await entity.length();
      }
      return sum;
    } catch (_) {
      return 0;
    }
  }

  Future<void> clearThumbnailCache() async {
    _memoryCache.clear();
    _failedKeys.clear();
    try {
      final dir = await _thumbDir();
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
    } catch (_) {}
  }

  Future<void> clearBrokenForItems(List<BrowserItem> items) async {
    for (final item in items) {
      if (!item.isVideo && !item.isComic) continue;
      final key = item.cacheKey;
      _failedKeys.remove(key);
      final mem = _memoryCache[key];
      if (mem != null && mem.length > 500) continue;
      final f = await _cacheFile(key);
      if (await f.exists()) {
        final len = await f.length();
        if (len <= 500) {
          await f.delete();
        }
      }
    }
  }

  Future<void> updateThumbnailAtPosition(BrowserItem item, int positionMs) async {
    if (!item.isVideo || positionMs < 3000 || _pausedForPlayback) return;
    final key = item.cacheKey;
    _memoryCache.remove(key);
    _failedKeys.remove(key);
    try {
      final f = await _cacheFile(key);
      if (await f.exists()) await f.delete();
    } catch (_) {}
    _visibleKeys.add(key);
    await getThumbnail(item, generation: _generation, forceAtMs: positionMs);
  }

  Future<Uint8List?> getThumbnail(
    BrowserItem item, {
    int? generation,
    int? forceAtMs,
  }) {
    if (!item.isVideo && !item.isComic) return Future.value(null);
    if (_pausedForPlayback) return Future.value(null);
    final targetGen = generation ?? _generation;
    if (targetGen != _generation) return Future.value(null);

    final key = item.cacheKey;
    if (forceAtMs == null) {
      final mem = _memoryCache[key];
      if (mem != null && mem.length > 500) return Future.value(mem);
      if (_failedKeys.contains(key)) return Future.value(null);
    }

    return _inFlight.putIfAbsent(key, () async {
      final sw = Stopwatch()..start();
      try {
        if (targetGen != _generation || _pausedForPlayback) return null;

        if (forceAtMs == null) {
          final diskBytes = await _readFromDisk(key);
          if (diskBytes != null && diskBytes.length > 500) {
            _putMemory(key, diskBytes);
            AppLogger.instance.log('THUMB', '命中磁盘缓存: ${item.name} (${diskBytes.length} B)');
            return diskBytes;
          }
        }
        if (targetGen != _generation || _pausedForPlayback) return null;

        Uint8List? bytes;
        if (item.isComic) {
          AppLogger.instance.log('THUMB', '提取漫画封面: ${item.name}');
          bytes = await _extractComicCover(item, targetGen);
        } else {
          final progress = await MediaHistoryService.instance.getProgress(key);
          final posMs = forceAtMs ?? progress.positionMs;

          if (item.sourceType == MediaSourceType.local) {
            try {
              bytes = await _plugin.saveThumbnailToBytes(
                srcFile: item.path,
                width: 320,
                height: 180,
                srcFileUri: false,
                format: 'jpeg',
                quality: 75,
                at: posMs > 3000
                    ? FcVideoThumbnailTime(
                        posMs * 1000,
                        FcVideoThumbnailTimeUnit.microseconds,
                      )
                    : null,
              );
            } catch (e) {
              AppLogger.instance.log('THUMB', '本地原生提取失败(${item.name}): $e，回退 mpv');
            }
            if ((bytes == null || bytes.isEmpty) &&
                targetGen == _generation &&
                !_pausedForPlayback) {
              bytes = await _extractWithPool(
                item,
                item.path,
                targetGen,
                atMs: posMs,
              );
            }
          } else {
            final url = SmbStreamProxy.instance.buildUrl(
              serverId: item.smbServerId!,
              smbPath: item.path,
              size: item.size,
              isThumbnail: true,
            );
            bytes = await _extractWithPool(
              item,
              url,
              targetGen,
              atMs: posMs,
            );
          }
        }

        if (bytes != null && bytes.length > 500) {
          // Resize large screenshots down to 320px width for fast memory & disk caching.
          final origLen = bytes.length;
          if (bytes.length > 45000) {
            bytes = await _resizeJpeg(bytes);
          }
          _failedKeys.remove(key);
          _putMemory(key, bytes);
          unawaited(_writeToDisk(key, bytes));
          AppLogger.instance.log(
            'THUMB',
            '生成成功: ${item.name} (原${origLen ~/ 1024}KB -> ${bytes.length ~/ 1024}KB, 耗时 ${sw.elapsedMilliseconds}ms)',
          );
          return bytes;
        } else {
          AppLogger.instance.log(
            'THUMB',
            '生成失败(空数据): ${item.name} (耗时 ${sw.elapsedMilliseconds}ms)',
          );
          _failedKeys.add(key);
          return null;
        }
      } catch (e) {
        AppLogger.instance.log(
          'THUMB',
          '生成异常: ${item.name} -> $e (耗时 ${sw.elapsedMilliseconds}ms)',
        );
        _failedKeys.add(key);
        return null;
      } finally {
        _inFlight.remove(key);
      }
    });
  }

  Future<Uint8List> _resizeJpeg(Uint8List raw) async {
    try {
      return await Isolate.run(() {
        final decoded = img.decodeImage(raw);
        if (decoded == null || decoded.width <= 360) return raw;
        final resized = img.copyResize(decoded, width: 320);
        return Uint8List.fromList(img.encodeJpg(resized, quality: 78));
      });
    } catch (_) {
      return raw;
    }
  }

  Future<Uint8List?> _extractComicCover(BrowserItem item, int targetGen) async {
    StreamingZipReader? reader;
    try {
      reader = await StreamingZipReader.open(item);
      if (targetGen != _generation || reader.entries.isEmpty) return null;
      return await reader.getPage(0, prefetchNeighbors: false);
    } catch (e) {
      AppLogger.instance.log('THUMB', '漫画封面提取异常(${item.name}): $e');
      return null;
    } finally {
      await reader?.close();
    }
  }

  Future<_MpvThumbWorker> _acquireWorker() async {
    for (final w in _workers) {
      if (!w.busy) {
        w.busy = true;
        return w;
      }
    }
    if (_workers.length + _creatingWorkers < _poolSize) {
      _creatingWorkers++;
      final id = _workers.length + _creatingWorkers;
      try {
      final player = Player(
        configuration: const PlayerConfiguration(
          bufferSize: 4 * 1024 * 1024,
        ),
      );
      if (player.platform is NativePlayer) {
        final native = player.platform as NativePlayer;
        await native.setProperty('cache', 'no');
        await native.setProperty('demuxer-max-bytes', '4194304');
        await native.setProperty('demuxer-max-back-bytes', '0');
        await native.setProperty('demuxer-lavf-probesize', '131072');
        await native.setProperty('aid', 'no');
        await native.setProperty('sid', 'no');
        await native.setProperty('hwdec', 'no');
        await native.setProperty('vd-lavc-fast', 'yes');
        await native.setProperty('vd-lavc-skiploopfilter', 'all');
        await native.setProperty('vd-lavc-threads', '2');
        await native.setProperty('hr-seek', 'no');
      }
      final controller = VideoController(player);
      await player.setVolume(0);
      final worker = _MpvThumbWorker(id, player, controller);
      worker.busy = true;
      _workers.add(worker);
      AppLogger.instance.log('THUMB', '创建缩略图 Worker #$id');
      return worker;
      } finally {
        _creatingWorkers--;
      }
    }
    final c = Completer<_MpvThumbWorker>();
    _workerWaiters.add(c);
    return c.future;
  }

  void _releaseWorker(_MpvThumbWorker worker) {
    if (_workerWaiters.isNotEmpty) {
      final waiter = _workerWaiters.removeFirst();
      waiter.complete(worker);
    } else {
      worker.busy = false;
    }
  }

  Future<Uint8List?> _extractWithPool(
    BrowserItem item,
    String src,
    int targetGen, {
    int atMs = 0,
  }) async {
    final cacheKey = item.cacheKey;
    if (targetGen != _generation ||
        _pausedForPlayback ||
        !_visibleKeys.contains(cacheKey)) {
      return null;
    }

    final worker = await _acquireWorker();
    final stepSw = Stopwatch()..start();
    try {
      if (targetGen != _generation ||
          _pausedForPlayback ||
          !_visibleKeys.contains(cacheKey)) {
        AppLogger.instance.log('THUMB', 'Worker#${worker.id} 跳过已取消/滑出项: ${item.name}');
        return null;
      }

      if (item.sourceType == MediaSourceType.smb) {
        final preSw = Stopwatch()..start();
        await SmbStreamProxy.instance.prewarmContainerIndex(
          serverId: item.smbServerId!,
          smbPath: item.path,
          totalSize: item.size,
        );
        AppLogger.instance.log(
          'THUMB',
          'Worker#${worker.id} 容器索引预热完成: ${item.name} (${preSw.elapsedMilliseconds}ms)',
        );
      }

      if (targetGen != _generation || _pausedForPlayback) return null;

      if (worker.player.platform is NativePlayer) {
        final native = worker.player.platform as NativePlayer;
        if (atMs > 3000) {
          await native.setProperty('start', '${atMs ~/ 1000}');
        } else {
          await native.setProperty('start', '50%');
        }
      }

      // Listen for both position > 0 and errors so failures surface immediately in logs.
      final decodedFuture = worker.player.stream.position
          .firstWhere((pos) => pos > Duration.zero)
          .timeout(const Duration(seconds: 7));

      await worker.player.open(Media(src), play: true);
      await decodedFuture;

      if (targetGen != _generation || _pausedForPlayback) {
        await worker.player.stop();
        return null;
      }

      // Give libmpv VO a moment to commit the decoded frame before screenshot, retrying if null.
      Uint8List? shot;
      for (int attempt = 0; attempt < 4; attempt++) {
        await Future.delayed(Duration(milliseconds: attempt == 0 ? 120 : 100));
        if (targetGen != _generation || _pausedForPlayback) break;
        shot = await worker.player.screenshot(format: 'image/jpeg');
        if (shot != null && shot.isNotEmpty) break;
      }

      await worker.player.pause();
      final dur = worker.player.state.duration;
      if (dur.inMilliseconds > 0) {
        unawaited(MediaHistoryService.instance
            .saveDuration(cacheKey, dur.inMilliseconds));
      }

      AppLogger.instance.log(
        'THUMB',
        'Worker#${worker.id} 截图结果: ${item.name} size=${shot?.length ?? 0}B dur=${dur.inSeconds}s (${stepSw.elapsedMilliseconds}ms)',
      );
      await worker.player.stop();
      return shot;
    } catch (e) {
      AppLogger.instance.log(
        'THUMB',
        'Worker#${worker.id} 异常(${item.name}): $e (${stepSw.elapsedMilliseconds}ms)',
      );
      try {
        await worker.player.stop();
      } catch (_) {}
      return null;
    } finally {
      _releaseWorker(worker);
    }
  }

  void _putMemory(String key, Uint8List bytes) {
    if (_memoryCache.length >= _maxMemoryItems) {
      _memoryCache.remove(_memoryCache.keys.first);
    }
    _memoryCache[key] = bytes;
  }

  Future<Directory> _thumbDir() async {
    final dir = await getTemporaryDirectory();
    return Directory(p.join(dir.path, 'video_thumbs'));
  }

  Future<File> _cacheFile(String key) async {
    final thumbDir = await _thumbDir();
    final safeName = base64Url.encode(utf8.encode(key)).replaceAll('=', '');
    if (!await thumbDir.exists()) {
      await thumbDir.create(recursive: true);
    }
    return File(p.join(thumbDir.path, '$safeName.jpg'));
  }

  Future<Uint8List?> _readFromDisk(String key) async {
    try {
      final f = await _cacheFile(key);
      if (await f.exists()) {
        return await f.readAsBytes();
      }
    } catch (_) {}
    return null;
  }

  Future<void> _writeToDisk(String key, Uint8List bytes) async {
    try {
      final f = await _cacheFile(key);
      await f.writeAsBytes(bytes, flush: false);
    } catch (_) {}
  }
}
