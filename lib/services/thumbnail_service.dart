import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/ffprobe_kit.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import '../models/browser_item.dart';
import '../utils/cache_key_utils.dart';
import '../models/browser_settings.dart';
import '../models/playback_settings.dart';
import 'comic_cover_index_store.dart';
import 'comic_cover_queue.dart';
import 'comic_downscale_service.dart';
import 'smb2_native_fs_service.dart';
import 'album_folder_cover_service.dart';
import 'app_logger.dart';
import 'audio_cover_extractor.dart';
import 'media_history_service.dart';
import 'remote_server_repository.dart';
import 'smb_service.dart';
import 'smb2_avio_service.dart';
import 'smb_stream_proxy.dart';
import 'streaming_zip_reader.dart';

class ThumbnailDebugStats {
  final String status;
  final bool avioSupported;
  final String lastEngineLabel;
  final int maxWorkers;
  final int activeWorkers;
  final int queuedTasks;
  final int memoryHits;
  final int diskHits;
  final int avioExtracted;
  final int ffmpegExtracted;
  final int failedCount;
  final double avgExtractMs;
  final int lastExtractMs;
  final List<String> logs;

  const ThumbnailDebugStats({
    this.status = '空闲',
    this.avioSupported = false,
    this.lastEngineLabel = '-',
    this.maxWorkers = 1,
    this.activeWorkers = 0,
    this.queuedTasks = 0,
    this.memoryHits = 0,
    this.diskHits = 0,
    this.avioExtracted = 0,
    this.ffmpegExtracted = 0,
    this.failedCount = 0,
    this.avgExtractMs = 0,
    this.lastExtractMs = 0,
    this.logs = const [],
  });
}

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
  final ValueNotifier<ThumbnailDebugStats> debugStats = ValueNotifier(
    const ThumbnailDebugStats(),
  );
  final ValueNotifier<bool> debugOverlayEnabled = ValueNotifier<bool>(false);
  bool _expComicThumbCompress = true;
  final ComicCoverQueue _comicCoverQueue = ComicCoverQueue(maxConcurrency: 3);
  bool _expThumbSlimFfmpeg = false;
  bool _expThumbScrollDebounceCancel = false;
  Timer? _scrollDebounceTimer;
  final Map<String, String> _keyToProxyPath = {};
  final Set<String> _canceledProxyPaths = {};
  final Map<String, BrowserItem> _activeSmbAvioItems = {};
  int _memHits = 0;
  int _diskHits = 0;
  int _avioExtracted = 0;
  int _ffmpegExtracted = 0;
  String _lastEngineLabel = '-';
  int _failedCount = 0;
  int _totalExtractMs = 0;
  int _lastExtractMs = 0;
  final List<String> _debugLogs = [];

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

  void _addDebugLog(String msg) {
    final now = DateTime.now();
    final hh = now.hour.toString().padLeft(2, '0');
    final mm = now.minute.toString().padLeft(2, '0');
    final ss = now.second.toString().padLeft(2, '0');
    _debugLogs.add('[$hh:$mm:$ss] $msg');
    if (_debugLogs.length > 7) {
      _debugLogs.removeAt(0);
    }
    _emitDebugStats();
  }

  void _emitDebugStats() {
    final totalDone = _avioExtracted + _ffmpegExtracted;
    final avg = totalDone > 0 ? _totalExtractMs / totalDone : 0.0;
    final st = _pausedForPlayback
        ? '播放暂停'
        : (_activeWorkers > 0 || _taskQueue.isNotEmpty ? '提取中' : '空闲');
    debugStats.value = ThumbnailDebugStats(
      status: st,
      avioSupported: Smb2AvioService.instance.isSupportedPlatform,
      lastEngineLabel: _lastEngineLabel,
      maxWorkers: _maxWorkers,
      activeWorkers: _activeWorkers,
      queuedTasks: _taskQueue.length,
      memoryHits: _memHits,
      diskHits: _diskHits,
      avioExtracted: _avioExtracted,
      ffmpegExtracted: _ffmpegExtracted,
      failedCount: _failedCount,
      avgExtractMs: avg,
      lastExtractMs: _lastExtractMs,
      logs: List.unmodifiable(_debugLogs),
    );
  }


  void setComicThumbCompress(bool enabled) {
    _expComicThumbCompress = enabled;
  }

  void syncExpOptions(BrowserSettings bs) {
    _expComicThumbCompress = bs.expComicThumbCompress;
    _expThumbSlimFfmpeg = bs.expThumbSlimFfmpeg;
    _expThumbScrollDebounceCancel = bs.expThumbScrollDebounceCancel;
    if (!_expThumbScrollDebounceCancel) {
      _canceledProxyPaths.clear();
    }
  }

  bool isThumbPathCanceled(String serverId, String smbPath) {
    if (!_expThumbScrollDebounceCancel) return false;
    return _canceledProxyPaths.contains('$serverId|$smbPath');
  }

  void setDebugOverlay(bool enabled) {
    debugOverlayEnabled.value = enabled;
  }

  void markVisible(String key) {
    _visibleKeys.add(key);
    _comicCoverQueue.markVisible(key);
    final proxyPath = _keyToProxyPath[key];
    if (proxyPath != null) {
      _canceledProxyPaths.remove(proxyPath);
    }
  }

  void cancelItem(String key) {
    _visibleKeys.remove(key);
    _comicCoverQueue.cancelItem(key);
    if (_expThumbScrollDebounceCancel) {
      final proxyPath = _keyToProxyPath[key];
      if (proxyPath != null && _inFlight.containsKey(key)) {
        _canceledProxyPaths.add(proxyPath);
      }
    }
  }

  void setPlaybackPaused(bool paused) {
    _pausedForPlayback = paused;
    _comicCoverQueue.setPaused(paused);
    AppLogger.instance.log(
        'THUMB', paused ? '播放开始，完全停止后台 FFmpeg 缩略图任务' : '播放结束，恢复缩略图许可');
    if (paused) {
      cancelPending();
    }
  }

  void setMaxWorkers(int count) {
    _maxWorkers = count.clamp(1, 4);
  }

  void syncSettings(PlaybackSettings ps, BrowserSettings bs) {
    _maxWorkers = ps.thumbnailConcurrency.clamp(1, 4);
    debugOverlayEnabled.value = ps.thumbDebugOverlay;
    syncExpOptions(bs);
    _emitDebugStats();
  }

  Future<void> cancelPendingAsync() async {
    cancelPending();
    await FFmpegKit.cancel().catchError((_) {});
  }

  void cancelPending() {
    _visibleKeys.clear();
    _comicCoverQueue.cancelAll();
    _generation++;
    for (final item in _activeSmbAvioItems.values.toList(growable: false)) {
      unawaited(Smb2AvioService.instance.cancelSession(item));
    }
    _activeSmbAvioItems.clear();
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
      if (!item.isVideo && !item.isComic && !item.isAudio && !item.isImage) continue;
      final key = item.cacheKey;
      _failedKeys.remove(key);
      final mem = _memoryCache[key];
      if (mem != null && mem.length > 500) continue;
      final f = await _cacheFile(
        item.isVideo ? _videoDiskCacheKey(item) : key,
      );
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
    if (!item.isVideo && !item.isComic && !item.isAudio && !item.isImage) return Future.value(null);
    if (_pausedForPlayback) return Future.value(null);
    final targetGen = generation ?? _generation;
    if (targetGen != _generation) return Future.value(null);

    final key = item.cacheKey;
    if (forceAtMs == null) {
      final mem = _memoryCache[key];
      if (mem != null && mem.length > 500) {
        if (!item.isComic || ComicCoverIndexStore.instance.isFingerprintValidSync(item)) {
          return Future.value(mem);
        }
        // 指纹不一致或尚未校验，不直接命中内存旧封面
        _memoryCache.remove(key);
      }
      if (_failedKeys.contains(key)) return Future.value(null);
    }

    return _inFlight.putIfAbsent(key, () {
      if (item.isComic) {
        return _comicCoverQueue.enqueue(
          key: key,
          runner: (isCancelled) => _runComicTask(item, targetGen, isCancelled: isCancelled),
        ).whenComplete(() => _inFlight.remove(key));
      }
      if (item.isAudio) {
        return _runAudioCoverTask(item, targetGen);
      }
      if (item.isImage) {
        return _runImageThumbTask(item, targetGen);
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


  int _activeAudioCovers = 0;
  final Queue<Completer<void>> _audioWaiters = Queue();

  Future<void> _acquireAudioSlot() async {
    if (_activeAudioCovers < 2) {
      _activeAudioCovers++;
      return;
    }
    final c = Completer<void>();
    _audioWaiters.add(c);
    await c.future;
  }

  void _releaseAudioSlot() {
    if (_audioWaiters.isNotEmpty) {
      final next = _audioWaiters.removeFirst();
      if (!next.isCompleted) next.complete();
    } else {
      _activeAudioCovers = (_activeAudioCovers - 1).clamp(0, 2);
    }
  }

  static const _directParsedAudioExts = {
    '.mp3',
    '.flac',
    '.m4a',
    '.alac',
    '.aac',
  };

  /// 供播放器在播放音频时直接读取或提取内嵌专辑封面（不受后台队列暂停标志限制）。
  /// 手动覆盖某首音频的封面缓存（供专辑文件夹手动设封面联动使用）。
  void overrideAudioCover(BrowserItem item, Uint8List bytes) {
    if (!item.isAudio || bytes.length < 200) return;
    final key = item.physicalCacheKey;
    _failedKeys.remove(key);
    _putMemory(key, bytes);
    unawaited(_writeToDisk(key, bytes));
  }

  Future<Uint8List?> getAudioCoverForPlayer(BrowserItem item) async {
    if (!item.isAudio) return null;
    final key = item.physicalCacheKey;
    final mem = _memoryCache[key];
    if (mem != null && mem.length > 500) return mem;
    final diskBytes = await _readFromDisk(key);
    if (diskBytes != null && diskBytes.length > 500) {
      _putMemory(key, diskBytes);
      return diskBytes;
    }
    if (!_failedKeys.contains(key)) {
      final bytes = await _extractAudioCoverFast(
        item,
        targetGen: _generation,
        allowDuringPlayback: true,
      );
      if (bytes != null && bytes.length > 500) {
        _failedKeys.remove(key);
        _putMemory(key, bytes);
        unawaited(_writeToDisk(key, bytes));
        return bytes;
      }
      _failedKeys.add(key);
    }
    final manual = await AlbumFolderCoverService.instance.loadManualCoverForAudio(item);
    if (manual != null && manual.length > 200) {
      _failedKeys.remove(key);
      _putMemory(key, manual);
      unawaited(_writeToDisk(key, manual));
      return manual;
    }
    return null;
  }

  Future<Uint8List?> _runAudioCoverTask(BrowserItem item, int targetGen) async {
    final key = item.cacheKey;
    final sw = Stopwatch()..start();
    try {
      if (targetGen != _generation || _pausedForPlayback) return null;
      final diskBytes = await _readFromDisk(key);
      if (diskBytes != null && diskBytes.length > 500) {
        _putMemory(key, diskBytes);
        return diskBytes;
      }
      if (targetGen != _generation || _pausedForPlayback) return null;

      await _acquireAudioSlot();
      Uint8List? bytes;
      try {
        if (targetGen != _generation || _pausedForPlayback) return null;
        bytes = await _extractAudioCoverFast(
          item,
          targetGen: targetGen,
          allowDuringPlayback: false,
        );
      } finally {
        _releaseAudioSlot();
      }

      if (bytes != null && bytes.length > 500) {
        _failedKeys.remove(key);
        _putMemory(key, bytes);
        unawaited(_writeToDisk(key, bytes));
        AppLogger.instance.log(
          'THUMB',
          '音频封面成功: ${item.name} (${bytes.length ~/ 1024}KB, 耗时 ${sw.elapsedMilliseconds}ms)',
        );
        return bytes;
      }
      _failedKeys.add(key);
      return null;
    } catch (e) {
      AppLogger.instance.log('THUMB', '音频封面提取异常(${item.name}): $e');
      _failedKeys.add(key);
      return null;
    } finally {
      _inFlight.remove(key);
    }
  }

  /// 优先用纯 Dart 按需字节解析器提取 ID3v2 / FLAC / MP4 封面（仅读取几十 KB，毫秒级完成）；
  /// 仅当格式不在直解列表时才降级到轻量 FFmpeg 探测（严格限制探测字节数且关闭播放预读）。
  Future<bool> _isDecodableImage(Uint8List bytes) async {
    try {
      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      frame.image.dispose();
      codec.dispose();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<Uint8List?> _loadFolderCoverFallback(BrowserItem item) async {
    final coverItem = item.folderCoverItem;
    if (coverItem == null) return null;
    final coverKey = coverItem.cacheKey;
    final mem = _memoryCache[coverKey];
    if (mem != null && mem.length > 500) return mem;
    final disk = await _readFromDisk(coverKey);
    if (disk != null && disk.length > 500) {
      _putMemory(coverKey, disk);
      return disk;
    }
    if (_failedKeys.contains(coverKey)) return null;
    try {
      final bytes = await RemoteServerRepository.instance.readFileBytes(coverItem);
      if (bytes != null && bytes.length > 500 && await _isDecodableImage(bytes)) {
        _putMemory(coverKey, bytes);
        unawaited(_writeToDisk(coverKey, bytes));
        AppLogger.instance.log(
          'THUMB',
          '使用同目录独立封面兜底: ${coverItem.name} (${bytes.length ~/ 1024}KB)',
        );
        return bytes;
      }
      _failedKeys.add(coverKey);
    } catch (e) {
      AppLogger.instance.log('THUMB', '独立封面读取异常(${coverItem.name}): $e');
    }
    return null;
  }

  Future<Uint8List?> _extractAudioCoverFast(
    BrowserItem item, {
    required int targetGen,
    required bool allowDuringPlayback,
  }) async {
    final direct = await AudioCoverExtractor.extract(item);
    if (direct != null && direct.length > 500) {
      if (await _isDecodableImage(direct)) {
        return direct;
      }
      AppLogger.instance.log(
        'THUMB',
        '原图封面解码异常，降级为 FFmpeg 重编码兜底: ${item.name}',
      );
      final ff = await _extractAudioCoverWithFfmpeg(
        item,
        targetGen: targetGen,
        allowDuringPlayback: allowDuringPlayback,
      );
      if (ff != null && ff.length > 500) return ff;
    }
    final effExt = item.extension.isNotEmpty
        ? item.extension
        : p.extension(item.path).toLowerCase();
    if (!_directParsedAudioExts.contains(effExt)) {
      final ff = await _extractAudioCoverWithFfmpeg(
        item,
        targetGen: targetGen,
        allowDuringPlayback: allowDuringPlayback,
      );
      if (ff != null && ff.length > 500) return ff;
    }
    return _loadFolderCoverFallback(item);
  }

  Future<Uint8List?> _extractAudioCoverWithFfmpeg(
    BrowserItem item, {
    required int targetGen,
    required bool allowDuringPlayback,
  }) async {
    if (!allowDuringPlayback &&
        (targetGen != _generation || _pausedForPlayback)) {
      return null;
    }
    final String src = item.sourceType == MediaSourceType.local
        ? item.path
        : SmbStreamProxy.instance.buildUrl(
            serverId: item.requireServerId(),
            smbPath: item.path,
            size: item.size,
            isThumbnail: true,
            isWebDav: item.sourceType == MediaSourceType.webdav,
          );

    final outFile = await _cacheFile(item.cacheKey);
    if (await outFile.exists()) await outFile.delete();

    final args = <String>[
      '-hide_banner',
      '-loglevel', 'warning',
      '-probesize', '262144',
      '-analyzeduration', '200000',
      '-i', src,
      '-map', '0:v:0',
      '-an', '-sn', '-dn',
      '-frames:v', '1',
      '-vf', "scale='min(480,iw)':-2,format=yuv420p",
      '-strict', 'unofficial',
      '-q:v', '3',
      '-y',
      outFile.path,
    ];
    final session = await FFmpegKit.executeWithArguments(args);
    final rc = await session.getReturnCode();
    if (ReturnCode.isSuccess(rc) && await outFile.exists()) {
      final bytes = await outFile.readAsBytes();
      if (bytes.length > 500) return bytes;
    }
    if (await outFile.exists()) {
      await outFile.delete().catchError((_) => outFile);
    }
    return null;
  }


  Future<Uint8List?> _runImageThumbTask(BrowserItem item, int targetGen) async {
    final key = item.cacheKey;
    try {
      if (targetGen != _generation || _pausedForPlayback) return null;
      final diskBytes = await _readFromDisk(key);
      if (diskBytes != null && diskBytes.length > 500) {
        _putMemory(key, diskBytes);
        return diskBytes;
      }
      if (targetGen != _generation || _pausedForPlayback) return null;
      await _acquireAudioSlot();
      Uint8List? bytes;
      try {
        if (targetGen != _generation || _pausedForPlayback) return null;
        bytes = await RemoteServerRepository.instance.readFileBytes(
          item,
          maxBytes: 20 * 1024 * 1024,
        );
      } finally {
        _releaseAudioSlot();
      }
      if (bytes != null && bytes.length > 500 && await _isDecodableImage(bytes)) {
        if (bytes.length > 256 * 1024 && Platform.isAndroid) {
          bytes = await ComicDownscaleService.instance.compressThumbnailNative(
                bytes,
                targetShortEdge: 320,
                quality: 80,
              ) ??
              bytes;
        }
        _failedKeys.remove(key);
        _putMemory(key, bytes);
        unawaited(_writeToDisk(key, bytes));
        return bytes;
      }
      _failedKeys.add(key);
      return null;
    } catch (e) {
      AppLogger.instance.log('THUMB', '图片缩略图读取异常(${item.name}): $e');
      _failedKeys.add(key);
      return null;
    } finally {
      _inFlight.remove(key);
    }
  }

  Future<Uint8List?> _runComicTask(
    BrowserItem item,
    int targetGen, {
    bool Function()? isCancelled,
  }) async {
    final key = item.cacheKey;
    final sw = Stopwatch()..start();
    bool aborted() =>
        targetGen != _generation ||
        _pausedForPlayback ||
        (isCancelled?.call() ?? false);
    try {
      if (aborted()) return null;
      final diskBytes = await _readFromDisk(key);
      final coverIdx = await ComicCoverIndexStore.instance.getValid(item);
      if (coverIdx != null && !coverIdx.isComic) {
        AppLogger.instance.log('THUMB', '命中非漫画指纹缓存，跳过: ${item.name}');
        return null;
      }
      if (diskBytes != null && diskBytes.length > 500 && coverIdx != null) {
        if (aborted()) return null;
        _putMemory(key, diskBytes);
        AppLogger.instance.log(
          'THUMB',
          '命中首页封面缓存(指纹校验通过，跳过ZIP索引): ${item.name} (${diskBytes.length} B)',
        );
        return diskBytes;
      }
      if (diskBytes != null && diskBytes.length > 500 && coverIdx == null) {
        AppLogger.instance.log(
          'THUMB',
          '首页封面指纹缺失或已变更，重新校验并刷新: ${item.name}',
        );
      }
      if (aborted()) return null;
      AppLogger.instance.log('THUMB', '提取漫画封面: ${item.name}');
      final bytes = await _extractComicCover(item, targetGen, isCancelled: isCancelled);
      if (aborted()) return null;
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
      if (!aborted()) _failedKeys.add(key);
      return null;
    } catch (e) {
      AppLogger.instance.log('THUMB', '漫画封面提取异常(${item.name}): $e');
      if (!aborted()) _failedKeys.add(key);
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
        final diskBytes = await _readFromDisk(_videoDiskCacheKey(item));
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

      final proxyPath = '${item.smbServerId ?? ""}|${item.path}';
      _keyToProxyPath[key] = proxyPath;
      _canceledProxyPaths.remove(proxyPath);
      _taskQueue.addLast(_ThumbTask(
        item: item,
        generation: targetGen,
        forceAtMs: forceAtMs,
        isFallback: false,
        completer: completer,
        stopwatch: sw,
      ));
      if (_expThumbScrollDebounceCancel) {
        _scrollDebounceTimer?.cancel();
        _scrollDebounceTimer = Timer(
          const Duration(milliseconds: 150),
          () => _pumpQueue(),
        );
      } else {
        _pumpQueue();
      }
    } catch (e) {
      AppLogger.instance.log('THUMB', '入队异常(${item.name}): $e');
      if (!completer.isCompleted) completer.complete(null);
      _inFlight.remove(key);
    }
  }

  void _pumpQueue() {
    final ps = PlaybackSettings.cached;
    if (ps != null) {
      _maxWorkers = ps.thumbnailConcurrency.clamp(1, 4);
        debugOverlayEnabled.value = ps.thumbDebugOverlay;
    }
    final bs = BrowserSettings.cached;
    if (bs != null) {
      syncExpOptions(bs);
    }
    _emitDebugStats();
    while (_taskQueue.isNotEmpty) {
      if (_activeWorkers >= _maxWorkers) break;
      final task = _taskQueue.removeFirst();
      _activeWorkers++;
      unawaited(_executeQueuedTask(task));
    }
  }

  Future<void> _executeQueuedTask(_ThumbTask task) async {
    final item = task.item;
    final key = item.cacheKey;
    final videoDiskKey = _videoDiskCacheKey(item);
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
      // A normal library thumbnail is always taken at the middle of the file.
      // Playback history is not a thumbnail seek target; only forceAtMs (used
      // after leaving the player) is allowed to override the midpoint.
      final requestedAtMs = task.forceAtMs ?? 0;

      Uint8List? bytes;
      String actualEngine = 'FFmpeg';
      bool usedAvio = false;
      final isSmbAndroid =
          item.sourceType == MediaSourceType.smb && Platform.isAndroid;
      final useNativeAvio =
          Platform.isAndroid && Smb2AvioService.instance.canHandleItem(item);
      final avioLabel = switch (item.sourceType) {
        MediaSourceType.smb => 'libsmb2+AVIO',
        MediaSourceType.local => 'Local+AVIO',
        MediaSourceType.webdav => 'WebDAV+AVIO',
      };

      if (useNativeAvio) {
        // SMB, Local, and WebDAV all share the reusable C++ FFmpeg AVIO engine.
        // SMB has no fallback; Local/WebDAV fall back to FFmpegKit only if AVIO fails.
        int durationMs = progress.durationMs;
        if (durationMs <= 0) {
          final probeKey = '${item.sourceType.name}|${item.smbServerId ?? ''}|${item.path}|$targetGen';
          _activeSmbAvioItems[probeKey] = item;
          try {
            durationMs = await _probeSmbDurationMs(item, targetGen);
          } finally {
            _activeSmbAvioItems.remove(probeKey);
          }
          if (durationMs > 0) {
            unawaited(MediaHistoryService.instance.saveDuration(key, durationMs));
          }
        }

        final int? avioTargetMs = requestedAtMs > 0
            ? requestedAtMs
            : (durationMs > 0 ? (durationMs * 0.5).round() : null);

        if (avioTargetMs != null && targetGen == _generation && !_pausedForPlayback) {
          final avioKey = '${item.sourceType.name}|${item.smbServerId ?? ''}|${item.path}|$targetGen';
          _activeSmbAvioItems[avioKey] = item;
          Smb2AvioKeyframeResult? avioRes;
          try {
            avioRes = await Smb2AvioService.instance.extractKeyframe(
              item: item,
              targetMs: avioTargetMs,
              maxEdge: 320,
              quality: 80,
            );
          } finally {
            _activeSmbAvioItems.remove(avioKey);
          }
          if (avioRes != null && avioRes.bytes.length > 500) {
            bytes = avioRes.bytes;
            usedAvio = true;
            actualEngine = avioRes.source == 'disk_l2' ? 'AVIO(L2)' : avioLabel;
            if (avioRes.durationMs > 0 && progress.durationMs <= 0) {
              unawaited(MediaHistoryService.instance.saveDuration(key, avioRes.durationMs));
            }
          } else {
            _addDebugLog('$avioLabel抽帧失败: ${item.name}');
          }
        } else {
          _addDebugLog('AVIO无法确定目标时间，拒绝错误首帧: ${item.name}');
        }
      }

      if (!isSmbAndroid &&
          (bytes == null || bytes.length <= 500) &&
          targetGen == _generation &&
          !_pausedForPlayback) {
        // Local/WebDAV fall back seamlessly to FFmpegKit if native AVIO failed or was unavailable.
        bytes = await _extractWithFfmpeg(
          item,
          targetGen,
          atMs: requestedAtMs,
          knownDurationMs: progress.durationMs,
          isFallback: task.isFallback,
        );
        actualEngine = task.isFallback ? 'FFmpeg(兜底)' : 'FFmpeg';
      }

      if (bytes != null && bytes.length > 500) {
        _failedKeys.remove(key);
        _putMemory(key, bytes);
        unawaited(_writeToDisk(videoDiskKey, bytes, overwrite: task.forceAtMs != null));
        final costMs = task.stopwatch.elapsedMilliseconds;
        _lastExtractMs = costMs;
        _totalExtractMs += costMs;
        _lastEngineLabel = actualEngine;
        if (usedAvio) {
          _avioExtracted++;
        } else {
          _ffmpegExtracted++;
        }
        final sizeLabel = bytes.length >= 1024
            ? '${bytes.length ~/ 1024}KB'
            : '${bytes.length}B';
        _addDebugLog(
          '$actualEngine ${costMs}ms $sizeLabel ${item.name}',
        );
        AppLogger.instance.log(
          'THUMB',
          '$actualEngine 生成成功: ${item.name} ($sizeLabel, 耗时 ${costMs}ms)',
        );
        if (!task.completer.isCompleted) task.completer.complete(bytes);
      } else if (!isSmbAndroid &&
          !task.isFallback &&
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
          _failedCount++;
          _addDebugLog('失败: ${item.name}');
        }
        AppLogger.instance.log(
          'THUMB',
          'FFmpeg${task.isFallback ? "(Fallback)" : ""} 生成失败: ${item.name} (耗时 ${task.stopwatch.elapsedMilliseconds}ms)',
        );
        if (!task.completer.isCompleted) task.completer.complete(null);
      }
    } catch (e) {
      if (item.sourceType != MediaSourceType.smb &&
          !task.isFallback &&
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
      _emitDebugStats();
      _pumpQueue();
    }
  }

  Future<Uint8List?> _extractComicCover(
    BrowserItem item,
    int targetGen, {
    bool Function()? isCancelled,
  }) async {
    bool aborted() =>
        targetGen != _generation ||
        _pausedForPlayback ||
        (isCancelled?.call() ?? false);
    Future<Uint8List?> tryNativeFirstPage(ZipImageEntry first) async {
      if (!_expComicThumbCompress ||
          !Platform.isAndroid ||
          item.sourceType != MediaSourceType.smb ||
          item.smbServerId == null ||
          item.smbServerId!.isEmpty) {
        return null;
      }
      if (first.compressionMethod != 0 && first.compressionMethod != 8) {
        return null;
      }
      final thumb = await Smb2NativeFsService.instance.readZipEntryThumb(
        serverId: item.requireServerId(),
        smbPath: item.path,
        localHeaderOffset: first.localHeaderOffset,
        compressedSize: first.compressedSize,
        uncompressedSize: first.uncompressedSize,
        compressionMethod: first.compressionMethod,
        targetShortEdge: 320,
        quality: 75,
      );
      if (aborted()) return null;
      if (thumb != null && thumb.length > 500) {
        return thumb;
      }
      return null;
    }

    StreamingZipReader? reader;
    try {
      if (aborted()) return null;

      // 优先使用独立的首页 ZIP 索引：指纹匹配时无需打开 StreamingZipReader 或解析完整中央目录。
      final cachedIdx = await ComicCoverIndexStore.instance.getValid(item);
      if (cachedIdx != null) {
        if (!cachedIdx.isComic) {
          AppLogger.instance.log('THUMB', '命中首页索引非漫画标记，跳过: ${item.name}');
          return null;
        }
        final cachedFirst = cachedIdx.firstEntry;
        if (cachedFirst != null) {
          final fastThumb = await tryNativeFirstPage(cachedFirst);
          if (aborted()) return null;
          if (fastThumb != null) {
            AppLogger.instance.log(
              'THUMB',
              '命中独立首页索引直通提取(跳过中央目录): ${item.name}',
            );
            return fastThumb;
          }
        }
      }

      if (aborted()) return null;
      reader = await StreamingZipReader.open(item);
      if (!reader.isValidComic || reader.entries.isEmpty) {
        AppLogger.instance.log('THUMB', '跳过非漫画 ZIP: ${item.name}');
        return null;
      }
      if (aborted()) return null;

      // 原生一体化直通：SMB ZIP 成员在 Native 层直接读取 -> 流式解压 -> 解码时缩放 -> 仅返回 320p JPEG
      // 避免解压整张原图回传 Dart，也避免把原图写入阅读器缓存。
      final nativeThumb = await tryNativeFirstPage(reader.entries.first);
      if (aborted()) return null;
      if (nativeThumb != null) {
        return nativeThumb;
      }

      if (aborted()) return null;
      final raw = await reader.getPage(0, prefetchNeighbors: false);
      if (aborted()) return null;
      if (raw != null && _expComicThumbCompress && Platform.isAndroid) {
        return await ComicDownscaleService.instance.compressThumbnailNative(
              raw,
              targetShortEdge: 320,
              quality: 75,
            ) ??
            raw;
      }
      return raw;
    } catch (e) {
      AppLogger.instance.log('THUMB', '漫画封面提取异常(${item.name}): $e');
      return null;
    } finally {
      await reader?.close();
    }
  }

  Future<int> _probeSmbDurationMs(BrowserItem item, int targetGen) async {
    if (targetGen != _generation || item.smbServerId == null) return 0;
    final durationMs = await Smb2AvioService.instance.probeDurationMs(item);
    if (targetGen != _generation) return 0;
    return durationMs;
  }


  Future<Uint8List?> _extractWithFfmpeg(
    BrowserItem item,
    int targetGen, {
    int atMs = 0,
    int knownDurationMs = 0,
    bool isFallback = false,
  }) async {
    final mediaCacheKey = item.cacheKey;
    final videoDiskKey = _videoDiskCacheKey(item);
    if (targetGen != _generation || _pausedForPlayback) return null;

    final String src;
    if (item.sourceType == MediaSourceType.local) {
      src = item.path;
    } else {
      final isWebDav = item.sourceType == MediaSourceType.webdav;
      final preSw = Stopwatch()..start();
      await SmbStreamProxy.instance.prewarmContainerIndex(
        serverId: item.requireServerId(),
        smbPath: item.path,
        totalSize: item.size,
        isWebDav: isWebDav,
      );
      AppLogger.instance.log(
        'THUMB',
        '容器索引预热完成: ${item.name} (${preSw.elapsedMilliseconds}ms)',
      );
      src = SmbStreamProxy.instance.buildUrl(
        serverId: item.requireServerId(),
        smbPath: item.path,
        size: item.size,
        isThumbnail: true,
        isWebDav: isWebDav,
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
          unawaited(MediaHistoryService.instance.saveDuration(mediaCacheKey, durMs));
        }
      } catch (_) {}
    }

    if (targetGen != _generation || _pausedForPlayback) return null;

    double seekSec = 0;
    if (atMs > 0) {
      seekSec = atMs / 1000.0;
    } else if (durMs > 0) {
      seekSec = (durMs * 0.5) / 1000.0;
    }

    if (seekSec <= 0) {
      AppLogger.instance.log(
        'THUMB',
        '无法取得视频时长，拒绝生成首帧伪缩略图: ${item.name}',
      );
      return null;
    }

    final outFile = await _cacheFile(videoDiskKey);
    if (await outFile.exists()) await outFile.delete();

    if (!isFallback) {
      final mainArgs = <String>[
        '-hide_banner',
        '-loglevel', 'warning',
        '-fflags', '+nobuffer+discardcorrupt',
        '-flags2', 'fast',
        '-threads', '2',
        '-probesize', _expThumbSlimFfmpeg ? '65536' : '131072',
        '-analyzeduration', _expThumbSlimFfmpeg ? '100000' : '200000',
        '-reinit_filter', '0',
        if (_expThumbSlimFfmpeg) ...['-discard', 'nokey'],
        '-skip_loop_filter', 'all',
        '-skip_frame', 'nokey',
        '-noaccurate_seek',
        if (seekSec > 0) ...['-ss', seekSec.toStringAsFixed(2)],
        '-i', src,
        '-an', '-sn', '-dn',
        '-frames:v', '1',
        '-vf',
        _expThumbSlimFfmpeg
            ? 'scale=320:-2:flags=fast_bilinear'
            : 'scale=320:-2:flags=fast_bilinear,format=yuv420p',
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

    // Fallback 阶段 2：保留目标时间 seek，改用输出侧 seek 精确解码。
    // 旧实现省略 seek 会把文件首帧当成有效缩略图，掩盖前两阶段的 seek 失败。
    final firstCompatLogs = await session.getAllLogsAsString();
    AppLogger.instance.log(
      'THUMB',
      'FFmpeg Fallback 阶段1失败(${item.name}) rc=${rc?.getValue()}，尝试输出侧Seek极限兜底: ${firstCompatLogs ?? ""}',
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
      if (seekSec > 0) ...['-ss', seekSec.toStringAsFixed(2)],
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

  Future<File> _cacheFile(String key) async {
    final thumbDir = await _thumbDir();
    final safeName = CacheKeyUtils.safeFileStem(key);
    if (!await thumbDir.exists()) {
      await thumbDir.create(recursive: true);
    }
    return File(p.join(thumbDir.path, '$safeName.jpg'));
  }

  // SMB v3 invalidates images generated by the retired Android retriever so
  // every SMB video thumbnail is regenerated through FFmpeg AVIO. Local and
  // WebDAV retain their midpoint-v2 cache because their extractor is unchanged.
  String _videoDiskCacheKey(BrowserItem item) => item.sourceType == MediaSourceType.smb
      ? 'video-smb-avio-v4|${item.cacheKey}'
      : 'video-midpoint-v2|${item.cacheKey}';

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
