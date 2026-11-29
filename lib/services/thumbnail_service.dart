import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/ffprobe_kit.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import '../models/browser_item.dart';
import '../models/playback_settings.dart';
import 'app_logger.dart';
import 'media_history_service.dart';
import 'smb_stream_proxy.dart';
import 'streaming_zip_reader.dart';

class ThumbnailService {
  ThumbnailService._();
  static final ThumbnailService instance = ThumbnailService._();

  final _memoryCache = LinkedHashMap<String, Uint8List>();
  final _inFlight = <String, Future<Uint8List?>>{};
  final _failedKeys = <String>{};
  static const int _maxMemoryItems = 250;

  int _generation = 0;
  bool _pausedForPlayback = false;

  int _maxWorkers = 1;
  int _activeWorkers = 0;
  final Queue<Completer<void>> _waitQueue = Queue();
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
        'THUMB', paused ? '播放开始，完全停止后台 FFmpeg 缩略图任务' : '播放结束，恢复缩略图许可');
    if (paused) {
      cancelPending();
    }
  }

  void setMaxWorkers(int count) {
    _maxWorkers = count.clamp(1, 3);
  }

  Future<void> cancelPendingAsync() async {
    cancelPending();
    await FFmpegKit.cancel().catchError((_) {});
  }

  void cancelPending() {
    _visibleKeys.clear();
    _generation++;
    _inFlight.clear();
    while (_waitQueue.isNotEmpty) {
      final w = _waitQueue.removeFirst();
      if (!w.isCompleted) {
        w.completeError(StateError('Thumbnail generation cancelled'));
      }
    }
    unawaited(FFmpegKit.cancel().catchError((_) {}));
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
          bytes = await _extractWithFfmpeg(
            item,
            targetGen,
            atMs: posMs,
            knownDurationMs: progress.durationMs,
          );
        }

        if (bytes != null && bytes.length > 500) {
          _failedKeys.remove(key);
          _putMemory(key, bytes);
          unawaited(_writeToDisk(key, bytes));
          AppLogger.instance.log(
            'THUMB',
            'FFmpeg 生成成功: ${item.name} (${bytes.length ~/ 1024}KB, 耗时 ${sw.elapsedMilliseconds}ms)',
          );
          return bytes;
        } else {
          AppLogger.instance.log(
            'THUMB',
            'FFmpeg 生成失败(空数据): ${item.name} (耗时 ${sw.elapsedMilliseconds}ms)',
          );
          _failedKeys.add(key);
          return null;
        }
      } catch (e) {
        AppLogger.instance.log(
          'THUMB',
          'FFmpeg 生成异常: ${item.name} -> $e (耗时 ${sw.elapsedMilliseconds}ms)',
        );
        _failedKeys.add(key);
        return null;
      } finally {
        _inFlight.remove(key);
      }
    });
  }

  Future<Uint8List?> _extractComicCover(BrowserItem item, int targetGen) async {
    StreamingZipReader? reader;
    try {
      reader = await StreamingZipReader.open(item);
      if (!reader.isValidComic || reader.entries.isEmpty) {
        AppLogger.instance.log('THUMB', '跳过非漫画 ZIP: ${item.name}');
        return null;
      }
      if (targetGen != _generation) return null;
      return await reader.getPage(0, prefetchNeighbors: false);
    } catch (e) {
      AppLogger.instance.log('THUMB', '漫画封面提取异常(${item.name}): $e');
      return null;
    } finally {
      await reader?.close();
    }
  }

  Future<void> _acquireSlot() async {
    _maxWorkers = (await PlaybackSettings.load()).thumbnailConcurrency;
    if (_activeWorkers < _maxWorkers) {
      _activeWorkers++;
      return;
    }
    final c = Completer<void>();
    _waitQueue.add(c);
    await c.future;
  }

  void _releaseSlot() {
    if (_waitQueue.isNotEmpty) {
      final next = _waitQueue.removeFirst();
      if (!next.isCompleted) next.complete();
    } else {
      _activeWorkers = (_activeWorkers - 1).clamp(0, _maxWorkers);
    }
  }

  Future<Uint8List?> _extractWithFfmpeg(
    BrowserItem item,
    int targetGen, {
    int atMs = 0,
    int knownDurationMs = 0,
  }) async {
    final cacheKey = item.cacheKey;
    if (targetGen != _generation ||
        _pausedForPlayback ||
        !_visibleKeys.contains(cacheKey)) {
      return null;
    }

    await _acquireSlot();
    try {
      if (targetGen != _generation ||
          _pausedForPlayback ||
          !_visibleKeys.contains(cacheKey)) {
        return null;
      }

      final String src;
      if (item.sourceType == MediaSourceType.local) {
        src = item.path;
      } else {
        final preSw = Stopwatch()..start();
        await SmbStreamProxy.instance.prewarmContainerIndex(
          serverId: item.smbServerId!,
          smbPath: item.path,
          totalSize: item.size,
        );
        AppLogger.instance.log(
          'THUMB',
          '容器索引预热完成: ${item.name} (${preSw.elapsedMilliseconds}ms)',
        );
        src = SmbStreamProxy.instance.buildUrl(
          serverId: item.smbServerId!,
          smbPath: item.path,
          size: item.size,
          isThumbnail: true,
        );
      }

      if (targetGen != _generation || _pausedForPlayback) return null;

      int durMs = knownDurationMs;
      if (durMs <= 0) {
        try {
          final infoSession = await FFprobeKit.getMediaInformationFromCommandArguments([
            '-v', 'quiet',
            '-probesize', '65536',
            '-analyzeduration', '0',
            '-print_format', 'json',
            '-show_format',
            src,
          ]);
          final info = infoSession.getMediaInformation();
          final durStr = info?.getDuration();
          final durSec = double.tryParse(durStr ?? '');
          if (durSec != null && durSec > 0) {
            durMs = (durSec * 1000).round();
            unawaited(MediaHistoryService.instance.saveDuration(cacheKey, durMs));
          }
        } catch (_) {}
      }

      if (targetGen != _generation || _pausedForPlayback) return null;

      double seekSec = 0;
      if (atMs > 3000) {
        seekSec = atMs / 1000.0;
      } else if (durMs > 6000) {
        seekSec = (durMs * 0.5) / 1000.0;
      }

      final outFile = await _cacheFile(cacheKey);
      if (await outFile.exists()) await outFile.delete();

      final args = <String>[
        '-hide_banner',
        '-loglevel', 'warning',
        '-probesize', '131072',
        '-analyzeduration', '200000',
        '-skip_frame', 'nokey',
        if (seekSec > 0) ...['-ss', seekSec.toStringAsFixed(2)],
        '-i', src,
        '-an', '-sn', '-dn',
        '-frames:v', '1',
        '-vf', 'scale=320:-2,format=yuvj420p',
        '-strict', 'unofficial',
        '-q:v', '4',
        '-y',
        outFile.path,
      ];

      final session = await FFmpegKit.executeWithArguments(args);
      final rc = await session.getReturnCode();
      if (!ReturnCode.isSuccess(rc)) {
        final logs = await session.getAllLogsAsString();
        AppLogger.instance.log('THUMB', 'FFmpeg 返回失败(${item.name}) rc=${rc?.getValue()}: ${logs ?? ""}');
        return null;
      }

      if (await outFile.exists()) {
        final bytes = await outFile.readAsBytes();
        if (bytes.length > 500) return bytes;
      }
      return null;
    } finally {
      _releaseSlot();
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
      if (!await f.exists()) {
        await f.writeAsBytes(bytes, flush: false);
      }
    } catch (_) {}
  }
}
