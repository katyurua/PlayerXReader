import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/browser_item.dart';
import '../models/playback_settings.dart';
import '../utils/cache_key_utils.dart';
import 'app_logger.dart';
import 'smb_stream_proxy.dart';

class SeekPreviewDebugStats {
  final String status;
  final SeekPreviewQuality quality;
  final SeekPreviewLevel level;
  final int totalFrames;
  final int cachedFrames;
  final int diskLoadedFrames;
  final int generatedFrames;
  final int pendingFrames;
  final double intervalSec;
  final int memoryBytes;
  final double avgFrameMs;
  final int lastFrameMs;
  final double framesPerSec;
  final bool pausedForBuffering;
  final List<String> logs;

  const SeekPreviewDebugStats({
    this.status = '空闲',
    this.quality = SeekPreviewQuality.accurate,
    this.level = SeekPreviewLevel.off,
    this.totalFrames = 0,
    this.cachedFrames = 0,
    this.diskLoadedFrames = 0,
    this.generatedFrames = 0,
    this.pendingFrames = 0,
    this.intervalSec = 0,
    this.memoryBytes = 0,
    this.avgFrameMs = 0,
    this.lastFrameMs = 0,
    this.framesPerSec = 0,
    this.pausedForBuffering = false,
    this.logs = const [],
  });
}

/// 进度条拖动预览服务（长边 240p 内存 + 异步磁盘持久化分层预生成）。
class SeekPreviewService {
  SeekPreviewService._();

  static final SeekPreviewService instance = SeekPreviewService._();

  static const String _cacheFolderName = 'seek_preview_cache';
  static const String _manifestFileName = 'manifest.json';

  final ValueNotifier<SeekPreviewDebugStats> debugStats = ValueNotifier(
    const SeekPreviewDebugStats(),
  );

  int _sessionId = 0;
  bool _running = false;
  bool _pausedForBuffering = false;

  double _intervalSec = 1.0;
  int _totalFrames = 0;
  int _durationMs = 0;
  SeekPreviewQuality _currentQuality = SeekPreviewQuality.accurate;
  SeekPreviewLevel _currentLevel = SeekPreviewLevel.off;

  int _diskLoadedCount = 0;
  int _generatedCount = 0;
  int _memoryBytes = 0;
  int _totalExtractMs = 0;
  int _lastFrameMs = 0;
  int _extractStartMs = 0;
  String _statusText = '空闲';
  final List<String> _recentLogs = [];

  final Map<int, Uint8List> _memFrames = {};
  final Queue<int> _pendingQueue = Queue<int>();
  Future<void> _diskWriteChain = Future.value();

  int get totalFrames => _totalFrames;
  double get intervalSec => _intervalSec;
  int get cachedCount => _memFrames.length;

  void _addDebugLog(String msg) {
    final now = DateTime.now();
    final hh = now.hour.toString().padLeft(2, '0');
    final mm = now.minute.toString().padLeft(2, '0');
    final ss = now.second.toString().padLeft(2, '0');
    _recentLogs.add('[$hh:$mm:$ss] $msg');
    if (_recentLogs.length > 8) {
      _recentLogs.removeAt(0);
    }
    _emitDebugStats();
  }

  void _emitDebugStats() {
    final elapsedSec = _extractStartMs > 0
        ? max(0.1, (DateTime.now().millisecondsSinceEpoch - _extractStartMs) / 1000.0)
        : 0.0;
    final fps = (_generatedCount > 0 && elapsedSec > 0)
        ? _generatedCount / elapsedSec
        : 0.0;
    final avgMs = _generatedCount > 0 ? _totalExtractMs / _generatedCount : 0.0;

    debugStats.value = SeekPreviewDebugStats(
      status: _statusText,
      quality: _currentQuality,
      level: _currentLevel,
      totalFrames: _totalFrames,
      cachedFrames: _memFrames.length,
      diskLoadedFrames: _diskLoadedCount,
      generatedFrames: _generatedCount,
      pendingFrames: _pendingQueue.length,
      intervalSec: _intervalSec,
      memoryBytes: _memoryBytes,
      avgFrameMs: avgMs,
      lastFrameMs: _lastFrameMs,
      framesPerSec: fps,
      pausedForBuffering: _pausedForBuffering,
      logs: List.unmodifiable(_recentLogs),
    );
  }

