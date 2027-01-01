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

part 'thumbnail_audio_extract.dart';
part 'thumbnail_pipeline.dart';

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
    } catch (e) {
      AppLogger.instance.log('THUMBNAIL_SERVICE', '捕获异常(L281): $e');
    }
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


}
