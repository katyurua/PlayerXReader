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

class _ThumbTask {
  final BrowserItem item;
  final int generation;
  final int? forceAtMs;
  final bool isFallback;
  final Completer<Uint8List?> completer;
  final Stopwatch stopwatch;

  _ThumbTask({
    required this.item,
    required this.generation,
    this.forceAtMs,
    this.isFallback = false,
    required this.completer,
    required this.stopwatch,
  });

  _ThumbTask asFallback() => _ThumbTask(
        item: item,
        generation: generation,
        forceAtMs: forceAtMs,
        isFallback: true,
        completer: completer,
        stopwatch: stopwatch,
      );
}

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
  final Queue<_ThumbTask> _taskQueue = Queue();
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
    while (_taskQueue.isNotEmpty) {
      final task = _taskQueue.removeFirst();
      if (!task.completer.isCompleted) {
        task.completer.complete(null);
      }
    }
    _inFlight.clear();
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
    _failedKeys.remove(key);
    _visibleKeys.add(key);
    AppLogger.instance.log('THUMB', '退出播放更新缩略图: ${item.name} @ ${positionMs}ms');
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

    return _inFlight.putIfAbsent(key, () {
      if (item.isComic) {
        return _runComicTask(item, targetGen);
      }
      final completer = Completer<Uint8List?>();
      _prepareAndEnqueueVideoTask(
        item: item,
        targetGen: targetGen,
        forceAtMs: forceAtMs,
        completer: completer,
      );
      return completer.future;
    });
  }

  Future<Uint8List?> _runComicTask(BrowserItem item, int targetGen) async {
    final key = item.cacheKey;
    final sw = Stopwatch()..start();
    try {
      if (targetGen != _generation || _pausedForPlayback) return null;
      final diskBytes = await _readFromDisk(key);
      if (diskBytes != null && diskBytes.length > 500) {
        _putMemory(key, diskBytes);
        AppLogger.instance.log('THUMB', '命中磁盘缓存: ${item.name} (${diskBytes.length} B)');
        return diskBytes;
      }
      if (targetGen != _generation || _pausedForPlayback) return null;
      AppLogger.instance.log('THUMB', '提取漫画封面: ${item.name}');
      final bytes = await _extractComicCover(item, targetGen);
      if (bytes != null && bytes.length > 500) {
        _failedKeys.remove(key);
        _putMemory(key, bytes);
        unawaited(_writeToDisk(key, bytes));
        AppLogger.instance.log(
          'THUMB',
          '漫画封面成功: ${item.name} (${bytes.length ~/ 1024}KB, 耗时 ${sw.elapsedMilliseconds}ms)',
        );
        return bytes;
      }
      _failedKeys.add(key);
      return null;
    } catch (e) {
      AppLogger.instance.log('THUMB', '漫画封面提取异常(${item.name}): $e');
      _failedKeys.add(key);
      return null;
    } finally {
      _inFlight.remove(key);
    }
  }

  Future<void> _prepareAndEnqueueVideoTask({
    required BrowserItem item,
    required int targetGen,
    required int? forceAtMs,
    required Completer<Uint8List?> completer,
  }) async {
    final key = item.cacheKey;
    final sw = Stopwatch()..start();
    try {
      if (targetGen != _generation || _pausedForPlayback) {
        if (!completer.isCompleted) completer.complete(null);
        _inFlight.remove(key);
        return;
      }

      if (forceAtMs == null) {
        final diskBytes = await _readFromDisk(key);
        if (diskBytes != null && diskBytes.length > 500) {
          _putMemory(key, diskBytes);
          AppLogger.instance.log('THUMB', '命中磁盘缓存: ${item.name} (${diskBytes.length} B)');
          if (!completer.isCompleted) completer.complete(diskBytes);
          _inFlight.remove(key);
          return;
        }
      }

      if (targetGen != _generation || _pausedForPlayback) {
        if (!completer.isCompleted) completer.complete(null);
        _inFlight.remove(key);
        return;
      }

      _taskQueue.addLast(_ThumbTask(
        item: item,
        generation: targetGen,
        forceAtMs: forceAtMs,
        isFallback: false,
        completer: completer,
        stopwatch: sw,
      ));
      unawaited(_pumpQueue());
    } catch (e) {
      AppLogger.instance.log('THUMB', '入队异常(${item.name}): $e');
      if (!completer.isCompleted) completer.complete(null);
      _inFlight.remove(key);
    }
  }

  Future<void> _pumpQueue() async {
    _maxWorkers = (await PlaybackSettings.load()).thumbnailConcurrency;
    while (_activeWorkers < _maxWorkers && _taskQueue.isNotEmpty) {
      final task = _taskQueue.removeFirst();
      _activeWorkers++;
      unawaited(_executeQueuedTask(task));
    }
  }

  Future<void> _executeQueuedTask(_ThumbTask task) async {
    final item = task.item;
    final key = item.cacheKey;
    final targetGen = task.generation;
    bool requeued = false;

    try {
      if (targetGen != _generation ||
          _pausedForPlayback ||
          (!task.isFallback && !_visibleKeys.contains(key)) ||
          task.completer.isCompleted) {
        if (!task.completer.isCompleted) task.completer.complete(null);
        return;
      }

      final progress = await MediaHistoryService.instance.getProgress(key);
      final posMs = task.forceAtMs ?? progress.positionMs;

      final bytes = await _extractWithFfmpeg(
        item,
        targetGen,
        atMs: posMs,
        knownDurationMs: progress.durationMs,
        isFallback: task.isFallback,
      );

      if (bytes != null && bytes.length > 500) {
        _failedKeys.remove(key);
        _putMemory(key, bytes);
        unawaited(_writeToDisk(key, bytes, overwrite: task.forceAtMs != null));
        AppLogger.instance.log(
          'THUMB',
          'FFmpeg${task.isFallback ? "(Fallback)" : ""} 生成成功: ${item.name} (${bytes.length ~/ 1024}KB, 耗时 ${task.stopwatch.elapsedMilliseconds}ms)',
        );
        if (!task.completer.isCompleted) task.completer.complete(bytes);
      } else if (!task.isFallback &&
          targetGen == _generation &&
          !_pausedForPlayback &&
          !task.completer.isCompleted) {
        requeued = true;
        _taskQueue.addLast(task.asFallback());
        AppLogger.instance.log(
          'THUMB',
          'FFmpeg 主方案失败，已加入 Fallback 队列末尾: ${item.name} (当前队列剩余 ${_taskQueue.length})',
        );
      } else {
        if (targetGen == _generation && !_pausedForPlayback) {
          _failedKeys.add(key);
        }
        AppLogger.instance.log(
          'THUMB',
          'FFmpeg${task.isFallback ? "(Fallback)" : ""} 生成失败: ${item.name} (耗时 ${task.stopwatch.elapsedMilliseconds}ms)',
        );
        if (!task.completer.isCompleted) task.completer.complete(null);
      }
    } catch (e) {
      if (!task.isFallback &&
          targetGen == _generation &&
          !_pausedForPlayback &&
          !task.completer.isCompleted) {
        requeued = true;
        _taskQueue.addLast(task.asFallback());
        AppLogger.instance.log(
          'THUMB',
          'FFmpeg 主方案异常(${item.name}) -> $e，已加入 Fallback 队列末尾',
        );
      } else {
        if (targetGen == _generation && !_pausedForPlayback) {
          _failedKeys.add(key);
        }
        AppLogger.instance.log(
          'THUMB',
          'FFmpeg${task.isFallback ? "(Fallback)" : ""} 生成异常: ${item.name} -> $e (耗时 ${task.stopwatch.elapsedMilliseconds}ms)',
        );
        if (!task.completer.isCompleted) task.completer.complete(null);
      }
    } finally {
      if (!requeued && targetGen == _generation) {
        _inFlight.remove(key);
      }
      _activeWorkers = (_activeWorkers - 1).clamp(0, _maxWorkers);
      unawaited(_pumpQueue());
    }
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

  Future<Uint8List?> _extractWithFfmpeg(
    BrowserItem item,
    int targetGen, {
    int atMs = 0,
    int knownDurationMs = 0,
    bool isFallback = false,
  }) async {
    final cacheKey = item.cacheKey;
    if (targetGen != _generation || _pausedForPlayback) return null;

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
          '-probesize', isFallback ? '524288' : '65536',
          '-analyzeduration', isFallback ? '500000' : '0',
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

    if (!isFallback) {
      final mainArgs = <String>[
        '-hide_banner',
        '-loglevel', 'warning',
        '-probesize', '131072',
        '-analyzeduration', '200000',
        '-reinit_filter', '0',
        '-skip_frame', 'nokey',
        if (seekSec > 0) ...['-ss', seekSec.toStringAsFixed(2)],
        '-i', src,
        '-an', '-sn', '-dn',
        '-frames:v', '1',
        '-vf', 'scale=320:-2,format=yuv420p',
        '-strict', 'unofficial',
        '-q:v', '4',
        '-y',
        outFile.path,
      ];
      final session = await FFmpegKit.executeWithArguments(mainArgs);
      final rc = await session.getReturnCode();
      if (ReturnCode.isSuccess(rc) && await outFile.exists()) {
        final bytes = await outFile.readAsBytes();
        if (bytes.length > 500) return bytes;
      } else {
        final logs = await session.getAllLogsAsString();
        AppLogger.instance.log(
            'THUMB', 'FFmpeg 主方案返回失败(${item.name}) rc=${rc?.getValue()}: ${logs ?? ""}');
      }
      return null;
    }

    // Fallback 阶段 1：高兼容性解码（增大探测窗口、容错标志、允许非关键帧、禁止滤镜重初始化）
    final compatArgs = <String>[
      '-hide_banner',
      '-loglevel', 'warning',
      '-fflags', '+genpts+igndts+discardcorrupt',
      '-err_detect', 'ignore_err',
      '-probesize', '2097152',
      '-analyzeduration', '2000000',
      '-reinit_filter', '0',
      if (seekSec > 0) ...['-ss', seekSec.toStringAsFixed(2)],
      '-i', src,
      '-an', '-sn', '-dn',
      '-frames:v', '1',
      '-vf', 'scale=320:-2:flags=bilinear,format=yuv420p',
      '-strict', 'unofficial',
      '-q:v', '4',
      '-y',
      outFile.path,
    ];
    var session = await FFmpegKit.executeWithArguments(compatArgs);
    var rc = await session.getReturnCode();
    if (ReturnCode.isSuccess(rc) && await outFile.exists()) {
      final bytes = await outFile.readAsBytes();
      if (bytes.length > 500) return bytes;
    }

    if (targetGen != _generation || _pausedForPlayback) return null;

    // Fallback 阶段 2：极限兜底（跳过 seek 与 libavfilter 滤镜链，直接从文件头解码首帧并转 yuv420p）
    final firstCompatLogs = await session.getAllLogsAsString();
    AppLogger.instance.log(
      'THUMB',
      'FFmpeg Fallback 阶段1失败(${item.name}) rc=${rc?.getValue()}，尝试无滤镜/无Seek极限兜底: ${firstCompatLogs ?? ""}',
    );
    if (await outFile.exists()) await outFile.delete();

    final lastResortArgs = <String>[
      '-hide_banner',
      '-loglevel', 'warning',
      '-fflags', '+genpts+igndts+discardcorrupt',
      '-err_detect', 'ignore_err',
      '-probesize', '4194304',
      '-analyzeduration', '5000000',
      '-i', src,
      '-an', '-sn', '-dn',
      '-frames:v', '1',
      '-pix_fmt', 'yuv420p',
      '-strict', 'unofficial',
      '-q:v', '4',
      '-y',
      outFile.path,
    ];
    session = await FFmpegKit.executeWithArguments(lastResortArgs);
    rc = await session.getReturnCode();
    if (ReturnCode.isSuccess(rc) && await outFile.exists()) {
      final bytes = await outFile.readAsBytes();
      if (bytes.length > 500) return bytes;
    }

    final finalLogs = await session.getAllLogsAsString();
    AppLogger.instance.log(
      'THUMB',
      'FFmpeg Fallback 全部失败(${item.name}) rc=${rc?.getValue()}: ${finalLogs ?? ""}',
    );
    return null;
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

  static String _safeCacheStem(String key) {
    final b64 = base64Url.encode(utf8.encode(key)).replaceAll('=', '');
    if (b64.length <= 180) return b64;
    final bytes = utf8.encode(key);
    int h1 = 0x811c9dc5;
    int h2 = 0x9e3779b9;
    int h3 = 0x85ebca6b;
    int h4 = 0xc2b2ae35;
    for (int i = 0; i < bytes.length; i++) {
      final b = bytes[i];
      h1 = ((h1 ^ b) * 0x01000193) & 0xFFFFFFFF;
      h2 = ((h2 + b + i) * 0x85ebca6b) & 0xFFFFFFFF;
      h3 = ((h3 ^ (b + (i << 3))) * 0xc2b2ae35) & 0xFFFFFFFF;
      h4 = ((h4 + (b ^ 0x5a) + i * 31) * 0x27d4eb2f) & 0xFFFFFFFF;
    }
    return 'h_${h1.toRadixString(16).padLeft(8, '0')}'
        '${h2.toRadixString(16).padLeft(8, '0')}'
        '${h3.toRadixString(16).padLeft(8, '0')}'
        '${h4.toRadixString(16).padLeft(8, '0')}_${bytes.length}';
  }

  Future<File> _cacheFile(String key) async {
    final thumbDir = await _thumbDir();
    final safeName = _safeCacheStem(key);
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

  Future<void> _writeToDisk(String key, Uint8List bytes, {bool overwrite = false}) async {
    try {
      final f = await _cacheFile(key);
      if (overwrite || !await f.exists()) {
        await f.writeAsBytes(bytes, flush: false);
      }
    } catch (_) {}
  }
}