  void setBufferingPaused(bool paused) {
    if (_pausedForBuffering == paused) return;
    _pausedForBuffering = paused;
    if (_running) {
      _statusText = paused ? '缓冲让路暂停中' : '后台抽帧中';
      _addDebugLog(paused ? '主播放缓冲/拖动中，暂停抽帧' : '恢复后台抽帧');
    }
  }

  int indexForPositionMs(int positionMs) {
    if (_totalFrames <= 1 || _durationMs <= 0 || _intervalSec <= 0) return 0;
    final sec = (positionMs / 1000.0).clamp(0.0, _durationMs / 1000.0);
    return (sec / _intervalSec).round().clamp(0, _totalFrames - 1);
  }

  /// 从纯内存缓存中获取最接近目标时间点的已生成帧。
  Uint8List? getFrameForPositionMs(int positionMs) {
    if (_memFrames.isEmpty) return null;
    final targetIdx = indexForPositionMs(positionMs);
    final exact = _memFrames[targetIdx];
    if (exact != null) return exact;

    int bestIdx = -1;
    int bestDist = _totalFrames + 100;
    for (final k in _memFrames.keys) {
      final d = (k - targetIdx).abs();
      if (d < bestDist) {
        bestDist = d;
        bestIdx = k;
        if (d <= 1) break;
      }
    }
    return bestIdx >= 0 ? _memFrames[bestIdx] : null;
  }

