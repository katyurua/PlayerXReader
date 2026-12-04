import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/browser_item.dart';
import '../models/playback_settings.dart';
import '../utils/cache_key_utils.dart';
import 'app_logger.dart';
import 'smb_stream_proxy.dart';

/// 进度条拖动预览服务（长边 240p 内存 + 异步磁盘持久化分层预生成）。
///
/// 1. 采样规则：时长 <= 1000s 按 1s/帧生成；> 1000s 均分 1000 帧（严格 <= 1000 帧）。
/// 2. 分层采样顺序：O(N log N) 二分步长（如 1000 帧先取 0,100,200...900，
///    再取 50,150...950，再取 25,75... 直到步长 1），并持久化 `manifest.json` 查找表。
/// 3. 磁盘持久化：每帧生成后异步写入 `{idx}_{timestampMs}.jpg`；
///    下次播放若文件修改日期与大小未变，则直接复用 `manifest.json` 与已有帧并仅补全剩余帧。
/// 4. 独立 LRU 容量控制：支持设置 128~2048 MB（默认 1024 MB），超限时按最近访问淘汰旧视频缓存。
class SeekPreviewService {
  SeekPreviewService._();

  static final SeekPreviewService instance = SeekPreviewService._();

  static const int maxFrames = 1000;
  static const String _cacheFolderName = 'seek_preview_cache';
  static const String _manifestFileName = 'manifest.json';

  int _sessionId = 0;
  bool _running = false;
  bool _pausedForBuffering = false;

  double _intervalSec = 1.0;
  int _totalFrames = 0;
  int _durationMs = 0;
  final Map<int, Uint8List> _memFrames = {};
  final Queue<int> _pendingQueue = Queue<int>();
  Future<void> _diskWriteChain = Future.value();

  int get totalFrames => _totalFrames;
  double get intervalSec => _intervalSec;
  int get cachedCount => _memFrames.length;

  void setBufferingPaused(bool paused) {
    _pausedForBuffering = paused;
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
    int bestDist = maxFrames + 1;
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

  void _configureSchedule(int durationMs) {
    _durationMs = durationMs;
    final durSec = durationMs / 1000.0;
    if (durSec <= 0) {
      _totalFrames = 0;
      _intervalSec = 1.0;
      return;
    }
    if (durSec <= maxFrames) {
      _intervalSec = 1.0;
      _totalFrames = durSec.floor().clamp(1, maxFrames);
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
        final savedTotal = (jsonMap['totalFrames'] as num?)?.toInt() ?? 0;
        final savedInterval = (jsonMap['intervalSec'] as num?)?.toDouble() ?? 0.0;
        final savedDur = (jsonMap['durationMs'] as num?)?.toInt() ?? 0;
        final rawOrder = jsonMap['order'] as List<dynamic>?;

        if (savedMod == modifiedMs &&
            savedSize == item.size &&
            savedTotal > 0 &&
            savedInterval > 0 &&
            rawOrder != null &&
            rawOrder.length == savedTotal) {
          final order = rawOrder.map((e) => (e as num).toInt()).toList();
          _durationMs = savedDur > 0 ? savedDur : durationMs;
          _totalFrames = savedTotal;
          _intervalSec = savedInterval;

          // 更新访问时间用于 LRU
          jsonMap['lastAccessMs'] = nowMs;
          _enqueueDiskWrite(() async {
            await manifestFile.writeAsString(jsonEncode(jsonMap));
          });

          // 批量并发读取已有缓存帧文件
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
          return remaining;
        }
      } catch (e) {
        AppLogger.instance.log('PREVIEW', '读取缓存索引失败，将重建(${item.name}): $e');
      }
    }

    // 未命中或文件已修改：重建目录与时间锚点查找表
    if (await videoDir.exists()) {
      await videoDir.delete(recursive: true).catchError((_) => videoDir);
    }
    await videoDir.create(recursive: true);

    _configureSchedule(durationMs);
    final order = _buildHierarchicalOrder(_totalFrames);
    final manifest = <String, dynamic>{
      'cacheKey': item.cacheKey,
      'modifiedMs': modifiedMs,
      'size': item.size,
      'durationMs': _durationMs,
      'intervalSec': _intervalSec,
      'totalFrames': _totalFrames,
      'order': order,
      'lastAccessMs': nowMs,
    };
    await manifestFile.writeAsString(jsonEncode(manifest));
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
    int maxCacheMb = 1024,
  }) async {
    await stopAndClear();
    if (!item.isVideo || level == SeekPreviewLevel.off || durationMs <= 2000) {
      return;
    }

    final sid = ++_sessionId;
    _running = true;

    final rootDir = await _rootCacheDir();
    final dirName = CacheKeyUtils.safeFileStem(item.cacheKey);
    final videoDir = Directory(p.join(rootDir.path, dirName));

    final remainingOrder = await _loadOrInitCache(
      videoDir: videoDir,
      item: item,
      durationMs: durationMs,
      sid: sid,
    );
    if (sid != _sessionId || !_running) return;

    unawaited(_enforceDiskQuota(maxCacheMb, activeDirName: dirName));

    if (remainingOrder.isEmpty) {
      _running = false;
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
    AppLogger.instance.log(
      'PREVIEW',
      '启动拖动预览(${level.name}, $workers路): ${item.name}, 总帧数=$_totalFrames, 待生成=${_pendingQueue.length}, 间隔=${_intervalSec.toStringAsFixed(2)}s',
    );

    await Future.delayed(Duration(milliseconds: startupDelayMs));
    if (sid != _sessionId || !_running) return;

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

    // 等待本轮异步落盘收尾并检查磁盘配额
    await _diskWriteChain;
    unawaited(_enforceDiskQuota(maxCacheMb, activeDirName: dirName));

    if (sid == _sessionId) {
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

        // 最小开销 FFmpeg 参数：单线程、极小探测、仅关键帧、长边自适应 240p
        final args = <String>[
          '-hide_banner',
          '-loglevel', 'error',
          '-threads', '1',
          '-probesize', '32768',
          '-analyzeduration', '50000',
          '-reinit_filter', '0',
          '-skip_frame', 'nokey',
          if (sec > 0.2) ...['-ss', sec.toStringAsFixed(2)],
          '-i', src,
          '-an', '-sn', '-dn',
          '-frames:v', '1',
          '-vf', "scale='if(gte(iw,ih),240,-2)':'if(gte(iw,ih),-2,240)':flags=fast_bilinear,format=yuv420p",
          '-strict', 'unofficial',
          '-q:v', '6',
          '-y',
          outPath,
        ];

        final session = await FFmpegKit.executeWithArguments(args);
        if (sid != _sessionId || !_running) break;
        final rc = await session.getReturnCode();
        if (ReturnCode.isSuccess(rc) && await outFile.exists()) {
          final bytes = await outFile.readAsBytes();
          if (bytes.length > 300) {
            _memFrames[idx] = bytes;
            final targetFile = File(p.join(cacheDirPath, _frameFileName(idx)));
            _enqueueDiskWrite(() async {
              await targetFile.writeAsBytes(bytes, flush: false);
            });
          }
        }
        if (delayMs > 0) {
          await Future.delayed(Duration(milliseconds: delayMs));
        }
      }
    } catch (e) {
      if (sid == _sessionId) {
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
    if (wasRunning) {
      await FFmpegKit.cancel().catchError((_) {});
      // 等待已经在队列里的帧异步落盘，避免写入半截文件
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