  static Future<Directory> _rootCacheDir() async {
    final support = await getApplicationSupportDirectory();
    final dir = Directory(p.join(support.path, _cacheFolderName));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  static Future<int> getDiskCacheBytes() async {
    try {
      final root = await _rootCacheDir();
      int sum = 0;
      await for (final entity in root.list(recursive: true, followLinks: false)) {
        if (entity is File) {
          sum += await entity.length();
        }
      }
      return sum;
    } catch (_) {
      return 0;
    }
  }

  static Future<void> clearDiskCache() async {
    try {
      await instance.stopAndClear();
      final root = await _rootCacheDir();
      if (await root.exists()) {
        await root.delete(recursive: true);
      }
    } catch (_) {}
  }

  (double baseIntervalSec, int maxFrames) _qualityParams(
    SeekPreviewQuality quality,
  ) {
    switch (quality) {
      case SeekPreviewQuality.accurate:
        return (1.0, 1000);
      case SeekPreviewQuality.balanced:
        return (4.0, 500);
      case SeekPreviewQuality.performance:
        return (10.0, 300);
    }
  }

  void _configureSchedule(int durationMs, SeekPreviewQuality quality) {
    _durationMs = durationMs;
    final durSec = durationMs / 1000.0;
    if (durSec <= 0) {
      _totalFrames = 0;
      _intervalSec = 1.0;
      return;
    }
    final (baseInterval, maxFrames) = _qualityParams(quality);
    if (durSec <= baseInterval * maxFrames) {
      _intervalSec = baseInterval;
      _totalFrames = (durSec / baseInterval).floor().clamp(1, maxFrames);
    } else {
      _intervalSec = durSec / maxFrames;
      _totalFrames = maxFrames;
    }
  }

  /// O(N log N) 分层步长抽帧序列：
  /// 例如 total=1000 -> 第一轮 step=100 (0,100,200..900)，
  /// 第二轮 step=50 跳过已生成 (50,150..950)，第三轮 step=25，以此类推直到 step=1。
  List<int> _buildHierarchicalOrder(int total) {
    if (total <= 0) return const [];
    final visited = Uint8List(total);
    final order = <int>[];
    int step = max(1, (total / 10).round());
    while (true) {
      for (int i = 0; i < total; i += step) {
        if (visited[i] == 0) {
          visited[i] = 1;
          order.add(i);
        }
      }
      if (step <= 1) break;
      step = step ~/ 2;
    }
    return order;
  }

  (int workers, int delayMs, int startupDelayMs) _levelParams(
    SeekPreviewLevel level,
  ) {
    switch (level) {
      case SeekPreviewLevel.off:
        return (0, 0, 0);
      case SeekPreviewLevel.conservative:
        return (1, 120, 3500);
      case SeekPreviewLevel.balanced:
        return (2, 30, 2000);
      case SeekPreviewLevel.aggressive:
        return (3, 0, 800);
    }
  }

  /// 从文件名 `{idx}_{timestampMs}.jpg` 中快速解析帧序号。
  int? _parseFrameIndexFromFilename(String filename) {
    final lower = filename.toLowerCase();
    if (!lower.endsWith('.jpg')) return null;
    final stem = filename.substring(0, filename.length - 4);
    final sep = stem.indexOf('_');
    final idxPart = sep > 0 ? stem.substring(0, sep) : stem;
    return int.tryParse(idxPart);
  }

  String _frameFileName(int idx) {
    final tsMs = (idx * _intervalSec * 1000).round();
    final idxStr = idx.toString().padLeft(4, '0');
    return '${idxStr}_$tsMs.jpg';
  }

  Future<List<int>> _loadOrInitCache({
    required Directory videoDir,
    required BrowserItem item,
    required int durationMs,
    required SeekPreviewQuality quality,
    required int sid,
  }) async {
    final modifiedMs = item.modified?.millisecondsSinceEpoch ?? 0;
    final manifestFile = File(p.join(videoDir.path, _manifestFileName));
    final nowMs = DateTime.now().millisecondsSinceEpoch;

    if (await manifestFile.exists()) {
      try {
        final jsonMap =
            jsonDecode(await manifestFile.readAsString()) as Map<String, dynamic>;
        final savedMod = (jsonMap['modifiedMs'] as num?)?.toInt() ?? -1;
        final savedSize = (jsonMap['size'] as num?)?.toInt() ?? -1;
        final savedQuality = jsonMap['quality'] as String?;
        final savedTotal = (jsonMap['totalFrames'] as num?)?.toInt() ?? 0;
        final savedInterval = (jsonMap['intervalSec'] as num?)?.toDouble() ?? 0.0;
        final savedDur = (jsonMap['durationMs'] as num?)?.toInt() ?? 0;
        final rawOrder = jsonMap['order'] as List<dynamic>?;

        if (savedMod == modifiedMs &&
            savedSize == item.size &&
            savedQuality == quality.name &&
            savedTotal > 0 &&
            savedInterval > 0 &&
            rawOrder != null &&
            rawOrder.length == savedTotal) {
          final order = rawOrder.map((e) => (e as num).toInt()).toList();
          _durationMs = savedDur > 0 ? savedDur : durationMs;
          _totalFrames = savedTotal;
          _intervalSec = savedInterval;

          jsonMap['lastAccessMs'] = nowMs;
          _enqueueDiskWrite(() async {
            await manifestFile.writeAsString(jsonEncode(jsonMap));
          });

          final frameFiles = <(int, File)>[];
          await for (final entity in videoDir.list(followLinks: false)) {
            if (entity is File) {
              final idx = _parseFrameIndexFromFilename(p.basename(entity.path));
              if (idx != null && idx >= 0 && idx < _totalFrames) {
                frameFiles.add((idx, entity));
              }
            }
          }

          const batchSize = 24;
          for (int i = 0; i < frameFiles.length; i += batchSize) {
            if (sid != _sessionId || !_running) return const [];
            final end = min(i + batchSize, frameFiles.length);
            final batch = frameFiles.sublist(i, end);
            await Future.wait(batch.map((pair) async {
              try {
                final bytes = await pair.$2.readAsBytes();
                if (bytes.length > 300 && sid == _sessionId && _running) {
                  _memFrames[pair.$1] = bytes;
                  _memoryBytes += bytes.length;
                  _diskLoadedCount++;
                }
              } catch (_) {}
            }));
          }

          final remaining =
              order.where((idx) => !_memFrames.containsKey(idx)).toList();
          AppLogger.instance.log(
            'PREVIEW',
            '命中磁盘缓存: ${item.name}, 已加载 ${_memFrames.length}/$_totalFrames 帧, 剩余待生成 ${remaining.length} 帧',
          );
          _addDebugLog('命中磁盘缓存: $_diskLoadedCount/$_totalFrames 帧, 续抽 ${remaining.length} 帧');
          return remaining;
        }
      } catch (e) {
        AppLogger.instance.log('PREVIEW', '读取缓存索引失败，将重建(${item.name}): $e');
      }
    }

    if (await videoDir.exists()) {
      await videoDir.delete(recursive: true).catchError((_) => videoDir);
    }
    await videoDir.create(recursive: true);

    _configureSchedule(durationMs, quality);
    final order = _buildHierarchicalOrder(_totalFrames);
    final manifest = <String, dynamic>{
      'cacheKey': item.cacheKey,
      'modifiedMs': modifiedMs,
      'size': item.size,
      'quality': quality.name,
      'durationMs': _durationMs,
      'intervalSec': _intervalSec,
      'totalFrames': _totalFrames,
      'order': order,
      'lastAccessMs': nowMs,
    };
    await manifestFile.writeAsString(jsonEncode(manifest));
    _addDebugLog('新建索引表: $_totalFrames 帧, 间隔 ${_intervalSec.toStringAsFixed(2)}s');
    return order;
  }

  void _enqueueDiskWrite(Future<void> Function() task) {
    _diskWriteChain = _diskWriteChain.then((_) => task()).catchError((_) {});
  }

  Future<void> _enforceDiskQuota(int maxCacheMb, {String? activeDirName}) async {
    final maxBytes = maxCacheMb * 1024 * 1024;
    if (maxBytes <= 0) return;
    try {
      final root = await _rootCacheDir();
      final entries = <({Directory dir, int bytes, int lastAccessMs})>[];
      int totalBytes = 0;

      await for (final entity in root.list(followLinks: false)) {
        if (entity is! Directory) continue;
        int dirBytes = 0;
        int lastAccessMs = 0;

        final mf = File(p.join(entity.path, _manifestFileName));
        if (await mf.exists()) {
          try {
            final j = jsonDecode(await mf.readAsString()) as Map<String, dynamic>;
            lastAccessMs = (j['lastAccessMs'] as num?)?.toInt() ?? 0;
          } catch (_) {}
        }
        if (lastAccessMs == 0) {
          lastAccessMs = (await entity.stat()).modified.millisecondsSinceEpoch;
        }

        await for (final f in entity.list(recursive: true, followLinks: false)) {
          if (f is File) {
            dirBytes += await f.length();
          }
        }
        totalBytes += dirBytes;
        entries.add((dir: entity, bytes: dirBytes, lastAccessMs: lastAccessMs));
      }

      if (totalBytes <= maxBytes) return;
      final targetBytes = (maxBytes * 0.9).round();
      entries.sort((a, b) => a.lastAccessMs.compareTo(b.lastAccessMs));

      for (final e in entries) {
        if (totalBytes <= targetBytes) break;
        if (activeDirName != null && p.basename(e.dir.path) == activeDirName) {
          continue;
        }
        await e.dir.delete(recursive: true).catchError((_) => e.dir);
        totalBytes -= e.bytes;
        AppLogger.instance.log(
          'PREVIEW',
          '预览缓存超限，LRU 清理旧目录: ${p.basename(e.dir.path)} (${(e.bytes / (1024 * 1024)).toStringAsFixed(1)} MB)',
        );
      }
    } catch (_) {}
  }

  Future<void> startForVideo({
    required BrowserItem item,
    required int durationMs,
    required SeekPreviewLevel level,
    SeekPreviewQuality quality = SeekPreviewQuality.accurate,
    int maxCacheMb = 1024,
  }) async {
    await stopAndClear();
    _currentLevel = level;
    _currentQuality = quality;
    if (!item.isVideo || level == SeekPreviewLevel.off || durationMs <= 2000) {
      _statusText = level == SeekPreviewLevel.off ? '已关闭' : '无需预览';
      _emitDebugStats();
      return;
    }

    final sid = ++_sessionId;
    _running = true;
    _statusText = '加载索引与缓存中';
    _emitDebugStats();

    final rootDir = await _rootCacheDir();
    final dirName = CacheKeyUtils.safeFileStem(item.cacheKey);
    final videoDir = Directory(p.join(rootDir.path, dirName));

    final remainingOrder = await _loadOrInitCache(
      videoDir: videoDir,
      item: item,
      durationMs: durationMs,
      quality: quality,
      sid: sid,
    );
    if (sid != _sessionId || !_running) return;

    unawaited(_enforceDiskQuota(maxCacheMb, activeDirName: dirName));

    if (remainingOrder.isEmpty) {
      _running = false;
      _statusText = '全部已由磁盘命中';
      _addDebugLog('全部 ${_memFrames.length} 帧均已命中，跳过抽帧');
      AppLogger.instance.log(
        'PREVIEW',
        '全部预览帧已由磁盘缓存秒加载: ${item.name} (${_memFrames.length}/$_totalFrames 帧)',
      );
      return;
    }

    _pendingQueue
      ..clear()
      ..addAll(remainingOrder);

    final (workers, delayMs, startupDelayMs) = _levelParams(level);
    _statusText = '等待延迟启动(${startupDelayMs}ms)';
    _addDebugLog('延迟 ${startupDelayMs}ms 后启动 $workers 路抽帧');
    AppLogger.instance.log(
      'PREVIEW',
      '启动拖动预览(${quality.name}/${level.name}, $workers路): ${item.name}, 总帧数=$_totalFrames, 待生成=${_pendingQueue.length}, 间隔=${_intervalSec.toStringAsFixed(2)}s',
    );

    await Future.delayed(Duration(milliseconds: startupDelayMs));
    if (sid != _sessionId || !_running) return;

    _extractStartMs = DateTime.now().millisecondsSinceEpoch;
    _statusText = _pausedForBuffering ? '缓冲让路暂停中' : '后台抽帧中';
    _emitDebugStats();

    final String src = item.sourceType == MediaSourceType.local
        ? item.path
        : SmbStreamProxy.instance.buildUrl(
            serverId: item.smbServerId!,
            smbPath: item.path,
            size: item.size,
            isPreview: true,
            isWebDav: item.sourceType == MediaSourceType.webdav,
          );

    final tmp = await getTemporaryDirectory();
    final workerFutures = List.generate(
      workers,
      (wId) => _runWorker(sid, wId, src, tmp.path, videoDir.path, delayMs, item.name),
    );
    await Future.wait(workerFutures);

    await _diskWriteChain;
    unawaited(_enforceDiskQuota(maxCacheMb, activeDirName: dirName));

    if (sid == _sessionId) {
      _running = false;
      _statusText = '全部生成完成';
      _addDebugLog('抽帧完成: ${_memFrames.length}/$_totalFrames 帧');
      AppLogger.instance.log(
        'PREVIEW',
        '预览抽帧结束: ${item.name}, 已缓存 ${_memFrames.length}/$_totalFrames 帧',
      );
    }
  }

  Future<void> _runWorker(
    int sid,
    int workerId,
    String src,
    String tmpDirPath,
    String cacheDirPath,
    int delayMs,
    String itemName,
  ) async {
    final outPath = p.join(tmpDirPath, '_pxr_seek_preview_w$workerId.jpg');
    final outFile = File(outPath);
    try {
      while (sid == _sessionId && _running && _pendingQueue.isNotEmpty) {
        while (_pausedForBuffering && sid == _sessionId && _running) {
          await Future.delayed(const Duration(milliseconds: 200));
        }
        if (sid != _sessionId || !_running || _pendingQueue.isEmpty) break;

        final idx = _pendingQueue.removeFirst();
        final sec = idx * _intervalSec;
        if (await outFile.exists()) {
          await outFile.delete().catchError((_) => outFile);
        }

        final args = <String>[
          '-hide_banner',
          '-loglevel', 'error',
          '-fflags', '+nobuffer+discardcorrupt',
          '-flags2', 'fast',
          '-threads', '2',
          '-probesize', '32768',
          '-analyzeduration', '50000',
          '-reinit_filter', '0',
          '-skip_loop_filter', 'all',
          '-skip_frame', 'nokey',
          '-noaccurate_seek',
          if (sec > 0.2) ...['-ss', sec.toStringAsFixed(2)],
          '-i', src,
          '-an', '-sn', '-dn',
          '-frames:v', '1',
          '-vf', "scale='if(gte(iw,ih),240,-2)':'if(gte(iw,ih),-2,240)':flags=fast_bilinear,format=yuv420p",
          '-strict', 'unofficial',
          '-q:v', '8',
          '-y',
          outPath,
        ];

        final sw = Stopwatch()..start();
        final session = await FFmpegKit.executeWithArguments(args);
        sw.stop();
        if (sid != _sessionId || !_running) break;
        final rc = await session.getReturnCode();
        if (ReturnCode.isSuccess(rc) && await outFile.exists()) {
          final bytes = await outFile.readAsBytes();
          if (bytes.length > 300) {
            _memFrames[idx] = bytes;
            _memoryBytes += bytes.length;
            _generatedCount++;
            _lastFrameMs = sw.elapsedMilliseconds;
            _totalExtractMs += _lastFrameMs;
            final kb = (bytes.length / 1024).toStringAsFixed(1);
            _addDebugLog('W$workerId #$idx (${sec.toStringAsFixed(1)}s) ${_lastFrameMs}ms ${kb}KB');

            final targetFile = File(p.join(cacheDirPath, _frameFileName(idx)));
            _enqueueDiskWrite(() async {
              await targetFile.writeAsBytes(bytes, flush: false);
            });
          }
        } else {
          _addDebugLog('W$workerId #$idx 失败 (${sw.elapsedMilliseconds}ms)');
        }
        if (delayMs > 0) {
          await Future.delayed(Duration(milliseconds: delayMs));
        }
      }
    } catch (e) {
      if (sid == _sessionId) {
        _addDebugLog('W$workerId 异常: $e');
        AppLogger.instance.log('PREVIEW', 'Worker#$workerId 异常($itemName): $e');
      }
    } finally {
      if (await outFile.exists()) {
        await outFile.delete().catchError((_) => outFile);
      }
    }
  }

  Future<void> stopAndClear() async {
    final wasRunning = _running;
    _sessionId++;
    _running = false;
    _pausedForBuffering = false;
    _pendingQueue.clear();
    _memFrames.clear();
    _totalFrames = 0;
    _diskLoadedCount = 0;
    _generatedCount = 0;
    _memoryBytes = 0;
    _totalExtractMs = 0;
    _lastFrameMs = 0;
    _extractStartMs = 0;
    _statusText = '已停止';
    _recentLogs.clear();
    _emitDebugStats();
    if (wasRunning) {
      await FFmpegKit.cancel().catchError((_) {});
      await _diskWriteChain;
      try {
        final tmp = await getTemporaryDirectory();
        for (int w = 0; w < 3; w++) {
          final f = File(p.join(tmp.path, '_pxr_seek_preview_w$w.jpg'));
          if (await f.exists()) {
            await f.delete().catchError((_) => f);
          }
        }
      } catch (_) {}
      AppLogger.instance.log('PREVIEW', '已停止后台预览抽帧并释放内存（已抽帧保留在磁盘缓存）');
    }
  }
}
